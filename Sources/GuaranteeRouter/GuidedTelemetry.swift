/// Per-provider counters, as of one snapshot.
public struct ProviderStats: Sendable, Equatable {
    public let provider: ProviderID
    public var attempts: Int64 = 0
    public var usable: Int64 = 0
    public var schemaMisses: Int64 = 0
    /// Truncated, refused, undecodable, invariant-violating, unexpected stops, adapter errors and
    /// adapter cancellations.
    public var otherFailures: Int64 = 0
    /// Usage the adapters reported (which may differ from what a provider bills).
    public var reportedTokens: Int64 = 0
    public var wastedTokens: Int64 = 0
    /// Price of the wasted tokens, from the manifest, in millionths of a US dollar. Input and
    /// output are each rounded down, per attempt.
    public var wastedMicroUSD: Int64 = 0

    public init(provider: ProviderID) { self.provider = provider }

    /// Schema misses per attempt, in percent (integer, rounded down). 0 when there are no attempts.
    public var schemaMissPercent: Int64 {
        guard attempts > 0 else { return 0 }
        return Saturating.multiply(schemaMisses, 100) / attempts
    }
}

/// Aggregates `GuidedReport`s per provider, for the length of the process (nothing is persisted).
/// One `record` call per `route` call, so a report is counted whole or not at all.
public actor GuidedTelemetry {
    private var stats: [ProviderID: ProviderStats] = [:]
    private var routes: Int64 = 0

    public init() {}

    public func record(_ report: GuidedReport, manifests: [ProviderID: ProviderManifest]) {
        routes = Saturating.add(routes, 1)
        for attempt in report.attempts {
            var entry = stats[attempt.provider] ?? ProviderStats(provider: attempt.provider)
            entry.attempts = Saturating.add(entry.attempts, 1)
            entry.reportedTokens = Saturating.add(entry.reportedTokens, attempt.usage.total)
            switch attempt.result {
            case .usable:
                entry.usable = Saturating.add(entry.usable, 1)
            case .schemaMiss:
                entry.schemaMisses = Saturating.add(entry.schemaMisses, 1)
            default:
                entry.otherFailures = Saturating.add(entry.otherFailures, 1)
            }
            if !attempt.result.isUsable {
                entry.wastedTokens = Saturating.add(entry.wastedTokens, attempt.usage.total)
                if let manifest = manifests[attempt.provider] {
                    entry.wastedMicroUSD = Saturating.add(entry.wastedMicroUSD, Self.price(attempt.usage, manifest))
                }
            }
            stats[attempt.provider] = entry
        }
    }

    /// Every provider seen so far, sorted by ID.
    public func snapshot() -> [ProviderStats] {
        stats.values.sorted { $0.provider < $1.provider }
    }

    public func routeCount() -> Int64 { routes }

    /// Price of `usage` at `manifest`'s rates, in millionths of a US dollar, rounded down.
    static func price(_ usage: TokenUsage, _ manifest: ProviderManifest) -> Int64 {
        let input = Saturating.multiply(usage.input, manifest.inputMicroUSDPerMillionTokens) / 1_000_000
        let output = Saturating.multiply(usage.output, manifest.outputMicroUSDPerMillionTokens) / 1_000_000
        return Saturating.add(input, output)
    }
}
