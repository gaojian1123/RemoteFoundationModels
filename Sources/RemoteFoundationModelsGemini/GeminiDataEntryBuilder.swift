import Foundation
import RemoteFoundationModelsCore
import UniformTypeIdentifiers

enum GeminiMediaStepMetadata {
  static let key = "gemini.media_step"
  static let inlineImageEntryRefKey = "rfm_image_entry_id"
}

/// Accumulates inline media, text, and annotations for an active Gemini `model_output` step.
final class GeminiPendingModelOutput {
  enum OrderedBlock {
    case text(text: String, annotations: [JSONValue])
    case image(index: Int)
    case audio
  }

  private enum AudioFormatState {
    case unspecified
    case resolved(ModelSupport.AudioOutputFormat, mimeType: String)
    case invalid
  }

  let entryID: String
  let globalIndex: Int
  var rawStep: JSONObject
  var text: String
  var seededAnnotations: [JSONValue] = []
  var deltaAnnotations: [JSONValue] = []
  var images: [(data: Data, mimeType: JSONValue, extra: JSONObject)] = []
  private(set) var hasInvalidImageData = false
  private var audioBuffer = Base64AudioBuffer()
  private var audioFormat: AudioFormatState = .unspecified
  private var replayedAudioParameters: Set<String> = []
  var audioSampleRate: Int?
  var audioChannels: Int?
  var audioExtra = JSONObject()
  var orderedBlocks: [OrderedBlock] = []
  private var recordedAudioSlot = false
  let suppressIncrementalStreaming: Bool

  var allAnnotations: [JSONValue] {
    seededAnnotations + deltaAnnotations
  }

  init(
    entryID: String,
    globalIndex: Int,
    rawStep: JSONObject,
    text: String,
    suppressIncrementalStreaming: Bool,
  ) {
    self.entryID = entryID
    self.globalIndex = globalIndex
    self.rawStep = rawStep
    self.text = text
    self.suppressIncrementalStreaming = suppressIncrementalStreaming
  }

  func ingestSeededBlocks(from content: JSONValue?) {
    var seededTextByteOffset = 0
    for block in content?.arrayValue ?? [] {
      guard let blockObj = block.objectValue else { continue }
      let blockType = blockObj["type"]?.stringValue?.lowercased() ?? ""
      if blockType == "text" {
        let blockText = blockObj["text"]?.stringValue ?? ""
        let blockAnnotations = blockObj["annotations"]?.arrayValue ?? []
        if !blockAnnotations.isEmpty {
          seededAnnotations.append(
            contentsOf: GeminiDataEntryBuilder.shiftedAnnotations(blockAnnotations, byByteOffset: seededTextByteOffset)
          )
        }
        orderedBlocks.append(.text(text: blockText, annotations: blockAnnotations))
        seededTextByteOffset += blockText.utf8.count
      } else if blockType == "image" {
        ingestImageBlock(blockObj)
      } else if blockType == "audio" {
        ingestAudioBlock(blockObj)
      }
    }
    if orderedBlocks.isEmpty, let flatText = rawStep["text"]?.stringValue, !flatText.isEmpty {
      orderedBlocks.append(.text(text: flatText, annotations: []))
    }
  }

  func appendTextDelta(_ chunk: String) {
    guard !chunk.isEmpty else { return }
    text.append(chunk)
    if let lastIndex = orderedBlocks.indices.last,
      case .text(let existing, let annotations) = orderedBlocks[lastIndex]
    {
      orderedBlocks[lastIndex] = .text(text: existing + chunk, annotations: annotations)
    } else {
      orderedBlocks.append(.text(text: chunk, annotations: []))
    }
  }

  func appendAnnotationDelta(_ added: [JSONValue]) {
    guard !added.isEmpty else { return }
    deltaAnnotations.append(contentsOf: added)
    if let lastIndex = orderedBlocks.indices.last,
      case .text(let existing, let annotations) = orderedBlocks[lastIndex]
    {
      orderedBlocks[lastIndex] = .text(text: existing, annotations: annotations + added)
    } else {
      orderedBlocks.append(.text(text: "", annotations: added))
    }
  }

  func ingestImageBlock(_ block: JSONObject) {
    guard let field = block["data"], !field.isNull else { return }
    guard let b64 = field.stringValue, let data = Data(base64Media: b64.utf8) else {
      hasInvalidImageData = true
      return
    }
    let mimeType = GeminiDataEntryBuilder.imageMIMEType(block["mime_type"])
    var extra = JSONObject()
    for (key, value) in block where key != "type" && key != "data" && key != "mime_type" && !value.isNull {
      extra[key] = value
    }
    let idx = images.count
    images.append((data: data, mimeType: mimeType, extra: extra))
    orderedBlocks.append(.image(index: idx))
  }

