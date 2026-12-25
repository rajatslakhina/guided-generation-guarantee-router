/// A value the router can produce. Decoding checks the shape; `invariantViolations()` checks the
/// meaning, because a value that matches the schema can still be wrong (a check-out date before
/// the check-in date, a negative count).
public protocol GuidedValue: Decodable, Sendable {
    /// Every domain rule this value breaks, as short human-readable names. Empty means usable.
    func invariantViolations() -> [String]
}

/// How one feature may use the providers. The defaults fail closed: on-device only, two attempts,
/// no relaxed retry.
public struct FeaturePolicy: Sendable, Equatable {
    public var name: String
    /// Providers to try, in order. An ID the router does not know is skipped and reported.
    public var providerOrder: [ProviderID]
    /// Which declared privacy classes this feature's prompt may go to. Defaults to `[.onDevice]`.
    /// The router trusts each adapter's `manifest.privacy`; it cannot see where `generate` sends
    /// the prompt.
    public var allowedPrivacy: Set<PrivacyClass>
    /// Skip every provider whose manifest says `.bestEffort`.
    public var requiresEnforcedSchema: Bool
    /// Try `JSONRepair` when the raw text does not decode.
    public var allowsRepair: Bool
    /// After a schema miss on the strict schema, ask the same provider once more with the relaxed
    /// schema (needs `GuidedSchema.relaxed`).
    public var allowsRelaxedRetry: Bool
    /// Upper bound on provider calls for one `route` call. At least 1, also after a later assignment.
    public var maxAttempts: Int { didSet { maxAttempts = max(1, maxAttempts) } }
    /// The router starts an attempt only if its reservation (the input estimate plus its output
    /// cap) fits what is left of this budget. At least 0. Each finished attempt is charged its
    /// reservation or its reported usage, whichever is larger, so an adapter that reports too few
    /// tokens cannot make room for more attempts. This gates attempts; it does not cap the bill:
    /// a prompt longer than `estimatedInputTokens`, or an adapter that ignores `maxOutputTokens`,
    /// is billed more than its reservation.
    public var tokenBudget: Int64 { didSet { tokenBudget = max(0, tokenBudget) } }
    /// No new attempt starts once this many milliseconds have passed. At least 0, also after a
    /// later assignment. An attempt that
    /// is already running is not interrupted; cancel the calling task for that.
    public var latencyBudgetMilliseconds: Int64 { didSet { latencyBudgetMilliseconds = max(0, latencyBudgetMilliseconds) } }
    /// Output cap per attempt; the router uses the smaller of this and the provider's own cap.
    /// At least 1.
    public var maxOutputTokens: Int64 { didSet { maxOutputTokens = max(1, maxOutputTokens) } }
    /// Your estimate of the prompt's input tokens, used for the reservation and the context check.
    /// The router never measures the prompt. At least 0.
    public var estimatedInputTokens: Int64 { didSet { estimatedInputTokens = max(0, estimatedInputTokens) } }

    public init(
        name: String,
        providerOrder: [ProviderID],
        allowedPrivacy: Set<PrivacyClass> = [.onDevice],
        requiresEnforcedSchema: Bool = false,
        allowsRepair: Bool = true,
        allowsRelaxedRetry: Bool = false,
        maxAttempts: Int = 2,
        tokenBudget: Int64 = 8_000,
        latencyBudgetMilliseconds: Int64 = 10_000,
        maxOutputTokens: Int64 = 1_024,
        estimatedInputTokens: Int64 = 500
    ) {
        self.name = name
        self.providerOrder = providerOrder
        self.allowedPrivacy = allowedPrivacy
        self.requiresEnforcedSchema = requiresEnforcedSchema
        self.allowsRepair = allowsRepair
        self.allowsRelaxedRetry = allowsRelaxedRetry
        self.maxAttempts = max(1, maxAttempts)
        self.tokenBudget = max(0, tokenBudget)
        self.latencyBudgetMilliseconds = max(0, latencyBudgetMilliseconds)
        self.maxOutputTokens = max(1, maxOutputTokens)
        self.estimatedInputTokens = max(0, estimatedInputTokens)
    }
}

