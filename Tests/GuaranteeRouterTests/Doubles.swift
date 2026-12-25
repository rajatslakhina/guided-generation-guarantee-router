import Foundation
@testable import GuaranteeRouter

/// The value the tests route: a trip summary with one field a model may not know.
struct Trip: GuidedValue, Equatable {
    var title: String
    var nights: Int
    var budgetUSD: Int?

    func invariantViolations() -> [String] {
        var out: [String] = []
        if title.isEmpty { out.append("title is empty") }
        if nights < 1 { out.append("nights < 1") }
        if let budgetUSD, budgetUSD < 0 { out.append("budget < 0") }
        return out
    }
}

let tripSchema = GuidedSchema(
    name: "Trip",
    strict: #"{"required":["title","nights","budgetUSD"]}"#,
    relaxed: #"{"required":["title","nights","budgetUSD"],"properties":{"budgetUSD":{"type":["integer","null"]}}}"#)

let validTripJSON = #"{"title":"Lisbon","nights":3,"budgetUSD":900}"#

/// A clock the tests move by hand.
final class ManualClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64

    init(_ start: Int64 = 1_000) { now = start }

    func nowMilliseconds() -> Int64 { lock.withLock { now } }
    func advance(_ milliseconds: Int64) { lock.withLock { now += milliseconds } }
}

enum Step {
    case respond(String, CompletionStopReason, TokenUsage)
    case fail(any Error)
    /// Moves the clock while the call is "in flight", then performs the next step.
    indirect case after(milliseconds: Int64, Step)
}

struct UnrelatedError: Error {}

/// A provider that plays back a script, one step per call, and records every request.
/// Running out of script is a test bug, so it answers `.unavailable`.
final class ScriptedProvider: GuidedProvider, @unchecked Sendable {
    let manifest: ProviderManifest
    private let clock: ManualClock?
    private let lock = NSLock()
    private var script: [Step]
    private var recorded: [GuidedRequest] = []

    init(_ manifest: ProviderManifest, clock: ManualClock? = nil, _ script: [Step]) {
        self.manifest = manifest
        self.clock = clock
        self.script = script
    }

    var requests: [GuidedRequest] { lock.withLock { recorded } }

    func generate(_ request: GuidedRequest) async throws -> ProviderResponse {
        let step: Step? = lock.withLock {
            recorded.append(request)
            return script.isEmpty ? nil : script.removeFirst()
        }
        guard let step else { throw ProviderError.unavailable }
        return try perform(step)
    }

    private func perform(_ step: Step) throws -> ProviderResponse {
        switch step {
        case let .respond(text, stop, usage): return ProviderResponse(text: text, stopReason: stop, usage: usage)
        case let .fail(error): throw error
        case let .after(milliseconds, next):
            clock?.advance(milliseconds)
            return try perform(next)
        }
    }
}

/// Blocks until its task is cancelled, for at most about five seconds, then answers normally, so
/// a broken cancellation path fails the test instead of hanging it.
final class BlockingProvider: GuidedProvider, @unchecked Sendable {
    let manifest: ProviderManifest
    private let lock = NSLock()
    private var entered = false

    init(_ manifest: ProviderManifest) { self.manifest = manifest }

    var hasEntered: Bool { lock.withLock { entered } }

    func generate(_ request: GuidedRequest) async throws -> ProviderResponse {
        lock.withLock { entered = true }
        for _ in 0..<5_000 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        return ProviderResponse(text: validTripJSON, stopReason: .endTurn, usage: TokenUsage(input: 1, output: 1))
    }
}

/// Cancels the task that called it, then answers a schema miss without throwing, like an
/// adapter that does not check cancellation.
struct SelfCancellingProvider: GuidedProvider {
    let manifest: ProviderManifest
    let answer: String
    let stop: CompletionStopReason

    init(_ manifest: ProviderManifest, answer: String = "", stop: CompletionStopReason = .schemaEnforcementFailed) {
        self.manifest = manifest
        self.answer = answer
        self.stop = stop
    }

    func generate(_ request: GuidedRequest) async throws -> ProviderResponse {
        withUnsafeCurrentTask { $0?.cancel() }
        return ProviderResponse(text: answer, stopReason: stop, usage: TokenUsage(input: 1, output: 1))
    }
}

/// Counts how often a fallback closure runs.
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func tick() { lock.withLock { calls += 1 } }
}

func manifest(
    _ id: ProviderID,
    _ guarantee: SchemaGuarantee = .bestEffort,
    _ privacy: PrivacyClass = .onDevice,
    context: Int64 = 100_000,
    maxOutput: Int64 = 1_024,
    inputPrice: Int64 = 0,
    outputPrice: Int64 = 0
) -> ProviderManifest {
    ProviderManifest(id: id, schemaGuarantee: guarantee, privacy: privacy, contextTokens: context,
                     maxOutputTokens: maxOutput, inputMicroUSDPerMillionTokens: inputPrice,
                     outputMicroUSDPerMillionTokens: outputPrice)
}

func ok(_ text: String = validTripJSON, input: Int64 = 100, output: Int64 = 50) -> Step {
    .respond(text, .endTurn, TokenUsage(input: input, output: output))
}

func miss(input: Int64 = 100, output: Int64 = 40) -> Step {
    .respond(#"{"title":"Lis"#, .schemaEnforcementFailed, TokenUsage(input: input, output: output))
}

/// A policy that allows every privacy class, so tests opt into restrictions explicitly.
func openPolicy(_ order: [ProviderID], attempts: Int = 5, budget: Int64 = 1_000_000,
                latency: Int64 = 1_000_000) -> FeaturePolicy {
    FeaturePolicy(name: "trip", providerOrder: order, allowedPrivacy: Set(PrivacyClass.allCases),
                  maxAttempts: attempts, tokenBudget: budget, latencyBudgetMilliseconds: latency,
                  maxOutputTokens: 1_024, estimatedInputTokens: 500)
}

/// Polls `condition` for up to about five seconds. Returns whether it became true.
func waitUntil(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<5_000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return condition()
}
