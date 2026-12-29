import Foundation
public import RemoteFoundationModelsCore

extension OpenRouter {
  /// OpenRouter routing variant suffixes appended to a model identifier.
  public enum RoutingVariant: String, Sendable, Hashable, Codable, CaseIterable {
    /// Prioritize highest-throughput endpoints (`:nitro`).
    case nitro
    /// Prioritize lowest-cost endpoints (`:floor`).
    case floor
    /// Prioritize endpoints tuned for tool-calling reliability (`:exacto`).
    case exacto

    /// Wire suffix including the leading colon (for example `":nitro"`).
    public var suffix: String { ":\(rawValue)" }

    /// Appends this routing variant suffix to `modelID`.
    ///
    /// Preserves existing suffixes such as `:free` and avoids duplicating this variant.
    public func applying(to modelID: String) -> String {
      ModelID.applying([self], to: modelID)
    }
  }

  /// Well-known OpenRouter dynamic router model identifiers.
  public enum Router: String, Sendable, Hashable, Codable, CaseIterable {
    /// OpenRouter Auto Router (`openrouter/auto`).
    case auto = "openrouter/auto"
    /// OpenRouter Free Models Router (`openrouter/free`).
    case free = "openrouter/free"

    /// Wire model identifier string for this router alias.
    public var modelID: String { rawValue }

    /// Composes this router alias with a single routing variant suffix.
    public func with(_ variant: RoutingVariant) -> String {
      ModelID.applying([variant], to: rawValue)
    }

    /// Composes this router alias with one or more routing variant suffixes in order.
    public func with(variants: [RoutingVariant]) -> String {
      ModelID.applying(variants, to: rawValue)
    }
  }

  /// Helpers for composing OpenRouter model identifiers, routing variants, and router aliases.
  public enum ModelID: Sendable {
    /// OpenRouter Auto Router model identifier (`"openrouter/auto"`).
    public static let auto: String = Router.auto.rawValue
    /// OpenRouter Free Models Router model identifier (`"openrouter/free"`).
    public static let free: String = Router.free.rawValue

    /// Appends a routing variant suffix to `modelID`.
    ///
    /// Trims surrounding whitespace and returns an empty string unchanged when `modelID` is blank.
    public static func applying(
      _ variant: RoutingVariant,
      to modelID: String,
    ) -> String {
      applying([variant], to: modelID)
    }

    /// Appends routing variant suffixes to `modelID` in order.
    ///
    /// Preserves existing catalog suffixes (such as `:free`). If a requested routing variant is
    /// already present, it is moved to the end so the last sorting variant wins without duplication.
    public static func applying(
      _ variants: [RoutingVariant],
      to modelID: String,
    ) -> String {
      let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return "" }
      guard !variants.isEmpty else { return trimmed }

      let components = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
      guard let base = components.first, !base.isEmpty else { return trimmed }

      var suffixes = components.dropFirst().filter { !$0.isEmpty }
      for variant in variants {
        suffixes.removeAll { $0.lowercased() == variant.rawValue }
        suffixes.append(variant.rawValue)
      }
      return ([base] + suffixes).joined(separator: ":")
    }

    static func isDynamicRouter(_ modelID: String) -> Bool {
      let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let base = trimmed.split(separator: ":", maxSplits: 1).first.map(String.init) ?? trimmed
      return Router.allCases.contains { $0.rawValue == base }
    }

