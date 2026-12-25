import Foundation
import RemoteFoundationModelsCore

extension OpenAIResponsesModel.HostedTool {
  /// Hosted vector-store file search (`type: "file_search"`).
  public struct FileSearch: Sendable, Hashable {
    /// Typed attribute value used in file-search comparison filters.
    public enum AttributeValue: Sendable, Hashable, Codable {
      /// String attribute value.
      case string(String)
      /// Exact 64-bit integer attribute value (for example a Unix timestamp).
      case integer(Int64)
      /// Floating-point numeric attribute value.
      case double(Double)
      /// Boolean attribute value.
      case bool(Bool)

      var isBool: Bool {
        if case .bool = self { return true }
        return false
      }

      func validate() throws {
        if case .double(let value) = self, !value.isFinite {
          throw RemoteModelError.invalidConfiguration(
            message: "FileSearch filter numeric value must be finite."
          )
        }
      }

      func encodeWire() -> JSONValue {
        switch self {
        case .string(let value): .string(value)
        case .integer(let value): .integer(value)
        case .double(let value): .double(value)
        case .bool(let value): .bool(value)
        }
      }
    }

    /// Attribute comparison or recursive compound filter applied to vector-store files.
    public indirect enum Filter: Sendable, Hashable {
      /// Attribute equals `value` (`"eq"`).
      case equals(key: String, value: AttributeValue)
      /// Attribute does not equal `value` (`"ne"`).
      case notEquals(key: String, value: AttributeValue)
      /// Attribute is strictly greater than `value` (`"gt"`).
      case greaterThan(key: String, value: AttributeValue)
      /// Attribute is greater than or equal to `value` (`"gte"`).
      case greaterThanOrEqual(key: String, value: AttributeValue)
      /// Attribute is strictly less than `value` (`"lt"`).
      case lessThan(key: String, value: AttributeValue)
      /// Attribute is less than or equal to `value` (`"lte"`).
      case lessThanOrEqual(key: String, value: AttributeValue)
      /// Attribute matches any element of `values` (`"in"`; string or number values only).
      case `in`(key: String, values: [AttributeValue])
      /// Attribute matches none of `values` (`"nin"`; string or number values only).
      case notIn(key: String, values: [AttributeValue])
      /// Logical conjunction of non-empty child filters (`"and"`).
      case and([Filter])
      /// Logical disjunction of non-empty child filters (`"or"`).
      case or([Filter])

      func validate() throws {
        switch self {
        case .equals(let key, let value), .notEquals(let key, let value):
          try Self.validateKey(key)
          try value.validate()
        case .greaterThan(let key, let value), .greaterThanOrEqual(let key, let value),
          .lessThan(let key, let value), .lessThanOrEqual(let key, let value):
          try Self.validateKey(key)
          guard !value.isBool else {
            throw RemoteModelError.invalidConfiguration(
              message: "FileSearch ordered comparison filters do not accept boolean values."
            )
          }
          try value.validate()
        case .in(let key, let values), .notIn(let key, let values):
          try Self.validateKey(key)
          guard !values.isEmpty else {
            throw RemoteModelError.invalidConfiguration(
              message: "FileSearch membership filters require at least one value."
            )
          }
          for value in values {
            guard !value.isBool else {
              throw RemoteModelError.invalidConfiguration(
                message: "FileSearch membership filters accept only string or numeric values."
              )
            }
            try value.validate()
          }
        case .and(let filters), .or(let filters):
          guard !filters.isEmpty else {
            throw RemoteModelError.invalidConfiguration(
              message: "FileSearch compound filters require at least one child filter."
            )
          }
          for child in filters {
            try child.validate()
          }
        }
      }

      private static func validateKey(_ key: String) throws {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw RemoteModelError.invalidConfiguration(
            message: "FileSearch filter key must not be empty."
          )
        }
      }

      func encodeWire() -> JSONObject {
        switch self {
        case .equals(let key, let value):
          return JSONObject([("type", .string("eq")), ("key", .string(key)), ("value", value.encodeWire())])
        case .notEquals(let key, let value):
          return JSONObject([("type", .string("ne")), ("key", .string(key)), ("value", value.encodeWire())])
        case .greaterThan(let key, let value):
          return JSONObject([("type", .string("gt")), ("key", .string(key)), ("value", value.encodeWire())])
        case .greaterThanOrEqual(let key, let value):
          return JSONObject([("type", .string("gte")), ("key", .string(key)), ("value", value.encodeWire())])
        case .lessThan(let key, let value):
          return JSONObject([("type", .string("lt")), ("key", .string(key)), ("value", value.encodeWire())])
        case .lessThanOrEqual(let key, let value):
          return JSONObject([("type", .string("lte")), ("key", .string(key)), ("value", value.encodeWire())])
        case .in(let key, let values):
          return JSONObject([
            ("type", .string("in")),
            ("key", .string(key)),
            ("value", .array(values.map { $0.encodeWire() })),
          ])
        case .notIn(let key, let values):
          return JSONObject([
            ("type", .string("nin")),
            ("key", .string(key)),
            ("value", .array(values.map { $0.encodeWire() })),
          ])
        case .and(let filters):
          return JSONObject([
            ("type", .string("and")),
            ("filters", .array(filters.map { .object($0.encodeWire()) })),
          ])
        case .or(let filters):
          return JSONObject([
            ("type", .string("or")),
            ("filters", .array(filters.map { .object($0.encodeWire()) })),
          ])
        }
      }
    }