  func ingestAudioBlock(_ block: JSONObject) {
    if case .invalid = audioFormat { return }
    guard mergeAudioFormat(block) else {
      audioFormat = .invalid
      return
    }
    for (key, value) in block where key != "type" && key != "data" && key != "mime_type" && !value.isNull {
      audioExtra[key] = value
    }
    audioBuffer.append(block["data"])
    if !recordedAudioSlot, block["data"]?.stringValue?.isEmpty == false {
      recordedAudioSlot = true
      orderedBlocks.append(.audio)
    }
  }

  // One entry has one layout. Later deltas may fill in missing parameters but cannot replace them.
  private func mergeAudioFormat(_ block: JSONObject) -> Bool {
    func merge(_ value: Int?, into stored: inout Int?) -> Bool {
      guard let value, value > 0 else { return false }
      if let stored { return stored == value }
      stored = value
      return true
    }

    if let field = block["mime_type"], !field.isNull {
      guard let mime = field.stringValue,
        let format = ModelSupport.AudioOutputFormat.resolve(wireFormatOrMIME: mime)
      else { return false }
      var replayMIME: String
      let firstDeclaration: Bool
      if case .resolved(let previous, let originalMIME) = audioFormat {
        guard previous == format else { return false }
        firstDeclaration = false
        replayMIME = originalMIME
      } else {
        firstDeclaration = true
        replayMIME = String(mime.prefix { $0 != ";" })
      }
      for part in mime.split(separator: ";", omittingEmptySubsequences: false).dropFirst() {
        let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isOpusCodec = format == .opus && (key == "codecs" || key == "codec")
        guard key == "rate" || key == "channels" || isOpusCodec else {
          if firstDeclaration { replayMIME.append(";\(part)") }
          continue
        }
        guard pair.count == 2 else { return false }
        let raw = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = raw.first == "\"" && raw.last == "\"" ? raw.dropFirst().dropLast() : raw[...]
        if isOpusCodec {
          guard value.lowercased() == "opus" else { return false }
        } else if key == "rate" {
          guard merge(Int(value), into: &audioSampleRate) else { return false }
        } else {
          guard merge(Int(value), into: &audioChannels) else { return false }
        }
        if replayedAudioParameters.insert(isOpusCodec ? "codecs" : key).inserted {
          replayMIME.append(";\(part)")
        }
      }
      audioFormat = .resolved(format, mimeType: replayMIME)
    }
    if let rate = block["sample_rate"], !rate.isNull, !merge(rate.intValue, into: &audioSampleRate) { return false }
    if let channels = block["channels"], !channels.isNull, !merge(channels.intValue, into: &audioChannels) {
      return false
    }
    return true
  }

  // A declaration may arrive after the first bytes, and the header itself can span deltas.
  func finalizedAudio() -> (data: Data, format: ModelSupport.AudioOutputFormat, mimeType: String)? {
    guard let data = audioBuffer.finalize() else { return nil }
    switch audioFormat {
    case .unspecified:
      return (data, .linearPCM, "audio/pcm")
    case .resolved(let format, let mimeType):
      guard data.isEmpty || format.hasCompatibleHeader(data) else { return nil }
      return (data, format, mimeType)
    case .invalid:
      return nil
    }
  }

  func buildOrderedReplayBlocks(imageEntryIDs: [String], audio: (entryID: String, mimeType: String)?) -> [JSONValue] {
    var result: [JSONValue] = []
    result.reserveCapacity(orderedBlocks.count)
    for slot in orderedBlocks {
      switch slot {
      case .text(let blockText, let blockAnnotations):
        var obj = JSONObject([
          ("type", .string("text")),
          ("text", .string(blockText)),
        ])
        if !blockAnnotations.isEmpty {
          obj["annotations"] = .array(blockAnnotations)
        }
        result.append(.object(obj))
      case .image(let idx):
        guard images.indices.contains(idx), imageEntryIDs.indices.contains(idx) else { continue }
        var obj = images[idx].extra
        obj["type"] = .string("image")
        obj["mime_type"] = images[idx].mimeType
        obj[GeminiMediaStepMetadata.inlineImageEntryRefKey] = .string(imageEntryIDs[idx])
        result.append(.object(obj))
      case .audio:
        guard let audio else { continue }
        var obj = audioExtra
        obj["type"] = .string("audio")
        obj["mime_type"] = .string(audio.mimeType)
        obj[GeminiMediaStepMetadata.inlineImageEntryRefKey] = .string(audio.entryID)
        result.append(.object(obj))
      }
    }
    return result
  }
}

