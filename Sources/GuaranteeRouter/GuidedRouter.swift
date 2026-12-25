import Foundation

/// Routes one schema-constrained request across providers that make different promises, and turns
/// a schema miss, a bad stop reason, unusable text, an invariant violation or a spent budget into
/// one typed outcome. Caller cancellation throws instead.
///
/// For each eligible provider, in the policy's order:
/// 1. Skip it if the attempt cap is reached or the latency budget has run out (both stop the
///    route), or if its token reservation does not fit what is left of the budget (try the next).
/// 2. Call it with the strict schema.
/// 3. Decode only when it stopped with `endTurn` (any other stop reason means the text may not
///    match the schema). If the text does not decode and the policy allows it, try `JSONRepair`.
/// 4. Check the value's domain invariants.
/// 5. After a schema miss, and only then, retry the same provider once with the relaxed schema
///    if the policy allows it.
/// If nothing produced a usable value, call the feature's non-AI fallback if there is one.
///
/// The router is a value type with no mutable state, so concurrent `route` calls cannot interfere.
/// Telemetry is recorded once per call, after the last attempt, in one actor call.
///
/// What it relies on: each adapter's manifest (privacy class, schema guarantee, caps) is declared,
/// not checked, and the token budget uses your `estimatedInputTokens`, not a measured prompt.
public struct GuidedRouter: Sendable {
    public let manifests: [ProviderID: ProviderManifest]
    private let table: [ProviderID: Entry]
    private let clock: any MonotonicClock
    private let telemetry: GuidedTelemetry?

    /// Throws `ManifestError` if any manifest is invalid (see `ManifestCheck`).
    public init(
        providers: [any GuidedProvider],
        clock: any MonotonicClock = SystemMonotonicClock(),
        telemetry: GuidedTelemetry? = nil
    ) throws {
        // Read each manifest once, so the routing table and the manifests cannot disagree.
        let entries = providers.map { (manifest: $0.manifest, provider: $0) }
        let problems = ManifestCheck.problems(in: entries.map(\.manifest))
        guard problems.isEmpty else { throw ManifestError(problems: problems) }
        var table: [ProviderID: Entry] = [:]
        for entry in entries { table[entry.manifest.id] = entry }
        self.table = table
        self.manifests = table.mapValues(\.manifest)
        self.clock = clock
        self.telemetry = telemetry
    }

    /// The providers `policy` may call, in order, and the ones it skips before any call.
    public func plan(for policy: FeaturePolicy) -> (eligible: [ProviderID], skipped: [SkippedProvider]) {
        let (entries, skipped) = makePlan(policy)
        return (entries.map(\.manifest.id), skipped)
    }

    private typealias Entry = (manifest: ProviderManifest, provider: any GuidedProvider)

    private func makePlan(_ policy: FeaturePolicy) -> (eligible: [Entry], skipped: [SkippedProvider]) {
        var eligible: [Entry] = []
        var skipped: [SkippedProvider] = []
        var seen: Set<ProviderID> = []
        for id in policy.providerOrder {
            guard seen.insert(id).inserted else {
                skipped.append(SkippedProvider(provider: id, reason: .listedTwice))
                continue
            }
            guard let entry = table[id] else {
                skipped.append(SkippedProvider(provider: id, reason: .unknownProvider))
                continue
            }
            let manifest = entry.manifest
            guard policy.allowedPrivacy.contains(manifest.privacy) else {
                skipped.append(SkippedProvider(provider: id, reason: .privacyNotAllowed(manifest.privacy)))
                continue
            }
            guard !policy.requiresEnforcedSchema || manifest.schemaGuarantee == .enforced else {
                skipped.append(SkippedProvider(provider: id, reason: .schemaNotEnforced))
                continue
            }
            let needed = Saturating.add(policy.estimatedInputTokens, outputCap(policy, manifest))
            guard needed <= manifest.contextTokens else {
                skipped.append(SkippedProvider(
                    provider: id, reason: .contextTooSmall(needed: needed, available: manifest.contextTokens)))
                continue
            }
            eligible.append(entry)
        }
        return (eligible, skipped)
    }

