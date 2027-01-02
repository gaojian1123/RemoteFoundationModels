import Foundation
import RemoteFoundationModelsCore
import UniformTypeIdentifiers

/// Builds OS-27.0-available `CapturedDataEntry` values from decoded OpenAI Responses items,
/// partial image events, and text annotations.
enum OpenAIResponsesDataEntryBuilder {
  private static func imageFormat(
    _ value: JSONValue?, fallback: ModelSupport.ImageOutputFormat,
  ) -> ModelSupport.ImageOutputFormat? {
    guard let value, !value.isNull else { return fallback }
    return value.stringValue.flatMap(ModelSupport.ImageOutputFormat.resolve(wireFormatOrMIME:))
  }

  static func makePartialImage(
    outputIndex: Int,
    itemID: String?,
    partialIndex: Int,
    base64: String,
    outputFormat: JSONValue?,
    fallbackFormat: ModelSupport.ImageOutputFormat,
    size: String?,
    quality: String?,
    background: String?,
  ) -> CapturedDataEntry? {
    guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
      return nil
    }
    let format = imageFormat(outputFormat, fallback: fallbackFormat)
    var meta = JSONObject([
      ("isPartial", .bool(true)),
      ("partialIndex", .integer(Int64(partialIndex))),
      ("source", .string("image_generation")),
    ])
    if let size, !size.isEmpty { meta["size"] = .string(size) }
    if let quality, !quality.isEmpty { meta["quality"] = .string(quality) }
    if let background, !background.isEmpty { meta["background"] = .string(background) }
    return CapturedDataEntry(
      id: itemID ?? "img_\(outputIndex)",
      contentTypeIdentifier: format?.utType.identifier,
      content: data,
      metadataJSON: meta.encodedString(),
    )
  }

  static func makeCompletedImage(
    outputIndex: Int,
    item: JSONObject,
    fallbackFormat: ModelSupport.ImageOutputFormat,
  ) -> CapturedDataEntry? {
    guard let base64 = item["result"]?.stringValue, !base64.isEmpty,
      let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty
    else {
      return nil
    }
    let format = imageFormat(item["output_format"], fallback: fallbackFormat)
    var meta = JSONObject([("source", .string("image_generation"))])
    if let revised = item["revised_prompt"]?.stringValue, !revised.isEmpty {
      meta["revisedPrompt"] = .string(revised)
    }
    if let size = item["size"]?.stringValue, !size.isEmpty { meta["size"] = .string(size) }
    if let quality = item["quality"]?.stringValue, !quality.isEmpty { meta["quality"] = .string(quality) }
    if let background = item["background"]?.stringValue, !background.isEmpty {
      meta["background"] = .string(background)
    }
    if let action = item["action"]?.stringValue, !action.isEmpty { meta["action"] = .string(action) }
    return CapturedDataEntry(
      id: item["id"]?.stringValue ?? "img_\(outputIndex)",
      contentTypeIdentifier: format?.utType.identifier,
      content: data,
      metadataJSON: meta.encodedString(),
    )
  }

  private static func shellCallPairIndices(
    in hostedItems: [OpenAIResponsesSSEAccumulator.DecodedHostedToolItem]
  ) -> (pairedOutputForCall: [Int: Int], consumedOutputs: Set<Int>) {
    var outputQueuesByCallID: [String: [Int]] = [:]
    for (index, hosted) in hostedItems.enumerated() where hosted.type == "shell_call_output" {
      if let callID = nonEmptyString(hosted.item["call_id"]) {
        outputQueuesByCallID[callID, default: []].append(index)
      }
    }

    var pairedOutputForCall: [Int: Int] = [:]
    var consumedOutputs: Set<Int> = []
    for (index, hosted) in hostedItems.enumerated() where hosted.type == "shell_call" {
      if let callID = nonEmptyString(hosted.item["call_id"]),
        var queue = outputQueuesByCallID[callID], !queue.isEmpty
      {
        let matchedOutputIndex = queue.removeFirst()
        outputQueuesByCallID[callID] = queue
        pairedOutputForCall[index] = matchedOutputIndex
        consumedOutputs.insert(matchedOutputIndex)
      }
    }
    return (pairedOutputForCall, consumedOutputs)
  }

  /// Extracts complete paired `shell_call` and `shell_call_output` items for same-origin stateless
  /// replay in `input[]` (including local function-call continuations on OS 27.0+).
  static func pairedShellReplayRecords(
    from hostedItems: [OpenAIResponsesSSEAccumulator.DecodedHostedToolItem],
    replayOrder: (Int) -> Int,
  ) -> [JSONValue] {
    let (pairedOutputForCall, _) = shellCallPairIndices(in: hostedItems)
    var records: [JSONValue] = []
    for (callIndex, hosted) in hostedItems.enumerated() where hosted.type == "shell_call" {
      guard let outputIndex = pairedOutputForCall[callIndex] else { continue }
      let callItem = hosted.item
      let outputItem = hostedItems[outputIndex].item
      guard isReplayableShellPair(callItem: callItem, outputItem: outputItem) else { continue }
      records.append(["at": .integer(Int64(replayOrder(hosted.outputIndex))), "item": .object(callItem)])
      records.append([
        "at": .integer(Int64(replayOrder(hostedItems[outputIndex].outputIndex))),
        "item": .object(outputItem),
      ])
    }
    return records
  }

  private static func isReplayableShellPair(callItem: JSONObject, outputItem: JSONObject) -> Bool {
    guard !hasNonNullField("error", in: callItem), !hasNonNullField("error", in: outputItem) else {
      return false
    }
    if nonEmptyString(callItem["status"])?.lowercased() == "failed"
      || nonEmptyString(outputItem["status"])?.lowercased() == "failed"
    {
      return false
    }
    guard callItem["action"]?["commands"]?.arrayValue != nil,
      let outputChunks = outputItem["output"]?.arrayValue
    else {
      return false
    }
    return outputChunks.allSatisfy { chunk in
      chunk["outcome"]?.objectValue != nil
    }
  }

  static func makeHostedToolEntries(
    from hostedItems: [OpenAIResponsesSSEAccumulator.DecodedHostedToolItem],
    defaultImageFormat: ModelSupport.ImageOutputFormat,
  ) -> [OpenAINormalizedDataEntry] {
    let (pairedOutputForCall, consumedOutputs) = shellCallPairIndices(in: hostedItems)

    var entries: [OpenAINormalizedDataEntry] = []
    for (index, hosted) in hostedItems.enumerated() {
      if consumedOutputs.contains(index) { continue }
      switch hosted.type {
      case "image_generation_call":
        if let imageEntry = makeCompletedImage(
          outputIndex: hosted.outputIndex,
          item: hosted.item,
          fallbackFormat: defaultImageFormat,
        ) {
          entries.append(.init(entryKey: "img_\(hosted.outputIndex)", entry: imageEntry, isFinalMedia: true))
        }
      case "shell_call":
        let pairedOutput = pairedOutputForCall[index].map { hostedItems[$0].item }
        if let shellEntry = makeShellOutput(
          outputIndex: hosted.outputIndex,
          callItem: hosted.item,
          outputItem: pairedOutput,
        ) {
          entries.append(.init(entryKey: "hosted_\(hosted.outputIndex)", entry: shellEntry))
        }
      case "shell_call_output":
        if let shellEntry = makeShellOutput(
          outputIndex: hosted.outputIndex,
          callItem: nil,
          outputItem: hosted.item,
        ) {
          entries.append(.init(entryKey: "hosted_\(hosted.outputIndex)", entry: shellEntry))
        }
      default:
        if let toolEntry = makeHostedToolOutput(outputIndex: hosted.outputIndex, item: hosted.item) {
          entries.append(.init(entryKey: "hosted_\(hosted.outputIndex)", entry: toolEntry))
        }
      }
    }
    return entries
  }

  static func makeShellOutput(
    outputIndex: Int,
    callItem: JSONObject?,
    outputItem: JSONObject?,
  ) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return nil }

    let callID = nonEmptyString(callItem?["call_id"]) ?? nonEmptyString(outputItem?["call_id"])
    let itemID = nonEmptyString(callItem?["id"]) ?? nonEmptyString(outputItem?["id"])
    let entryID = itemID ?? callID ?? "tool_\(outputIndex)"

    let callStatus = nonEmptyString(callItem?["status"])
    let outputStatus = nonEmptyString(outputItem?["status"])
    let status: String?
    if callStatus?.lowercased() == "failed" || outputStatus?.lowercased() == "failed" {
      status = "failed"
    } else {
      status = outputStatus ?? callStatus
    }
    let isError =
      status?.lowercased() == "failed"
      || hasNonNullField("error", in: callItem)
      || hasNonNullField("error", in: outputItem)

    let actionObj = callItem?["action"]?.objectValue
    let commands = (actionObj?["commands"]?.arrayValue ?? []).compactMap(\.stringValue)
    let timeoutMs = actionObj?["timeout_ms"]?.intValue
    let containerID = nonEmptyString(callItem?["environment"]?["container_id"])
    let maxOutputLength = outputItem?["max_output_length"]?.intValue ?? actionObj?["max_output_length"]?.intValue

    var outputs: [HostedToolOutput.Shell.CommandOutput] = []
    for rawChunk in outputItem?["output"]?.arrayValue ?? [] {
      guard let chunkObj = rawChunk.objectValue else { continue }
      let stdout = chunkObj["stdout"]?.stringValue ?? ""
      let stderr = chunkObj["stderr"]?.stringValue ?? ""
      let outcome: HostedToolOutput.Shell.Outcome?
      if let outcomeObj = chunkObj["outcome"]?.objectValue {
        switch outcomeObj["type"]?.stringValue?.lowercased() {
        case "exit":
          outcome = outcomeObj["exit_code"]?.intValue.map(HostedToolOutput.Shell.Outcome.exit)
        case "timeout":
          outcome = .timeout
        default:
          outcome = nil
        }
      } else {
        outcome = nil
      }
      outputs.append(.init(stdout: stdout, stderr: stderr, outcome: outcome))
    }

    let output = HostedToolOutput(
      id: entryID,
      callID: callID ?? itemID,
      status: status,
      isError: isError,
      kind: .shell(
        .init(
          commands: commands,
          containerID: containerID,
          timeoutMs: timeoutMs,
          maxOutputLength: maxOutputLength,
          outputs: outputs,
        )),
    )
    return output.capturedDataEntry
  }

  static func makeHostedToolOutput(outputIndex: Int, item: JSONObject) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return nil }
    let type = item["type"]?.stringValue?.lowercased() ?? ""
    let callID = item["id"]?.stringValue
    let status = item["status"]?.stringValue
    let isError = status?.lowercased() == "failed" || hasNonNullField("error", in: item)

    let kind: HostedToolOutput.Kind
    switch type {
    case "web_search_call":
      let actionObj = item["action"]?.objectValue
      let actionType = actionObj?["type"]?.stringValue
      var queries: [String] = []
      if let list = actionObj?["queries"]?.arrayValue {
        queries.append(contentsOf: list.compactMap(\.stringValue).filter { !$0.isEmpty })
      }
      if let single = actionObj?["query"]?.stringValue, !single.isEmpty, !queries.contains(single) {
        queries.append(single)
      }
      let sources: [HostedToolOutput.WebSearch.Source] = (actionObj?["sources"]?.arrayValue ?? []).compactMap { raw in
        guard let url = raw["url"]?.stringValue, !url.isEmpty else { return nil }
        return .init(url: url, title: raw["title"]?.stringValue, type: raw["type"]?.stringValue)
      }
      var results: [HostedToolOutput.WebSearch.Result] = []
      if let rawResults = item["results"]?.arrayValue {
        results.reserveCapacity(rawResults.count)
        for raw in rawResults {
          guard let obj = raw.objectValue else { continue }
          switch obj["type"]?.stringValue?.lowercased() ?? "" {
          case "text_result":
            let url = nonEmptyString(obj["url"])
            let title = nonEmptyString(obj["title"])
            let snippet = nonEmptyString(obj["snippet"])
            if url != nil || title != nil || snippet != nil {
              results.append(.text(.init(url: url, title: title, snippet: snippet)))
            }
          case "image_result":
            guard let imageURL = nonEmptyString(obj["image_url"]) else { continue }
            results.append(
              .image(
                .init(
                  imageURL: imageURL,
                  sourceWebsiteURL: nonEmptyString(obj["source_website_url"]),
                  thumbnailURL: nonEmptyString(obj["thumbnail_url"]),
                  caption: nonEmptyString(obj["caption"]),
                  imageWidth: obj["image_width"]?.intValue,
                  imageHeight: obj["image_height"]?.intValue,
                  thumbnailWidth: obj["thumbnail_width"]?.intValue,
                  thumbnailHeight: obj["thumbnail_height"]?.intValue,
                )))
          default:
            continue
          }
        }
      }
      kind = .webSearch(
        .init(
          action: actionType,
          queries: queries,
          url: actionObj?["url"]?.stringValue,
          pattern: actionObj?["pattern"]?.stringValue,
          sources: sources,
          results: results,
        ))

    case "code_interpreter_call":
      var logs: [String] = []
      var imageURLs: [String] = []
      for output in item["outputs"]?.arrayValue ?? [] {
        let outputType = output["type"]?.stringValue?.lowercased()
        if outputType == "logs", let text = output["logs"]?.stringValue {
          logs.append(text)
        } else if outputType == "image", let url = output["url"]?.stringValue, !url.isEmpty {
          imageURLs.append(url)
        }
      }
      kind = .codeExecution(
        .init(
          language: "python",
          code: item["code"]?.stringValue,
          containerID: item["container_id"]?.stringValue,
          logs: logs,
          imageURLs: imageURLs,
        ))

    case "file_search_call":
      let queries = (item["queries"]?.arrayValue ?? []).compactMap(\.stringValue).filter { !$0.isEmpty }
      let results: [HostedToolOutput.FileSearch.Result] = (item["results"]?.arrayValue ?? []).map { raw in
        var attributes: [String: HostedToolOutput.FileSearch.AttributeValue] = [:]
        if let rawAttrs = raw["attributes"]?.objectValue {
          for (key, value) in rawAttrs where !value.isNull {
            if let parsed = parseFileSearchAttribute(value) {
              attributes[key] = parsed
            }
          }
        }
        return .init(
          fileID: raw["file_id"]?.stringValue,
          filename: raw["filename"]?.stringValue,
          text: raw["text"]?.stringValue,
          score: raw["score"]?.doubleValue,
          attributes: attributes,
        )
      }
      kind = .fileSearch(.init(queries: queries, results: results))

    default:
      return nil
    }

    let output = HostedToolOutput(
      id: callID ?? "tool_\(outputIndex)",
      callID: callID,
      status: status,
      isError: isError,
      kind: kind,
    )
    return output.capturedDataEntry
  }

  private static func nonEmptyString(_ value: JSONValue?) -> String? {
    guard let value, !value.isNull, let string = value.stringValue, !string.isEmpty else {
      return nil
    }
    return string
  }

  private static func hasNonNullField(_ key: String, in object: JSONObject?) -> Bool {
    guard let value = object?[key], !value.isNull else { return false }
    return true
  }

  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  private static func parseFileSearchAttribute(_ value: JSONValue) -> HostedToolOutput.FileSearch.AttributeValue? {
    switch value {
    case .string(let v): .string(v)
    case .integer(let v): .integer(v)
    case .double(let v, _): v.isFinite ? .double(v) : nil
    case .bool(let v): .bool(v)
    default: nil
    }
  }

  static func makeCitations(
    from rawAnnotations: [JSONValue],
    responseText: String,
    responseEntryID: String,
    suppressesOffsets: Bool = false,
  ) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *), !rawAnnotations.isEmpty else {
      return nil
    }

    var citations: [ResponseCitations.Citation] = []
    citations.reserveCapacity(rawAnnotations.count)

    for raw in rawAnnotations {
      guard let obj = raw.objectValue else { continue }
      let type = obj["type"]?.stringValue?.lowercased() ?? ""
      switch type {
      case "url_citation":
        // Supports both flat Responses shape and nested Chat Completions `url_citation` shape.
        let inner = obj["url_citation"]?.objectValue ?? obj
        guard let url = inner["url"]?.stringValue, !url.isEmpty else { continue }
        let title = inner["title"]?.stringValue
        let start =
          suppressesOffsets
          ? nil
          : inner["start_index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        let end =
          suppressesOffsets
          ? nil
          : inner["end_index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        citations.append(.init(kind: .url(url: url, title: title), utf8StartIndex: start, utf8EndIndex: end))

      case "file_citation":
        guard let fileID = obj["file_id"]?.stringValue, !fileID.isEmpty else { continue }
        let point =
          suppressesOffsets
          ? nil
          : obj["index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        citations.append(
          .init(
            kind: .file(fileID: fileID, filename: obj["filename"]?.stringValue),
            utf8StartIndex: point,
            utf8EndIndex: point,
          ))

      case "container_file_citation":
        guard let containerID = obj["container_id"]?.stringValue, !containerID.isEmpty,
          let fileID = obj["file_id"]?.stringValue, !fileID.isEmpty
        else { continue }
        let start =
          suppressesOffsets
          ? nil
          : obj["start_index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        let end =
          suppressesOffsets
          ? nil
          : obj["end_index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        citations.append(
          .init(
            kind: .containerFile(
              containerID: containerID, fileID: fileID, filename: obj["filename"]?.stringValue,
            ),
            utf8StartIndex: start,
            utf8EndIndex: end,
          ))

      case "file_path":
        guard let fileID = obj["file_id"]?.stringValue, !fileID.isEmpty else { continue }
        let point =
          suppressesOffsets
          ? nil
          : obj["index"]?.intValue.flatMap {
            DataEntryMetadataCodec.utf8Offset(fromUnicodeScalarOffset: $0, in: responseText)
          }
        citations.append(.init(kind: .filePath(fileID: fileID), utf8StartIndex: point, utf8EndIndex: point))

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
}
