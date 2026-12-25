#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Which schema a request asks for.
public enum SchemaMode: String, Sendable, Equatable, Codable {
    /// Every field the feature needs is required.
    case strict
    /// Fields the model may not be able to fill are optional or nullable, so a provider that
    /// could not match the strict schema can say "unknown" instead of inventing a value.
    case relaxed
}

/// The JSON Schemas for one feature: the strict one, and optionally a relaxed one for the
/// "retry with a looser schema" step. Both must decode into the same Swift type.
public struct GuidedSchema: Sendable, Equatable {
    public var name: String
    public var strict: String
    public var relaxed: String?

    public init(name: String, strict: String, relaxed: String? = nil) {
        self.name = name
        self.strict = strict
        self.relaxed = relaxed
    }
}

/// What the router sends to a provider adapter.
public struct GuidedRequest: Sendable, Equatable {
    public var prompt: String
    public var schemaName: String
    public var jsonSchema: String
    public var mode: SchemaMode
    /// The output cap for this attempt: the smaller of the policy's cap and the provider's.
    public var maxOutputTokens: Int64

    public init(prompt: String, schemaName: String, jsonSchema: String, mode: SchemaMode, maxOutputTokens: Int64) {
        self.prompt = prompt
        self.schemaName = schemaName
        self.jsonSchema = jsonSchema
        self.mode = mode
        self.maxOutputTokens = maxOutputTokens
    }
}

/// Why a provider finished.
public enum CompletionStopReason: Sendable, Equatable {
    case endTurn
    case maxTokens
    /// Claude models later than 5.5 with structured outputs: HTTP 200, the output does not match
    /// the schema, and the response is billed.
    case schemaEnforcementFailed
    case refusal
    case other(String)

    /// Maps a Claude Messages API `stop_reason` string. `tool_use` is `.other`, because this router
    /// handles JSON outputs, not strict tool calls.
    public init(claudeStopReason: String) {
        switch claudeStopReason {
        case "end_turn": self = .endTurn
        case "max_tokens": self = .maxTokens
        case "schema_enforcement_failed": self = .schemaEnforcementFailed
        case "refusal": self = .refusal
        default: self = .other(claudeStopReason)
        }
    }
}

/// Tokens a provider reports for one response. Negative values are stored as 0.
public struct TokenUsage: Sendable, Equatable, Codable {
    public let input: Int64
    public let output: Int64

    public init(input: Int64, output: Int64) {
        self.input = max(0, input)
        self.output = max(0, output)
    }

    private enum CodingKeys: String, CodingKey { case input, output }

    /// Decoding clamps negatives too, through `init(input:output:)`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(input: try container.decode(Int64.self, forKey: .input),
                  output: try container.decode(Int64.self, forKey: .output))
    }

    public static let zero = TokenUsage(input: 0, output: 0)
    public var total: Int64 { Saturating.add(input, output) }
}

/// One finished response from a provider adapter.
public struct ProviderResponse: Sendable, Equatable {
    public var text: String
    public var stopReason: CompletionStopReason
    public var usage: TokenUsage

    public init(text: String, stopReason: CompletionStopReason, usage: TokenUsage) {
        self.text = text
        self.stopReason = stopReason
        self.usage = usage
    }
}

/// Errors an adapter throws. Anything else an adapter throws is recorded as `.other`.
public enum ProviderError: Error, Sendable, Equatable {
    /// The provider could not complete a response that matches the schema and said so as an error
    /// rather than a stop reason (Amazon Bedrock, for now, returns HTTP 400 for this, or ends a
    /// stream with an error). The router treats it exactly like
    /// `CompletionStopReason.schemaEnforcementFailed`, with the usage the adapter reports.
    /// Not for a request whose schema the API rejects as invalid: that is a permanent error, so
    /// map it to `.other`.
    case responseDidNotMatchSchema(usage: TokenUsage)
    case unavailable
    case rateLimited
    case other(String)
}

/// One model behind the router. Adapters wrap the real SDK (Foundation Models, the Claude API, a
/// Bedrock client) and translate its result into a `ProviderResponse` or a `ProviderError`.
///
/// Conformers must be `Sendable`; the router calls `generate` from whatever task calls `route`.
public protocol GuidedProvider: Sendable {
    var manifest: ProviderManifest { get }
    func generate(_ request: GuidedRequest) async throws -> ProviderResponse
}

/// A monotonic millisecond clock, injected so tests can move time.
public protocol MonotonicClock: Sendable {
    func nowMilliseconds() -> Int64
}

/// The system's monotonic clock (`CLOCK_MONOTONIC`), in milliseconds.
public struct SystemMonotonicClock: MonotonicClock {
    public init() {}

    public func nowMilliseconds() -> Int64 {
        var spec = timespec()
        guard clock_gettime(CLOCK_MONOTONIC, &spec) == 0 else { return 0 }
        let seconds = Int64(spec.tv_sec)
        let milliseconds = Int64(spec.tv_nsec) / 1_000_000
        return Saturating.add(Saturating.multiply(seconds, 1_000), milliseconds)
    }
}

/// Saturating `Int64` arithmetic: token totals, budgets and costs can never trap. Internal.
enum Saturating {
    static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return sum }
        return b > 0 ? .max : .min
    }

    static func subtract(_ a: Int64, _ b: Int64) -> Int64 {
        let (difference, overflow) = a.subtractingReportingOverflow(b)
        guard overflow else { return difference }
        return b < 0 ? .max : .min
    }

    static func multiply(_ a: Int64, _ b: Int64) -> Int64 {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        guard overflow else { return product }
        return (a < 0) == (b < 0) ? .max : .min
    }
}
