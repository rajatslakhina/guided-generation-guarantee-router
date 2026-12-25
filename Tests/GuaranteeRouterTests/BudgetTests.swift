import XCTest
@testable import GuaranteeRouter

/// openPolicy reserves 500 input + 1_024 output = 1_524 tokens per attempt.
final class BudgetTests: XCTestCase {
    private func run(_ providers: [any GuidedProvider], _ policy: FeaturePolicy, clock: ManualClock = ManualClock(),
                     fallback: (@Sendable () -> Trip?)? = nil) async throws -> GuidedResult<Trip> {
        let router = try GuidedRouter(providers: providers, clock: clock)
        return try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: policy, fallback: fallback)
    }

    func testAttemptCapStopsTheRouteAtExactlyTheCap() async throws {
        let a = ScriptedProvider(manifest("a"), [miss()])
        let b = ScriptedProvider(manifest("b"), [miss()])
        let c = ScriptedProvider(manifest("c"), [ok()])
        let result = try await run([a, b, c], openPolicy(["a", "b", "c"], attempts: 2))
        XCTAssertEqual(result.report.attempts.count, 2)
        XCTAssertEqual(c.requests.count, 0)
        guard case .failed(.attemptsExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testAttemptCapCountsTheRelaxedRetry() async throws {
        let a = ScriptedProvider(manifest("a"), [miss(), ok()])
        var policy = openPolicy(["a"], attempts: 1)
        policy.allowsRelaxedRetry = true
        let result = try await run([a], policy)
        XCTAssertEqual(a.requests.count, 1)
        guard case .failed(.attemptsExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testReservationExactlyEqualToTheBudgetIsAllowed() async throws {
        let a = ScriptedProvider(manifest("a"), [ok(input: 10, output: 10)])
        let result = try await run([a], openPolicy(["a"], budget: 1_524))
        XCTAssertNotNil(result.outcome.value)
        XCTAssertEqual(result.report.chargedTokens, 1_524)
    }

    func testReservationOneOverTheBudgetSkipsTheProvider() async throws {
        let a = ScriptedProvider(manifest("a"), [ok()])
        let result = try await run([a], openPolicy(["a"], budget: 1_523))
        XCTAssertEqual(a.requests.count, 0)
        XCTAssertEqual(result.report.skipped, [SkippedProvider(provider: "a", reason: .overTokenBudget(reserved: 1_524, remaining: 1_523))])
        guard case .failed(.tokenBudgetExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testAnAdapterThatUnderReportsCannotStretchTheBudget() async throws {
        // Reports 0 tokens: still charged its 1_524 reservation, so a second attempt does not fit.
        let liar = ScriptedProvider(manifest("liar"), [miss(input: 0, output: 0)])
        let next = ScriptedProvider(manifest("next"), [ok()])
        let result = try await run([liar, next], openPolicy(["liar", "next"], budget: 3_047))
        XCTAssertEqual(next.requests.count, 0)
        XCTAssertEqual(result.report.attempts.first?.charged, 1_524)
        guard case .failed(.tokenBudgetExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testReportedUsageAboveTheReservationIsWhatGetsCharged() async throws {
        let big = ScriptedProvider(manifest("big"), [miss(input: 2_000, output: 1_000)])
        let next = ScriptedProvider(manifest("next"), [ok()])
        let result = try await run([big, next], openPolicy(["big", "next"], budget: 4_524))
        XCTAssertEqual(result.report.attempts.first?.charged, 3_000)
        XCTAssertEqual(next.requests.count, 1)
        XCTAssertEqual(result.report.chargedTokens, 4_524)
    }

    func testChargesAccumulateAcrossAttempts() async throws {
        // Room for exactly two 1_524-token reservations, not three.
        let a = ScriptedProvider(manifest("a"), [miss(input: 0, output: 0)])
        let b = ScriptedProvider(manifest("b"), [miss(input: 0, output: 0)])
        let c = ScriptedProvider(manifest("c"), [ok()])
        let result = try await run([a, b, c], openPolicy(["a", "b", "c"], budget: 3 * 1_524 - 1))
        XCTAssertEqual(b.requests.count, 1)
        XCTAssertEqual(c.requests.count, 0)
        XCTAssertEqual(result.report.chargedTokens, 3_048)
        guard case .failed(.tokenBudgetExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testEachAttemptRecordsItsOwnElapsedTime() async throws {
        let clock = ManualClock()
        let a = ScriptedProvider(manifest("a"), clock: clock, [.after(milliseconds: 100, miss())])
        let b = ScriptedProvider(manifest("b"), clock: clock, [.after(milliseconds: 30, ok())])
        let result = try await run([a, b], openPolicy(["a", "b"]), clock: clock)
        XCTAssertEqual(result.report.attempts.map(\.elapsedMilliseconds), [100, 30])
        XCTAssertEqual(result.report.elapsedMilliseconds, 130)
    }

    func testARelaxedRetryThatDoesNotFitIsReportedAsARetryNotMade() async throws {
        let a = ScriptedProvider(manifest("a"), [miss(input: 0, output: 0), ok()])
        var policy = openPolicy(["a"], budget: 2 * 1_524 - 1)
        policy.allowsRelaxedRetry = true
        let result = try await run([a], policy)
        XCTAssertEqual(a.requests.count, 1)
        XCTAssertEqual(result.report.skipped, [
            SkippedProvider(provider: "a", reason: .relaxedRetryOverTokenBudget(reserved: 1_524, remaining: 1_523)),
        ])
    }

    func testTheBudgetGatesAttemptsButDoesNotCapTheBill() async throws {
        // Reservation 1_524 fits a 2_000 budget; the adapter then reports 50_100 tokens.
        let a = ScriptedProvider(manifest("a"), [ok(input: 50_000, output: 100)])
        let result = try await run([a], openPolicy(["a"], budget: 2_000))
        XCTAssertNotNil(result.outcome.value)
        XCTAssertEqual(result.report.reportedTokens, 50_100)
        XCTAssertEqual(result.report.chargedTokens, 50_100)
    }

    func testABudgetSkipThenACheaperProviderStillRuns() async throws {
        let expensive = ScriptedProvider(manifest("expensive", maxOutput: 4_096), [ok()])
        let cheap = ScriptedProvider(manifest("cheap", maxOutput: 100), [ok()])
        var policy = openPolicy(["expensive", "cheap"], budget: 1_000)
        policy.maxOutputTokens = 4_096
        let result = try await run([expensive, cheap], policy)
        XCTAssertEqual(expensive.requests.count, 0)
        guard case let .valid(_, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "cheap")
    }

    func testLatencyBudgetStopsNewAttemptsButKeepsAFinishedOne() async throws {
        let clock = ManualClock()
        let slowMiss = ScriptedProvider(manifest("slow"), clock: clock, [.after(milliseconds: 600, miss())])
        let next = ScriptedProvider(manifest("next"), [ok()])
        let result = try await run([slowMiss, next], openPolicy(["slow", "next"], latency: 600), clock: clock)
        // 600 ms elapsed == the 600 ms budget: no new attempt starts.
        XCTAssertEqual(next.requests.count, 0)
        XCTAssertEqual(result.report.attempts.first?.elapsedMilliseconds, 600)
        guard case .failed(.latencyBudgetExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }

        let clock2 = ManualClock()
        let slowOK = ScriptedProvider(manifest("slow"), clock: clock2, [.after(milliseconds: 5_000, ok())])
        let late = try await run([slowOK], openPolicy(["slow"], latency: 600), clock: clock2)
        XCTAssertNotNil(late.outcome.value, "an attempt that started in time and succeeded is used")
        XCTAssertEqual(late.report.elapsedMilliseconds, 5_000)
    }

    func testOneMillisecondUnderTheLatencyBudgetStillStartsAnAttempt() async throws {
        let clock = ManualClock()
        let slow = ScriptedProvider(manifest("slow"), clock: clock, [.after(milliseconds: 599, miss())])
        let next = ScriptedProvider(manifest("next"), [ok()])
        let result = try await run([slow, next], openPolicy(["slow", "next"], latency: 600), clock: clock)
        XCTAssertEqual(next.requests.count, 1)
        XCTAssertNotNil(result.outcome.value)
    }

    func testZeroLatencyBudgetStartsNothing() async throws {
        let a = ScriptedProvider(manifest("a"), [ok()])
        let result = try await run([a], openPolicy(["a"], latency: 0), fallback: { Trip(title: "Manual", nights: 1) })
        XCTAssertEqual(a.requests.count, 0)
        guard case .fallback(_, .latencyBudgetExhausted) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testAClockThatGoesBackwardsCountsAsNoTimePassed() async throws {
        let clock = ManualClock()
        let a = ScriptedProvider(manifest("a"), clock: clock, [.after(milliseconds: -10_000, miss())])
        let b = ScriptedProvider(manifest("b"), [ok()])
        let result = try await run([a, b], openPolicy(["a", "b"], latency: 1), clock: clock)
        XCTAssertEqual(result.report.attempts.first?.elapsedMilliseconds, 0)
        XCTAssertEqual(b.requests.count, 1)
    }
}

final class CancellationTests: XCTestCase {
    func testCancellingTheCallerStopsAnInFlightAttemptAndRecordsIt() async throws {
        let blocking = BlockingProvider(manifest("slow"))
        let next = ScriptedProvider(manifest("next"), [ok()])
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [blocking, next], clock: ManualClock(), telemetry: telemetry)
        let task = Task {
            try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["slow", "next"]))
        }
        let entered = await waitUntil { blocking.hasEntered }
        XCTAssertTrue(entered, "the attempt never started")
        guard entered else { return task.cancel() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(next.requests.count, 0, "no attempt starts after cancellation")
        let stats = await telemetry.snapshot()
        XCTAssertEqual(stats.map(\.provider), ["slow"])
        XCTAssertEqual(stats.first?.attempts, 1)
        XCTAssertEqual(stats.first?.otherFailures, 1)
    }

    func testCancellingTheLastAttemptThrowsInsteadOfFallingBack() async throws {
        // With no provider left to try, a cancelled attempt must still end the route with
        // CancellationError, not with the fallback value.
        let blocking = BlockingProvider(manifest("only"))
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [blocking], clock: ManualClock(), telemetry: telemetry)
        let task = Task {
            try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["only"]),
                                   fallback: { Trip(title: "Manual", nights: 1) })
        }
        let entered = await waitUntil { blocking.hasEntered }
        XCTAssertTrue(entered, "the attempt never started")
        guard entered else { return task.cancel() }
        task.cancel()
        do {
            let result = try await task.value
            XCTFail("expected CancellationError, got \(result.outcome)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let routes = await telemetry.routeCount()
        let stats = await telemetry.snapshot()
        XCTAssertEqual(routes, 1, "the cancelled route is recorded before it throws")
        XCTAssertEqual(stats.first?.attempts, 1)
    }

    func testAnAdapterThatIgnoresCancellationStillEndsTheRouteWithCancellation() async throws {
        // The adapter cancels its caller mid-call and then returns a schema miss normally.
        let a = SelfCancellingProvider(manifest("a"))
        let router = try GuidedRouter(providers: [a], clock: ManualClock())
        let task = Task {
            try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["a"]),
                                   fallback: { Trip(title: "Manual", nights: 1) })
        }
        do {
            let result = try await task.value
            XCTFail("expected CancellationError, got \(result.outcome)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAnAdapterCancellationWhileTheCallerIsNotCancelledIsAFailedAttempt() async throws {
        let a = ScriptedProvider(manifest("a"), [.fail(CancellationError())])
        let b = ScriptedProvider(manifest("b"), [ok()])
        let router = try GuidedRouter(providers: [a, b], clock: ManualClock())
        let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["a", "b"]))
        XCTAssertEqual(result.report.attempts.map(\.result), [.cancelled, .usable(repairs: [])])
        guard case let .valid(_, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "b")
    }

    func testAUsableValueThatArrivesAfterCancellationIsStillReturned() async throws {
        let a = SelfCancellingProvider(manifest("a"), answer: validTripJSON, stop: .endTurn)
        let router = try GuidedRouter(providers: [a], clock: ManualClock())
        let task = Task {
            try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["a"]))
        }
        let result = try await task.value
        guard case .valid = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testAlreadyCancelledCallerMakesNoCall() async throws {
        let a = ScriptedProvider(manifest("a"), [ok()])
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [a], clock: ManualClock(), telemetry: telemetry)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["a"]))
        }
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(a.requests.count, 0)
        let routes = await telemetry.routeCount()
        XCTAssertEqual(routes, 1, "the cancelled route is still recorded")
    }
}