/// Why the router did not make a call: either a provider was never called, or (for
/// `relaxedRetryOverTokenBudget`) its relaxed retry was not made after a strict attempt.
public enum SkipReason: Sendable, Equatable {
    case unknownProvider
    case listedTwice
    case privacyNotAllowed(PrivacyClass)
    case schemaNotEnforced
    case overTokenBudget(reserved: Int64, remaining: Int64)
    /// The provider was called with the strict schema; its relaxed retry did not fit the budget.
    case relaxedRetryOverTokenBudget(reserved: Int64, remaining: Int64)
    case contextTooSmall(needed: Int64, available: Int64)
}

public struct SkippedProvider: Sendable, Equatable {
    public let provider: ProviderID
    public let reason: SkipReason

    public init(provider: ProviderID, reason: SkipReason) {
        self.provider = provider
        self.reason = reason
    }
}

/// What one provider call produced.
public enum AttemptResult: Sendable, Equatable {
    case usable(repairs: [RepairKind])
    /// `schema_enforcement_failed` (Claude API) or `ProviderError.responseDidNotMatchSchema` (Bedrock 400).
    case schemaMiss
    case truncated
    case refused
    case undecodable
    case invariantViolated([String])
    case unexpectedStop(String)
    case providerFailed(ProviderError)
    /// The adapter threw `CancellationError`.
    case cancelled

    public var isUsable: Bool {
        if case .usable = self { return true }
        return false
    }
}

public struct AttemptRecord: Sendable, Equatable {
    public let provider: ProviderID
    public let mode: SchemaMode
    public let result: AttemptResult
    /// What the adapter reported.
    public let usage: TokenUsage
    /// What the attempt cost the token budget: max(reservation, reported total).
    public let charged: Int64
    public let elapsedMilliseconds: Int64

    public init(provider: ProviderID, mode: SchemaMode, result: AttemptResult, usage: TokenUsage,
                charged: Int64, elapsedMilliseconds: Int64) {
        self.provider = provider
        self.mode = mode
        self.result = result
        self.usage = usage
        self.charged = charged
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Why the router produced no model value.
public enum GuidedFailure: Sendable, Equatable {
    /// Every listed provider was skipped (privacy, enforcement, unknown, context).
    case noEligibleProvider
    case attemptsExhausted
    /// A provider was skipped because its reservation did not fit what was left of the budget
    /// (other providers may have been tried and failed before or after it).
    case tokenBudgetExhausted
    case latencyBudgetExhausted
    /// Every eligible provider was tried and none produced a usable value.
    case allProvidersFailed
}

public enum GuidedOutcome<Value: Sendable>: Sendable {
    case valid(Value, provider: ProviderID)
    case repaired(Value, provider: ProviderID, repairs: [RepairKind])
    /// No model produced a usable value; the feature's non-AI path did.
    case fallback(Value, because: GuidedFailure)
    case failed(GuidedFailure)

    public var value: Value? {
        switch self {
        case let .valid(value, _), let .repaired(value, _, _), let .fallback(value, _): return value
        case .failed: return nil
        }
    }
}

/// Everything that happened during one `route` call.
public struct GuidedReport: Sendable, Equatable {
    public let feature: String
    public let attempts: [AttemptRecord]
    public let skipped: [SkippedProvider]
    public let elapsedMilliseconds: Int64

    public init(feature: String, attempts: [AttemptRecord], skipped: [SkippedProvider], elapsedMilliseconds: Int64) {
        self.feature = feature
        self.attempts = attempts
        self.skipped = skipped
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    /// Sum of the usage adapters reported over every attempt (which may differ from what a
    /// provider bills).
    public var reportedTokens: Int64 { attempts.reduce(0) { Saturating.add($0, $1.usage.total) } }
    /// Sum of reported usage over attempts that produced nothing usable.
    public var wastedTokens: Int64 {
        attempts.filter { !$0.result.isUsable }.reduce(0) { Saturating.add($0, $1.usage.total) }
    }
    /// What the attempts cost the token budget.
    public var chargedTokens: Int64 { attempts.reduce(0) { Saturating.add($0, $1.charged) } }
}

public struct GuidedResult<Value: Sendable>: Sendable {
    public let outcome: GuidedOutcome<Value>
    public let report: GuidedReport

    public init(outcome: GuidedOutcome<Value>, report: GuidedReport) {
        self.outcome = outcome
        self.report = report
    }
}