    /// Routes one request. Throws only `CancellationError`, and only when the calling task is
    /// cancelled: it is checked before every attempt and before the fallback runs, and the attempts
    /// made so far are recorded in telemetry first. A usable value that arrives after cancellation
    /// is still returned. An adapter that throws `CancellationError` while the caller is not
    /// cancelled is recorded as a `.cancelled` attempt, and the route moves on.
    public func route<Value: GuidedValue>(
        _ type: Value.Type,
        prompt: String,
        schema: GuidedSchema,
        policy: FeaturePolicy,
        fallback: (@Sendable () -> Value?)? = nil
    ) async throws -> GuidedResult<Value> {
        let start = clock.nowMilliseconds()
        let (eligible, staticSkips) = makePlan(policy)
        var skipped = staticSkips
        var attempts: [AttemptRecord] = []
        var charged: Int64 = 0
        var stop: GuidedFailure?
        var budgetSkipped = false

        func report() -> GuidedReport {
            GuidedReport(feature: policy.name, attempts: attempts, skipped: skipped,
                         elapsedMilliseconds: elapsed(since: start))
        }
        func finish(_ outcome: GuidedOutcome<Value>) async -> GuidedResult<Value> {
            let final = report()
            await telemetry?.record(final, manifests: manifests)
            return GuidedResult(outcome: outcome, report: final)
        }

        providers: for (manifest, provider) in eligible {
            let id = manifest.id
            var modes: [SchemaMode] = [.strict]
            while let mode = modes.first {
                modes.removeFirst()
                guard attempts.count < policy.maxAttempts else { stop = .attemptsExhausted; break providers }
                guard elapsed(since: start) < policy.latencyBudgetMilliseconds else {
                    stop = .latencyBudgetExhausted
                    break providers
                }
                let cap = outputCap(policy, manifest)
                let reservation = Saturating.add(policy.estimatedInputTokens, cap)
                let remaining = Saturating.subtract(policy.tokenBudget, charged)
                guard reservation <= remaining else {
                    let reason: SkipReason = mode == .strict
                        ? .overTokenBudget(reserved: reservation, remaining: remaining)
                        : .relaxedRetryOverTokenBudget(reserved: reservation, remaining: remaining)
                    skipped.append(SkippedProvider(provider: id, reason: reason))
                    budgetSkipped = true
                    continue providers
                }
                if Task.isCancelled {
                    await telemetry?.record(report(), manifests: manifests)
                    throw CancellationError()
                }
                let request = GuidedRequest(
                    prompt: prompt,
                    schemaName: schema.name,
                    jsonSchema: mode == .strict ? schema.strict : (schema.relaxed ?? schema.strict),
                    mode: mode,
                    maxOutputTokens: cap)
                let attemptStart = clock.nowMilliseconds()
                let (result, usage, produced) = await attempt(provider, request, policy: policy, as: Value.self)
                let cost = max(reservation, usage.total)
                charged = Saturating.add(charged, cost)
                attempts.append(AttemptRecord(
                    provider: id, mode: mode, result: result, usage: usage, charged: cost,
                    elapsedMilliseconds: elapsed(since: attemptStart)))

                // A cancelled caller is caught by the check before the next attempt or before the
                // fallback; an adapter that throws CancellationError on its own is a failed attempt.
                if result == .schemaMiss, mode == .strict, policy.allowsRelaxedRetry, schema.relaxed != nil {
                    modes.append(.relaxed)
                }
                if let (value, repairs) = produced {
                    let all = mode == .relaxed ? [RepairKind.relaxedSchema] + repairs : repairs
                    return await finish(all.isEmpty
                        ? .valid(value, provider: id)
                        : .repaired(value, provider: id, repairs: all))
                }
            }
        }

        // A caller that was cancelled while the last attempt ran (with an adapter that does not
        // pass cancellation on) gets CancellationError, not the fallback.
        if Task.isCancelled {
            await telemetry?.record(report(), manifests: manifests)
            throw CancellationError()
        }
        let failure = stop ?? (budgetSkipped ? .tokenBudgetExhausted
            : (attempts.isEmpty ? .noEligibleProvider : .allProvidersFailed))
        if let value = fallback?() {
            return await finish(.fallback(value, because: failure))
        }
        return await finish(.failed(failure))
    }

    private func attempt<Value: GuidedValue>(
        _ provider: any GuidedProvider,
        _ request: GuidedRequest,
        policy: FeaturePolicy,
        as _: Value.Type
    ) async -> (AttemptResult, TokenUsage, (Value, [RepairKind])?) {
        let response: ProviderResponse
        do {
            response = try await provider.generate(request)
        } catch is CancellationError {
            return (.cancelled, .zero, nil)
        } catch let error as ProviderError {
            if case let .responseDidNotMatchSchema(usage) = error { return (.schemaMiss, usage, nil) }
            return (.providerFailed(error), .zero, nil)
        } catch {
            return (.providerFailed(.other(String(describing: type(of: error)))), .zero, nil)
        }
        let usage = response.usage
        switch response.stopReason {
        case .endTurn: break
        case .schemaEnforcementFailed: return (.schemaMiss, usage, nil)
        case .maxTokens: return (.truncated, usage, nil)
        case .refusal: return (.refused, usage, nil)
        case let .other(reason): return (.unexpectedStop(reason), usage, nil)
        }
        guard let (value, repairs) = Self.decode(Value.self, response.text, allowsRepair: policy.allowsRepair) else {
            return (.undecodable, usage, nil)
        }
        let violations = value.invariantViolations()
        guard violations.isEmpty else { return (.invariantViolated(violations), usage, nil) }
        return (.usable(repairs: repairs), usage, (value, repairs))
    }

    static func decode<Value: Decodable>(_ type: Value.Type, _ text: String, allowsRepair: Bool) -> (Value, [RepairKind])? {
        let decoder = JSONDecoder()
        if let value = try? decoder.decode(Value.self, from: Data(text.utf8)) { return (value, []) }
        guard allowsRepair, let (json, repairs) = JSONRepair.repair(text),
              let value = try? decoder.decode(Value.self, from: Data(json.utf8)) else { return nil }
        return (value, repairs)
    }

    private func outputCap(_ policy: FeaturePolicy, _ manifest: ProviderManifest) -> Int64 {
        min(policy.maxOutputTokens, manifest.maxOutputTokens)
    }

    private func elapsed(since start: Int64) -> Int64 {
        max(0, Saturating.subtract(clock.nowMilliseconds(), start))
    }
}
