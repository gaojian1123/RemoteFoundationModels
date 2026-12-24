import Foundation
import UniformTypeIdentifiers

/// Builds OS-27.0-available `CapturedDataEntry` values from decoded OpenAI Responses items,
/// partial image events, and text annotations.
enum OpenAIResponsesDataEntryBuilder {
  static func makePartialImage(
    outputIndex: Int,
    itemID: String?,
    partialIndex: Int,
    base64: String,
    outputFormat: String?,
    fallbackFormat: ModelSupport.ImageOutputFormat,
    size: String?,
    quality: String?,
    background: String?,
  ) -> CapturedDataEntry? {
    guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
      return nil
    }
    let format = outputFormat.flatMap(ModelSupport.ImageOutputFormat.resolve(wireFormatOrMIME:)) ?? fallbackFormat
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
      contentTypeIdentifier: format.utType.identifier,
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
    let format =
      item["output_format"]?.stringValue.flatMap(ModelSupport.ImageOutputFormat.resolve(wireFormatOrMIME:))
      ?? fallbackFormat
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
      contentTypeIdentifier: format.utType.identifier,
      content: data,
      metadataJSON: meta.encodedString(),
    )
  }

  static func makeHostedToolOutput(outputIndex: Int, item: JSONObject) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return nil }
    let type = item["type"]?.stringValue?.lowercased() ?? ""
    let callID = item["id"]?.stringValue
    let status = item["status"]?.stringValue
    let isError = status?.lowercased() == "failed" || (item["error"] != nil && item["error"]?.isNull == false)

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
      kind = .webSearch(
        .init(
          action: actionType,
          queries: queries,
          url: actionObj?["url"]?.stringValue,
          pattern: actionObj?["pattern"]?.stringValue,
          sources: sources,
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
        .init(
          fileID: raw["file_id"]?.stringValue,
          filename: raw["filename"]?.stringValue,
          text: raw["text"]?.stringValue,
          score: raw["score"]?.doubleValue,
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
    return CapturedDataEntry(output.transcriptRepresentation)
  }

  static func makeCitations(
    from rawAnnotations: [JSONValue],
    responseText: String,
    responseEntryID: String,
    suppressesOffsets: Bool = false,
  ) -> CapturedDataEntry? {
    guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *), !rawAnnotations.isEmpty else {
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
    return CapturedDataEntry(entry.transcriptRepresentation)
  }
}