    /// Ranker algorithm used for file search result scoring.
    public enum Ranker: String, Sendable, Hashable, Codable {
      /// Automatic server-selected ranker (`"auto"`).
      case auto
      /// Dated default ranker (`"default-2024-11-15"`).
      case default20241115 = "default-2024-11-15"
    }

    /// Reciprocal rank fusion weights balancing semantic embeddings and sparse keyword search.
    public struct HybridSearch: Sendable, Hashable, Codable {
      /// Nonnegative weight for semantic embedding matches (`embedding_weight`).
      public var embeddingWeight: Double
      /// Nonnegative weight for sparse keyword matches (`text_weight`).
      public var textWeight: Double

      /// Creates hybrid-search ranking weights.
      public init(embeddingWeight: Double, textWeight: Double) {
        self.embeddingWeight = embeddingWeight
        self.textWeight = textWeight
      }

      func validate() throws {
        guard embeddingWeight.isFinite, textWeight.isFinite,
          embeddingWeight >= 0, textWeight >= 0,
          embeddingWeight > 0 || textWeight > 0
        else {
          throw RemoteModelError.invalidConfiguration(
            message: "FileSearch hybridSearch weights must be finite, nonnegative, and not both zero."
          )
        }
      }

      func encodeWire() -> JSONObject {
        JSONObject([
          ("embedding_weight", .double(embeddingWeight)),
          ("text_weight", .double(textWeight)),
        ])
      }
    }

    /// Ranking options applied to file-search candidate passages (`ranking_options`).
    public struct RankingOptions: Sendable, Hashable, Codable {
      /// Ranker algorithm (`ranker`), if specified.
      public var ranker: Ranker?
      /// Minimum ranking score threshold (`0.0...1.0`), if specified.
      public var scoreThreshold: Double? {
        didSet { scoreThreshold = scoreThreshold.map { $0.clampedUnitInterval(default: 0.0) } }
      }
      /// Hybrid semantic/keyword fusion weights (`hybrid_search`), if specified.
      public var hybridSearch: HybridSearch?

      /// Creates file-search ranking options.
      public init(
        ranker: Ranker? = nil,
        scoreThreshold: Double? = nil,
        hybridSearch: HybridSearch? = nil,
      ) {
        self.ranker = ranker
        self.scoreThreshold = scoreThreshold.map { $0.clampedUnitInterval(default: 0.0) }
        self.hybridSearch = hybridSearch
      }

      private enum CodingKeys: String, CodingKey {
        case ranker, scoreThreshold, hybridSearch
      }

      /// Decodes ranking options while enforcing the `0.0...1.0` clamp on ``scoreThreshold``.
      public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
          ranker: try container.decodeIfPresent(Ranker.self, forKey: .ranker),
          scoreThreshold: try container.decodeIfPresent(Double.self, forKey: .scoreThreshold),
          hybridSearch: try container.decodeIfPresent(HybridSearch.self, forKey: .hybridSearch),
        )
      }

      func validate() throws {
        try hybridSearch?.validate()
      }

      func encodeWire() -> JSONObject? {
        var obj = JSONObject()
        if let ranker { obj["ranker"] = .string(ranker.rawValue) }
        if let scoreThreshold { obj["score_threshold"] = .double(scoreThreshold) }
        if let hybridSearch { obj["hybrid_search"] = .object(hybridSearch.encodeWire()) }
        return obj.isEmpty ? nil : obj
      }
    }

    /// Vector store identifiers to search.
    public var vectorStoreIDs: [String]
    /// Maximum number of results to retrieve (`1...50`), if specified.
    public var maxNumResults: Int? {
      didSet { maxNumResults = maxNumResults.map { min(max($0, 1), 50) } }
    }
    /// Optional attribute comparison or compound filter (`filters`).
    public var filters: Filter?
    /// Optional ranking algorithm, score threshold, and hybrid search weights (`ranking_options`).
    public var rankingOptions: RankingOptions?
    /// Automatically add `"file_search_call.results"` to `include` (default `true`).
    public var includesResults: Bool

    /// Creates an OpenAI Responses `file_search` hosted tool configuration.
    public init(
      vectorStoreIDs: [String],
      maxNumResults: Int? = nil,
      filters: Filter? = nil,
      rankingOptions: RankingOptions? = nil,
      includesResults: Bool = true,
    ) {
      self.vectorStoreIDs = vectorStoreIDs
      self.maxNumResults = maxNumResults.map { min(max($0, 1), 50) }
      self.filters = filters
      self.rankingOptions = rankingOptions
      self.includesResults = includesResults
    }

    func validate() throws {
      guard !vectorStoreIDs.isEmpty,
        vectorStoreIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
      else {
        throw RemoteModelError.invalidConfiguration(
          message: "FileSearch requires at least one non-empty vectorStoreID."
        )
      }
      try filters?.validate()
      try rankingOptions?.validate()
    }

    func encodeWire() -> JSONObject {
      var obj = JSONObject([
        ("type", .string("file_search")),
        ("vector_store_ids", .array(vectorStoreIDs.map(JSONValue.string))),
      ])
      if let maxNumResults { obj["max_num_results"] = .integer(Int64(maxNumResults)) }
      if let filters { obj["filters"] = .object(filters.encodeWire()) }
      if let rankingObj = rankingOptions?.encodeWire() {
        obj["ranking_options"] = .object(rankingObj)
      }
      return obj
    }
  }
}