final class TelemetryTests: XCTestCase {
    func testWasteIsCountedPerProviderAndPriced() async throws {
        // $15 per million output tokens, $3 per million input tokens.
        let claude = ScriptedProvider(manifest("claude", inputPrice: 3_000_000, outputPrice: 15_000_000),
                                      [miss(input: 1_000, output: 2_000), ok(input: 1_000, output: 500)])
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [claude], clock: ManualClock(), telemetry: telemetry)
        var policy = openPolicy(["claude"])
        policy.allowsRelaxedRetry = true
        _ = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: policy)
        let stats = await telemetry.snapshot()
        XCTAssertEqual(stats.count, 1)
        guard let entry = stats.first else { return }
        XCTAssertEqual(entry.attempts, 2)
        XCTAssertEqual(entry.usable, 1)
        XCTAssertEqual(entry.schemaMisses, 1)
        XCTAssertEqual(entry.otherFailures, 0)
        XCTAssertEqual(entry.reportedTokens, 4_500)
        XCTAssertEqual(entry.wastedTokens, 3_000)
        // 1_000 * 3 + 2_000 * 15 = 33_000 micro-dollars ($0.033); the usable attempt is not waste.
        XCTAssertEqual(entry.wastedMicroUSD, 33_000)
        XCTAssertEqual(entry.schemaMissPercent, 50)
    }

    func testPriceRoundsDownAndSaturates() {
        let m = manifest("m", inputPrice: 1, outputPrice: .max)
        XCTAssertEqual(GuidedTelemetry.price(TokenUsage(input: 999_999, output: 0), m), 0)
        XCTAssertEqual(GuidedTelemetry.price(TokenUsage(input: 1_000_000, output: 0), m), 1)
        XCTAssertEqual(GuidedTelemetry.price(TokenUsage(input: 0, output: .max), m), Int64.max / 1_000_000)
    }

    func testMissPercentWithNoAttemptsIsZeroAndRoundsDown() {
        var entry = ProviderStats(provider: "x")
        XCTAssertEqual(entry.schemaMissPercent, 0)
        entry.attempts = 3
        entry.schemaMisses = 1
        XCTAssertEqual(entry.schemaMissPercent, 33)
    }

    func testWasteIsPricedOnlyWithTheAttemptsOwnManifest() async {
        let telemetry = GuidedTelemetry()
        let attempt = AttemptRecord(provider: "x", mode: .strict, result: .schemaMiss,
                                    usage: TokenUsage(input: 1_000_000, output: 0), charged: 0, elapsedMilliseconds: 0)
        let report = GuidedReport(feature: "f", attempts: [attempt], skipped: [], elapsedMilliseconds: 0)
        await telemetry.record(report, manifests: ["y": manifest("y", inputPrice: 5_000_000)])
        let stats = await telemetry.snapshot()
        XCTAssertEqual(stats.first?.wastedTokens, 1_000_000)
        XCTAssertEqual(stats.first?.wastedMicroUSD, 0, "no manifest for x, so no price")
    }

    func testSnapshotIsSortedAndCountsOtherFailures() async throws {
        let b = ScriptedProvider(manifest("b"), [ok("nope")])
        let a = ScriptedProvider(manifest("a"), [ok()])
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [b, a], clock: ManualClock(), telemetry: telemetry)
        _ = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["b", "a"]))
        let stats = await telemetry.snapshot()
        XCTAssertEqual(stats.map(\.provider), ["a", "b"])
        XCTAssertEqual(stats.last?.otherFailures, 1)
        XCTAssertEqual(stats.last?.wastedTokens, 150)
    }

    func testConcurrentRoutesAreEachCountedOnce() async throws {
        let telemetry = GuidedTelemetry()
        let a = ScriptedProvider(manifest("a", inputPrice: 1_000_000, outputPrice: 2_000_000),
                                 Array(repeating: miss(input: 1, output: 1), count: 50))
        let b = ScriptedProvider(manifest("b"), Array(repeating: ok(input: 1, output: 1), count: 50))
        let router = try GuidedRouter(providers: [a, b], clock: ManualClock(), telemetry: telemetry)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["a", "b"]))
                    XCTAssertNotNil(result.outcome.value)
                }
            }
            try await group.waitForAll()
        }
        let routes = await telemetry.routeCount()
        let stats = await telemetry.snapshot()
        XCTAssertEqual(routes, 50)
        XCTAssertEqual(stats.map(\.attempts), [50, 50])
        XCTAssertEqual(stats.first?.schemaMisses, 50)
        XCTAssertEqual(stats.first?.wastedTokens, 100, "waste accumulates across routes")
        // Each miss: 1 input token at $1/M (1 micro-dollar) + 1 output token at $2/M (2 micro-dollars).
        XCTAssertEqual(stats.first?.wastedMicroUSD, 150)
        XCTAssertEqual(stats.last?.usable, 50)
    }
}