/// Builds OS-27.0-available `CapturedDataEntry` values from Gemini Interactions `model_output`
/// media blocks, text annotations, and hosted tool call/result steps.
enum GeminiDataEntryBuilder {
  static func shiftedAnnotations(_ annotations: [JSONValue], byByteOffset offset: Int) -> [JSONValue] {
    guard offset > 0 else { return annotations }
    return annotations.map { raw in
      guard var obj = raw.objectValue else { return raw }
      if let s = obj["start_index"]?.intValue {
        let shifted = s.addingReportingOverflow(offset)
        obj["start_index"] = shifted.overflow ? nil : .integer(Int64(shifted.partialValue))
      }
      if let e = obj["end_index"]?.intValue {
        let shifted = e.addingReportingOverflow(offset)
        obj["end_index"] = shifted.overflow ? nil : .integer(Int64(shifted.partialValue))
      }
      return .object(obj)
    }
  }

  static func mergeHostedStepDelta(_ delta: JSONObject, into rawStep: inout JSONObject) {
    for (key, value) in delta where key != "type" && !value.isNull {
      if key == "arguments", let addedObj = value.objectValue, var existingObj = rawStep["arguments"]?.objectValue {
        for (argKey, argVal) in addedObj where !argVal.isNull {
          existingObj[argKey] = argVal
        }
        rawStep["arguments"] = .object(existingObj)
      } else if key == "result" {
        if let addedStr = value.stringValue, let existingStr = rawStep["result"]?.stringValue {
          rawStep["result"] = .string(existingStr + addedStr)
        } else if let addedArr = value.arrayValue, let existingArr = rawStep["result"]?.arrayValue {
          rawStep["result"] = .array(existingArr + addedArr)
        } else {
          rawStep["result"] = value
        }
      } else {
        rawStep[key] = value
      }
    }
  }

  static func imageMIMEType(_ mime: JSONValue?) -> JSONValue {
    guard let mime, !mime.isNull else { return .string("image/png") }
    return mime
  }

  static func makeImageEntry(
    id: String,
    data: Data,
    mimeType: JSONValue,
    source: String,
    extraBlockFields: JSONObject,
    replayContext: (origin: String, turnID: String, globalIndex: Int)?,
  ) -> CapturedDataEntry? {
    guard !data.isEmpty else { return nil }
    let format = mimeType.stringValue.flatMap(ModelSupport.ImageOutputFormat.resolve(wireFormatOrMIME:))
    var meta = JSONObject([("source", .string(source))])
    if let replayContext {
      var replay = JSONObject([
        ("origin", .string(replayContext.origin)),
        ("turn", .string(replayContext.turnID)),
        ("at", .integer(Int64(replayContext.globalIndex))),
        ("block_type", .string("image")),
        ("mime_type", mimeType),
      ])
      if !extraBlockFields.isEmpty {
        replay["extra"] = .object(extraBlockFields)
      }
      meta[GeminiMediaStepMetadata.key] = .object(replay)
    }
    return CapturedDataEntry(
      id: id,
      contentTypeIdentifier: format?.utType.identifier,
      content: data,
      metadataJSON: meta.encodedString(),
    )
  }

  static func makeAudioEntry(
    id: String,
    data: Data,
    format: ModelSupport.AudioOutputFormat,
    mimeType: String,
    sampleRate: Int?,
    channels: Int?,
    extraBlockFields: JSONObject,
    replayContext: (origin: String, turnID: String, globalIndex: Int)?,
  ) -> CapturedDataEntry? {
    guard !data.isEmpty else { return nil }
    let resolvedRate = format == .linearPCM ? (sampleRate ?? 24_000) : sampleRate
    let resolvedChannels = format == .linearPCM ? (channels ?? 1) : channels

    var meta = JSONObject()
    if let resolvedRate { meta["sampleRate"] = .integer(Int64(resolvedRate)) }
    if let resolvedChannels { meta["channels"] = .integer(Int64(resolvedChannels)) }
    if format == .linearPCM { meta["bitsPerSample"] = .integer(16) }
    if let replayContext {
      var replay = JSONObject([
        ("origin", .string(replayContext.origin)),
        ("turn", .string(replayContext.turnID)),
        ("at", .integer(Int64(replayContext.globalIndex))),
        ("block_type", .string("audio")),
        ("mime_type", .string(mimeType)),
      ])
      if !extraBlockFields.isEmpty {
        replay["extra"] = .object(extraBlockFields)
      }
      meta[GeminiMediaStepMetadata.key] = .object(replay)
    }
    return CapturedDataEntry(
      id: id,
      contentTypeIdentifier: format.utTypeIdentifier,
      content: data,
      metadataJSON: meta.encodedString(),
    )
  }