    static func canonicalOriginModelID(for modelID: String) -> String {
      let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return "" }
      let components = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
      guard let base = components.first, !base.isEmpty else { return trimmed }
      let variantNames = Set(RoutingVariant.allCases.map(\.rawValue))
      let kept = components.dropFirst().filter { !variantNames.contains($0.lowercased()) }
      return ([base] + kept).joined(separator: ":")
    }
  }

  /// Per-percentile cutoff thresholds for OpenRouter latency or throughput preferences.
  public struct PercentileCutoffs: Sendable, Hashable {
    /// 50th percentile (median) threshold.
    public var p50: Double?
    /// 75th percentile threshold.
    public var p75: Double?
    /// 90th percentile threshold.
    public var p90: Double?
    /// 99th percentile threshold.
    public var p99: Double?

    /// Creates per-percentile cutoff thresholds (`p50`, `p75`, `p90`, `p99`).
    public init(
      p50: Double? = nil,
      p75: Double? = nil,
      p90: Double? = nil,
      p99: Double? = nil,
    ) {
      self.p50 = p50
      self.p75 = p75
      self.p90 = p90
      self.p99 = p99
    }

    /// Whether all percentile thresholds are `nil`.
    public var isEmpty: Bool { p50 == nil && p75 == nil && p90 == nil && p99 == nil }

    func validate(fieldPath: String) throws {
      for value in [p50, p75, p90, p99] {
        try validateNonNegativeFinite(value, fieldPath: fieldPath)
      }
    }

    func encodedJSONObject() -> JSONObject? {
      var object = JSONObject()
      if let p50 { object["p50"] = openRouterJSONNumber(p50) }
      if let p75 { object["p75"] = openRouterJSONNumber(p75) }
      if let p90 { object["p90"] = openRouterJSONNumber(p90) }
      if let p99 { object["p99"] = openRouterJSONNumber(p99) }
      return object.isEmpty ? nil : object
    }
  }

  /// Scalar or per-percentile threshold for OpenRouter provider routing preferences.
  public enum PerformanceThreshold: Sendable, Hashable {
    /// Single scalar threshold applied to the median (`p50`).
    case scalar(Double)
    /// Explicit per-percentile cutoff thresholds (`p50`, `p75`, `p90`, `p99`).
    case percentiles(PercentileCutoffs)

    /// Convenience factory for per-percentile cutoff thresholds.
    public static func percentiles(
      p50: Double? = nil,
      p75: Double? = nil,
      p90: Double? = nil,
      p99: Double? = nil,
    ) -> Self {
      .percentiles(PercentileCutoffs(p50: p50, p75: p75, p90: p90, p99: p99))
    }

    /// Whether this threshold carries no serialized values.
    public var isEmpty: Bool {
      switch self {
      case .scalar: false
      case .percentiles(let cutoffs): cutoffs.isEmpty
      }
    }

    func validate(fieldPath: String) throws {
      switch self {
      case .scalar(let value):
        try validateNonNegativeFinite(value, fieldPath: fieldPath)
      case .percentiles(let cutoffs):
        try cutoffs.validate(fieldPath: fieldPath)
      }
    }

    func encodedJSONValue() -> JSONValue? {
      switch self {
      case .scalar(let value):
        openRouterJSONNumber(value)
      case .percentiles(let cutoffs):
        cutoffs.encodedJSONObject().map(JSONValue.object)
      }
    }
  }

  /// Maximum price caps (USD) for OpenRouter provider routing (`provider.max_price`).
  public struct MaxPrice: Sendable, Hashable {
    /// Maximum price per million prompt tokens.
    public var prompt: Double?
    /// Maximum price per million completion tokens.
    public var completion: Double?
    /// Maximum price per image.
    public var image: Double?
    /// Maximum price per audio unit.
    public var audio: Double?
    /// Maximum flat price per request.
    public var request: Double?

    /// Creates maximum price caps for OpenRouter upstream provider filtering.
    public init(
      prompt: Double? = nil,
      completion: Double? = nil,
      image: Double? = nil,
      audio: Double? = nil,
      request: Double? = nil,
    ) {
      self.prompt = prompt
      self.completion = completion
      self.image = image
      self.audio = audio
      self.request = request
    }

    /// Whether all price caps are `nil`.
    public var isEmpty: Bool {
      prompt == nil && completion == nil && image == nil && audio == nil && request == nil
    }

    func validate() throws {
      for value in [prompt, completion, image, audio, request] {
        try validateNonNegativeFinite(value, fieldPath: "provider.maxPrice")
      }
    }

    func encodedJSONObject() -> JSONObject? {
      var object = JSONObject()
      if let prompt { object["prompt"] = openRouterJSONNumber(prompt) }
      if let completion { object["completion"] = openRouterJSONNumber(completion) }
      if let image { object["image"] = openRouterJSONNumber(image) }
      if let audio { object["audio"] = openRouterJSONNumber(audio) }
      if let request { object["request"] = openRouterJSONNumber(request) }
      return object.isEmpty ? nil : object
    }
  }

  /// Upstream provider routing preferences serialized to OpenRouter's `provider` request object.
  public struct ProviderPreferences: Sendable, Hashable {
    /// Upstream prompt data collection policy (`provider.data_collection`).
    public enum DataCollection: String, Sendable, Hashable, Codable, CaseIterable {
      /// Allow providers that may store or train on prompts (`"allow"`).
      case allow
      /// Exclude providers that may store or train on prompts (`"deny"`).
      case deny
    }

    /// Extensible OpenRouter quantization level identifier (`provider.quantizations`).
    public struct Quantization: RawRepresentable, Sendable, Hashable, Codable, ExpressibleByStringLiteral {
      /// Wire quantization string (for example `"fp8"` or `"bf16"`).
      public let rawValue: String

      /// Creates a quantization identifier from its wire string.
      public init(rawValue: String) {
        self.rawValue = rawValue
      }

      /// Creates a quantization identifier from a string literal.
      public init(stringLiteral value: String) {
        self.rawValue = value
      }

      /// 4-bit integer quantization (`"int4"`).
      public static let int4 = Self(rawValue: "int4")
      /// 8-bit integer quantization (`"int8"`).
      public static let int8 = Self(rawValue: "int8")
      /// 4-bit floating-point quantization (`"fp4"`).
      public static let fp4 = Self(rawValue: "fp4")
      /// Microscaling 4-bit floating-point quantization (`"mxfp4"`).
      public static let mxfp4 = Self(rawValue: "mxfp4")
      /// NVIDIA 4-bit floating-point quantization (`"nvfp4"`).
      public static let nvfp4 = Self(rawValue: "nvfp4")
      /// 6-bit floating-point quantization (`"fp6"`).
      public static let fp6 = Self(rawValue: "fp6")
      /// 8-bit floating-point quantization (`"fp8"`).
      public static let fp8 = Self(rawValue: "fp8")
      /// Microscaling 8-bit floating-point quantization (`"mxfp8"`).
      public static let mxfp8 = Self(rawValue: "mxfp8")
      /// 16-bit IEEE floating-point quantization (`"fp16"`).
      public static let fp16 = Self(rawValue: "fp16")
      /// 16-bit brain floating-point quantization (`"bf16"`).
      public static let bf16 = Self(rawValue: "bf16")
      /// 32-bit floating-point precision (`"fp32"`).
      public static let fp32 = Self(rawValue: "fp32")
      /// Unknown upstream quantization (`"unknown"`).
      public static let unknown = Self(rawValue: "unknown")
    }

    /// Upstream provider sorting preference supporting both string and `{by, partition}` object forms.
    public enum Sort: Sendable, Hashable {
      /// Metric used to rank eligible upstream endpoints.
      public enum Strategy: String, Sendable, Hashable, Codable, CaseIterable {
        /// Sort by lowest price (`"price"`).
        case price
        /// Sort by highest throughput (`"throughput"`).
        case throughput
        /// Sort by lowest latency (`"latency"`).
        case latency
        /// Sort by tool-calling quality signals (`"exacto"`).
        case exacto
      }

      /// Partitioning policy when sorting across fallback models.
      public enum Partition: String, Sendable, Hashable, Codable, CaseIterable {
        /// Group endpoints by model before sorting (`"model"`).
        case model
        /// Sort globally across fallback models without grouping (`"none"`).
        case none
      }

      /// Shorthand string sort form (for example `"price"`).
      case strategy(Strategy)
      /// Object sort form specifying `by` (`{"by": ...}`).
      case byStrategy(Strategy)
      /// Object sort form specifying both `by` and `partition` (`{"by": ..., "partition": ...}`).
      case partitioned(by: Strategy, partition: Partition)
      /// Object sort form specifying only `partition` (`{"partition": ...}`).
      case partitionOnly(Partition)

      /// Shorthand `"price"` sort strategy.
      public static let price: Self = .strategy(.price)
      /// Shorthand `"throughput"` sort strategy.
      public static let throughput: Self = .strategy(.throughput)
      /// Shorthand `"latency"` sort strategy.
      public static let latency: Self = .strategy(.latency)
      /// Shorthand `"exacto"` sort strategy.
      public static let exacto: Self = .strategy(.exacto)

      /// Creates the object sort form specifying `by` (`{"by": strategy}`).
      public static func by(_ strategy: Strategy) -> Self {
        .byStrategy(strategy)
      }

      /// Creates the object sort form specifying both `by` and `partition` (`{"by": strategy, "partition": partition}`).
      public static func by(_ strategy: Strategy, partition: Partition) -> Self {
        .partitioned(by: strategy, partition: partition)
      }

      /// Creates the object sort form specifying only `partition` (`{"partition": partition}`).
      public static func partition(_ partition: Partition) -> Self {
        .partitionOnly(partition)
      }

      func encodedJSONValue() -> JSONValue {
        switch self {
        case .strategy(let strategy):
          return .string(strategy.rawValue)
        case .byStrategy(let strategy):
          return .object(["by": .string(strategy.rawValue)])
        case .partitioned(let strategy, let partition):
          return .object([
            "by": .string(strategy.rawValue),
            "partition": .string(partition.rawValue),
          ])
        case .partitionOnly(let partition):
          return .object(["partition": .string(partition.rawValue)])
        }
      }
    }

    /// Ordered list of provider or endpoint slugs to try first (`order`).
    public var order: [String]?
    /// Whether OpenRouter may fall back to other upstream providers (`allow_fallbacks`).
    public var allowFallbacks: Bool?
    /// Restrict routing to providers supporting every parameter in the request (`require_parameters`).
    public var requireParameters: Bool?
    /// Upstream prompt data collection policy (`data_collection`).
    public var dataCollection: DataCollection?
    /// Enforce Zero Data Retention upstream endpoints (`zdr`).
    public var zdr: Bool?
    /// Restrict routing to models permitting text distillation (`enforce_distillable_text`).
    public var enforceDistillableText: Bool?
    /// Allowlist of provider or endpoint slugs (`only`).
    public var only: [String]?
    /// Blocklist of provider or endpoint slugs (`ignore`).
    public var ignore: [String]?
    /// Allowed quantization levels (`quantizations`).
    public var quantizations: [Quantization]?
    /// Upstream endpoint sorting policy (`sort`).
    public var sort: Sort?
    /// Soft minimum throughput preference in tokens/second (`preferred_min_throughput`).
    public var preferredMinThroughput: PerformanceThreshold?
    /// Soft maximum latency preference in seconds (`preferred_max_latency`).
    public var preferredMaxLatency: PerformanceThreshold?
    /// Hard maximum price filter (`max_price`).
    public var maxPrice: MaxPrice?

    /// Creates OpenRouter upstream provider routing preferences.
    public init(
      order: [String]? = nil,
      allowFallbacks: Bool? = nil,
      requireParameters: Bool? = nil,
      dataCollection: DataCollection? = nil,
      zdr: Bool? = nil,
      enforceDistillableText: Bool? = nil,
      only: [String]? = nil,
      ignore: [String]? = nil,
      quantizations: [Quantization]? = nil,
      sort: Sort? = nil,
      preferredMinThroughput: PerformanceThreshold? = nil,
      preferredMaxLatency: PerformanceThreshold? = nil,
      maxPrice: MaxPrice? = nil,
    ) {
      self.order = order
      self.allowFallbacks = allowFallbacks
      self.requireParameters = requireParameters
      self.dataCollection = dataCollection
      self.zdr = zdr
      self.enforceDistillableText = enforceDistillableText
      self.only = only
      self.ignore = ignore
      self.quantizations = quantizations
      self.sort = sort
      self.preferredMinThroughput = preferredMinThroughput
      self.preferredMaxLatency = preferredMaxLatency
      self.maxPrice = maxPrice
    }

    /// Whether no preference field would be serialized into the `provider` request object.
    public var isEmpty: Bool {
      (order?.isEmpty ?? true)
        && allowFallbacks == nil
        && requireParameters == nil
        && dataCollection == nil
        && zdr == nil
        && enforceDistillableText == nil
        && (only?.isEmpty ?? true)
        && (ignore?.isEmpty ?? true)
        && (quantizations?.isEmpty ?? true)
        && sort == nil
        && (preferredMinThroughput?.isEmpty ?? true)
        && (preferredMaxLatency?.isEmpty ?? true)
        && (maxPrice?.isEmpty ?? true)
    }

    func validate() throws {
      try validateNonBlankStrings(order, fieldPath: "provider.order")
      try validateNonBlankStrings(only, fieldPath: "provider.only")
      try validateNonBlankStrings(ignore, fieldPath: "provider.ignore")
      try validateNonBlankStrings(quantizations?.map(\.rawValue), fieldPath: "provider.quantizations")
      try preferredMinThroughput?.validate(fieldPath: "provider.preferredMinThroughput")
      try preferredMaxLatency?.validate(fieldPath: "provider.preferredMaxLatency")
      try maxPrice?.validate()
    }

    func encodedJSONObject() -> JSONObject? {
      var object = JSONObject()
      if let order, !order.isEmpty {
        object["order"] = .array(order.map { .string($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
      }
      if let allowFallbacks {
        object["allow_fallbacks"] = .bool(allowFallbacks)
      }
      if let requireParameters {
        object["require_parameters"] = .bool(requireParameters)
      }
      if let dataCollection {
        object["data_collection"] = .string(dataCollection.rawValue)
      }
      if let zdr {
        object["zdr"] = .bool(zdr)
      }
      if let enforceDistillableText {
        object["enforce_distillable_text"] = .bool(enforceDistillableText)
      }
      if let only, !only.isEmpty {
        object["only"] = .array(only.map { .string($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
      }
      if let ignore, !ignore.isEmpty {
        object["ignore"] = .array(ignore.map { .string($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
      }
      if let quantizations, !quantizations.isEmpty {
        object["quantizations"] = .array(
          quantizations.map { .string($0.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
        )
      }
      if let sort {
        object["sort"] = sort.encodedJSONValue()
      }
      if let preferredMinThroughput, let encoded = preferredMinThroughput.encodedJSONValue() {
        object["preferred_min_throughput"] = encoded
      }
      if let preferredMaxLatency, let encoded = preferredMaxLatency.encodedJSONValue() {
        object["preferred_max_latency"] = encoded
      }
      if let maxPrice, let encoded = maxPrice.encodedJSONObject() {
        object["max_price"] = .object(encoded)
      }
      return object.isEmpty ? nil : object
    }
  }

  /// OpenRouter routing and fallback configuration for `OpenAIChatCompletionsModel` and
  /// `OpenAIResponsesModel`.
  public struct Options: Sendable, Hashable {
    /// Controls opaque reasoning replay across turns on OpenRouter-configured models.
    public enum ReasoningReplay: Sendable, Hashable {
      /// Replay same-origin reasoning on pinned single models (using the dialect's configured
      /// scope, defaulting to `.currentTurn`), and disable opaque reasoning signature replay
      /// automatically when cross-model fallbacks (`models` / `fallbacks`) or dynamic router
      /// aliases (`openrouter/auto`, `openrouter/free`) are active.
      case automatic
      /// Never replay opaque reasoning signatures or `reasoning_details` across turns.
      case disabled
      /// Replay same-origin reasoning in the given scope (`.currentTurn` or `.allTurns`).
      ///
      /// Served-model Canonical Origin checks block replaying signatures recorded from a different
      /// prior served model. When combined with cross-model `models`/`fallbacks` or dynamic routers,
      /// server-side failover during the upcoming request cannot be predicted before dispatch; prefer
      /// ``automatic`` for cross-model routing.
      case replay(scope: ReasoningReplayScope = .currentTurn)
    }

    /// Maximum number of backup models permitted in ``fallbacks``.
    public static let maxFallbacksCount = 3

    /// Upstream provider routing preferences serialized to OpenRouter's `provider` object when non-empty.
    public var provider: ProviderPreferences?
    /// Ordered candidate model identifiers serialized to OpenRouter's `models` array alongside the
    /// model's primary `id` (`model`, tried first).
    ///
    /// Mutually exclusive with ``fallbacks``. When non-`nil`, must contain at least one non-blank
    /// model identifier (no fixed upper bound).
    public var models: [String]?
    /// Capped shorthand (1 to ``maxFallbacksCount`` entries) for backup model identifiers tried
    /// after the model's primary `id`, serialized onto OpenRouter's `models` failover array on
    /// OpenAI Chat Completions and Responses routes.
    ///
    /// Mutually exclusive with ``models``.
    public var fallbacks: [String]?
    /// Opaque reasoning replay policy across turns (defaults to ``ReasoningReplay/automatic``).
    public var reasoningReplay: ReasoningReplay

    /// Default OpenRouter options with no provider routing or fallback overrides.
    public static let `default` = Self()

    /// Creates OpenRouter routing and cross-model fallback options.
    public init(
      provider: ProviderPreferences? = nil,
      models: [String]? = nil,
      fallbacks: [String]? = nil,
      reasoningReplay: ReasoningReplay = .automatic,
    ) {
      self.provider = provider
      self.models = models
      self.fallbacks = fallbacks
      self.reasoningReplay = reasoningReplay
    }

    var hasCrossModelFallbacks: Bool {
      !(models ?? []).isEmpty || !(fallbacks ?? []).isEmpty
    }

    func validate() throws {
      try provider?.validate()

      if models != nil, fallbacks != nil {
        throw RemoteModelError.invalidConfiguration(
          message: "OpenRouter `models` and `fallbacks` are mutually exclusive; specify at most one."
        )
      }

      if let models {
        guard !models.isEmpty else {
          throw RemoteModelError.invalidConfiguration(
            message: "OpenRouter `models` must contain at least one model identifier."
          )
        }
        try validateNonBlankStrings(models, fieldPath: "`models`")
      }

      if let fallbacks {
        guard !fallbacks.isEmpty else {
          throw RemoteModelError.invalidConfiguration(
            message: "OpenRouter `fallbacks` must contain at least one model identifier."
          )
        }
        guard fallbacks.count <= Self.maxFallbacksCount else {
          throw RemoteModelError.invalidConfiguration(
            message: "OpenRouter `fallbacks` accepts at most \(Self.maxFallbacksCount) model identifiers."
          )
        }
        try validateNonBlankStrings(fallbacks, fieldPath: "`fallbacks`")
      }
    }

    func apply(to body: inout JSONObject) {
      if let providerObject = provider?.encodedJSONObject() {
        body["provider"] = .object(providerObject)
      }
      if let failoverModels = models ?? fallbacks, !failoverModels.isEmpty {
        body["models"] = .array(
          failoverModels.map { .string($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        )
      }
    }
  }
}

private func validateNonBlankStrings(_ values: [String]?, fieldPath: String) throws {
  guard let values else { return }
  for value in values where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    throw RemoteModelError.invalidConfiguration(
      message: "OpenRouter \(fieldPath) must not contain empty values."
    )
  }
}

private func validateNonNegativeFinite(_ value: Double?, fieldPath: String) throws {
  guard let value else { return }
  guard value.isFinite, value >= 0 else {
    throw RemoteModelError.invalidConfiguration(
      message: "OpenRouter \(fieldPath) must be a finite, non-negative number."
    )
  }
}

private func openRouterJSONNumber(_ value: Double) -> JSONValue {
  let normalized = value == 0 ? 0.0 : value
  if let integer = Int64(exactly: normalized) {
    return .integer(integer)
  }
  return .double(normalized)
}