  static func makeCitations(
    from rawAnnotations: [JSONValue],
    responseText: String,
    responseEntryID: String,
  ) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *), !rawAnnotations.isEmpty else {
      return nil
    }
    var citations: [ResponseCitations.Citation] = []
    citations.reserveCapacity(rawAnnotations.count)

    for raw in rawAnnotations {
      guard let obj = raw.objectValue else { continue }
      let type = obj["type"]?.stringValue?.lowercased() ?? ""
      let start = obj["start_index"]?.intValue.flatMap {
        DataEntryMetadataCodec.validatedUTF8Offset($0, in: responseText)
      }
      let end = obj["end_index"]?.intValue.flatMap {
        DataEntryMetadataCodec.validatedUTF8Offset($0, in: responseText)
      }

      switch type {
      case "url_citation":
        guard let url = obj["url"]?.stringValue, !url.isEmpty else { continue }
        citations.append(
          .init(
            kind: .url(url: url, title: obj["title"]?.stringValue, imageURL: obj["image_url"]?.stringValue),
            utf8StartIndex: start,
            utf8EndIndex: end,
          ))

      case "file_citation":
        let fileID = obj["file_id"]?.stringValue ?? obj["source"]?.stringValue ?? obj["uri"]?.stringValue ?? ""
        guard !fileID.isEmpty else { continue }
        citations.append(
          .init(
            kind: .file(fileID: fileID, filename: obj["title"]?.stringValue ?? obj["filename"]?.stringValue),
            utf8StartIndex: start,
            utf8EndIndex: end,
          ))

      case "place_citation":
        citations.append(
          .init(
            kind: .place(
              title: obj["title"]?.stringValue ?? obj["name"]?.stringValue,
              url: obj["url"]?.stringValue ?? obj["uri"]?.stringValue,
              placeID: obj["place_id"]?.stringValue,
            ),
            utf8StartIndex: start,
            utf8EndIndex: end,
          ))

      default:
        continue
      }
    }

    guard !citations.isEmpty else { return nil }
    let entry = ResponseCitations(
      id: "\(responseEntryID)_citations",
      responseEntryID: responseEntryID,
      citations: citations,
    )
    return entry.capturedDataEntry
  }

  static func makeHostedToolOutput(
    entryID: String,
    toolKind: GeminiInteractionsModel.HostedToolKind,
    callStep: (at: Int, step: JSONObject)?,
    resultStep: (at: Int, step: JSONObject)?,
    canonicalOrigin: String,
    turnID: String,
  ) -> (entry: CapturedDataEntry?, inlineImages: [CapturedDataEntry])? {
    let call = callStep?.step
    let result = resultStep?.step

    // Inline images are final media even on runtimes that cannot represent HostedToolOutput.
    var inlineImages: [CapturedDataEntry] = []
    var sanitizedResultStep = resultStep
    var logs: [String] = []
    var imageURLs: [String] = []
    if toolKind == .codeExecution {
      if let text = result?["result"]?.stringValue, !text.isEmpty {
        logs.append(text)
      } else if var blocks = result?["result"]?.arrayValue {
        for index in blocks.indices {
          guard var block = blocks[index].objectValue else { continue }
          switch block["type"]?.stringValue?.lowercased() {
          case "text":
            if let text = block["text"]?.stringValue, !text.isEmpty { logs.append(text) }
          case "image":
            if let field = block["data"], !field.isNull {
              guard let b64 = field.stringValue, let bytes = Data(base64Media: b64.utf8),
                let image = makeImageEntry(
                  id: "\(entryID)_image_\(index)",
                  data: bytes,
                  mimeType: imageMIMEType(block["mime_type"]),
                  source: "code_execution",
                  extraBlockFields: JSONObject(),
                  replayContext: nil,
                )
              else { return nil }
              inlineImages.append(image)
              block["data"] = nil
              block[GeminiMediaStepMetadata.inlineImageEntryRefKey] = .string(image.id)
              blocks[index] = .object(block)
            } else if let uri = block["uri"]?.stringValue ?? block["url"]?.stringValue, !uri.isEmpty {
              imageURLs.append(uri)
            }
          default:
            continue
          }
        }
        sanitizedResultStep?.step["result"] = .array(blocks)
      }
    }

    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
      return (nil, inlineImages)
    }
    let callID = call?["id"]?.stringValue ?? result?["call_id"]?.stringValue
    let isError = result?["is_error"]?.boolValue ?? false
    let kind: HostedToolOutput.Kind

    switch toolKind {
    case .googleSearch:
      let args = call?["arguments"]?.objectValue
      var queries = (args?["queries"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
      if let single = args?["query"]?.stringValue, !single.isEmpty, !queries.contains(single) {
        queries.append(single)
      }
      var sources: [HostedToolOutput.WebSearch.Source] = []
      var suggestions: String?
      for item in result?["result"]?.arrayValue ?? [] {
        if let url = item["url"]?.stringValue, !url.isEmpty {
          sources.append(.init(url: url, title: item["title"]?.stringValue))
        }
        if let sug = item["search_suggestions"]?.stringValue ?? item["rendered_content"]?.stringValue,
          !sug.isEmpty
        {
          suggestions = sug
        }
      }
      kind = .webSearch(
        .init(action: "search", queries: queries, sources: sources, searchSuggestions: suggestions)
      )

    case .urlContext:
      let args = call?["arguments"]?.objectValue
      let urls = (args?["urls"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
      let entries: [HostedToolOutput.URLContext.Entry] = (result?["result"]?.arrayValue ?? []).compactMap { item in
        guard let url = item["url"]?.stringValue, !url.isEmpty else { return nil }
        return .init(url: url, status: item["status"]?.stringValue)
      }
      kind = .urlContext(.init(urls: urls, entries: entries))

    case .codeExecution:
      let args = call?["arguments"]?.objectValue
      kind = .codeExecution(
        .init(
          language: args?["language"]?.stringValue,
          code: args?["code"]?.stringValue,
          logs: logs,
          imageURLs: imageURLs,
        ))

    case .fileSearch:
      let args = call?["arguments"]?.objectValue
      var queries = (args?["queries"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
      if let single = args?["query"]?.stringValue, !single.isEmpty, !queries.contains(single) {
        queries.append(single)
      }
      let results: [HostedToolOutput.FileSearch.Result] = (result?["result"]?.arrayValue ?? []).map { item in
        .init(
          fileID: item["file_id"]?.stringValue ?? item["file_search_store"]?.stringValue,
          filename: item["title"]?.stringValue ?? item["filename"]?.stringValue,
          text: item["text"]?.stringValue,
          score: item["score"]?.doubleValue,
        )
      }
      kind = .fileSearch(.init(queries: queries, results: results))

    case .googleMaps:
      let args = call?["arguments"]?.objectValue
      var queries = (args?["queries"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
      if let single = args?["query"]?.stringValue, !single.isEmpty, !queries.contains(single) {
        queries.append(single)
      }
      var places: [HostedToolOutput.GoogleMaps.Place] = []
      var widgetToken: String?
      for item in result?["result"]?.arrayValue ?? [] {
        if let token = item["widget_context_token"]?.stringValue, !token.isEmpty {
          widgetToken = token
        }
        let title = (item["title"]?.stringValue ?? item["name"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        let url = (item["url"]?.stringValue ?? item["uri"]?.stringValue).flatMap { $0.isEmpty ? nil : $0 }
        let placeID = item["place_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        if title != nil || url != nil || placeID != nil {
          places.append(.init(title: title, url: url, placeID: placeID))
        }
      }
      kind = .googleMaps(.init(queries: queries, places: places, widgetContextToken: widgetToken))
    }

    var replaySteps: [JSONValue] = []
    if let callStep {
      replaySteps.append(
        .object(JSONObject([("at", .integer(Int64(callStep.at))), ("step", .object(callStep.step))])))
    }
    if let sanitizedResultStep {
      replaySteps.append(
        .object(
          JSONObject([
            ("at", .integer(Int64(sanitizedResultStep.at))),
            ("step", .object(sanitizedResultStep.step)),
          ])))
    }

    let output = HostedToolOutput(
      id: entryID,
      callID: callID,
      status: isError ? "failed" : "completed",
      isError: isError,
      kind: kind,
    )
    let base = output.capturedDataEntry
    var metaObj = (try? JSONObject.parse(base.metadataJSON)) ?? JSONObject()
    if !replaySteps.isEmpty {
      metaObj[GeminiStepMetadata.key] = .object(
        JSONObject([
          ("origin", .string(canonicalOrigin)),
          ("turn", .string(turnID)),
          ("steps", .array(replaySteps)),
        ]))
    }
    let entry = CapturedDataEntry(
      id: base.id,
      contentTypeIdentifier: base.contentTypeIdentifier,
      content: base.content,
      metadataJSON: metaObj.encodedString(),
    )
    return (entry: entry, inlineImages: inlineImages)
  }
}
