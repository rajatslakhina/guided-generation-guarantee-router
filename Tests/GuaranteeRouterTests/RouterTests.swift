import XCTest
@testable import GuaranteeRouter

final class RouterOutcomeTests: XCTestCase {
    private func route(_ providers: [any GuidedProvider], _ policy: FeaturePolicy,
                       clock: ManualClock = ManualClock(), telemetry: GuidedTelemetry? = nil,
                       fallback: (@Sendable () -> Trip?)? = nil) async throws -> GuidedResult<Trip> {
        let router = try GuidedRouter(providers: providers, clock: clock, telemetry: telemetry)
        return try await router.route(Trip.self, prompt: "3 nights in Lisbon", schema: tripSchema,
                                      policy: policy, fallback: fallback)
    }

    func testValidFirstAttempt() async throws {
        let a = ScriptedProvider(manifest("a"), [ok()])
        let result = try await route([a], openPolicy(["a"]))
        guard case let .valid(trip, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(trip, Trip(title: "Lisbon", nights: 3, budgetUSD: 900))
        XCTAssertEqual(provider, "a")
        XCTAssertEqual(result.report.attempts.map(\.result), [.usable(repairs: [])])
        XCTAssertEqual(result.report.reportedTokens, 150)
        XCTAssertEqual(result.report.wastedTokens, 0)
        XCTAssertEqual(a.requests.first?.mode, .strict)
        XCTAssertEqual(a.requests.first?.jsonSchema, tripSchema.strict)
        XCTAssertEqual(a.requests.first?.schemaName, "Trip")
        XCTAssertEqual(a.requests.first?.prompt, "3 nights in Lisbon")
    }

    func testSchemaMissFallsThroughToTheNextProviderAndCountsWaste() async throws {
        let claude = ScriptedProvider(manifest("claude"), [miss(input: 100, output: 40)])
        let device = ScriptedProvider(manifest("device", .enforced), [ok(input: 120, output: 60)])
        let result = try await route([claude, device], openPolicy(["claude", "device"]))
        guard case let .valid(_, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "device")
        XCTAssertEqual(result.report.attempts.map(\.result), [.schemaMiss, .usable(repairs: [])])
        XCTAssertEqual(result.report.reportedTokens, 320)
        XCTAssertEqual(result.report.wastedTokens, 140)
    }

    func testBedrockStyle400IsTheSameSchemaMiss() async throws {
        let bedrock = ScriptedProvider(manifest("bedrock"),
                                       [.fail(ProviderError.responseDidNotMatchSchema(usage: TokenUsage(input: 90, output: 0)))])
        let device = ScriptedProvider(manifest("device"), [ok()])
        let result = try await route([bedrock, device], openPolicy(["bedrock", "device"]))
        XCTAssertEqual(result.report.attempts.first?.result, .schemaMiss)
        XCTAssertEqual(result.report.attempts.first?.usage, TokenUsage(input: 90, output: 0))
        XCTAssertEqual(result.report.wastedTokens, 90)
        XCTAssertNotNil(result.outcome.value)
    }

    func testRelaxedRetryAfterASchemaMissReturnsUnknownInsteadOfAnInventedValue() async throws {
        let claude = ScriptedProvider(manifest("claude"), [
            miss(),
            ok(#"{"title":"Lisbon","nights":3,"budgetUSD":null}"#),
        ])
        var policy = openPolicy(["claude"])
        policy.allowsRelaxedRetry = true
        let result = try await route([claude], policy)
        guard case let .repaired(trip, provider, repairs) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "claude")
        XCTAssertEqual(repairs, [.relaxedSchema])
        XCTAssertNil(trip.budgetUSD)
        XCTAssertEqual(claude.requests.count, 2)
        guard claude.requests.count == 2 else { return }
        XCTAssertEqual(claude.requests[1].mode, .relaxed)
        XCTAssertEqual(claude.requests[1].jsonSchema, tripSchema.relaxed)
        XCTAssertEqual(result.report.attempts.map(\.mode), [.strict, .relaxed])
    }

    func testRelaxedRetryAlsoRecordsTextRepairs() async throws {
        let claude = ScriptedProvider(manifest("claude"), [miss(), ok("```json\n\(validTripJSON)\n```")])
        var policy = openPolicy(["claude"])
        policy.allowsRelaxedRetry = true
        let result = try await route([claude], policy)
        guard case let .repaired(_, _, repairs) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(repairs, [.relaxedSchema, .strippedCodeFence])
    }

    func testNoRelaxedRetryWhenThePolicyOrTheSchemaDoesNotAllowIt() async throws {
        let off = ScriptedProvider(manifest("a"), [miss(), ok()])
        let r1 = try await route([off], openPolicy(["a"]))
        XCTAssertEqual(off.requests.count, 1)
        XCTAssertEqual(r1.outcome.value, nil)

        let noSchema = ScriptedProvider(manifest("a"), [miss(), ok()])
        var policy = openPolicy(["a"])
        policy.allowsRelaxedRetry = true
        let router = try GuidedRouter(providers: [noSchema], clock: ManualClock())
        _ = try await router.route(Trip.self, prompt: "p", schema: GuidedSchema(name: "Trip", strict: "{}"),
                                   policy: policy)
        XCTAssertEqual(noSchema.requests.count, 1)
    }

    func testNoRelaxedRetryAfterAFailureThatIsNotASchemaMiss() async throws {
        let a = ScriptedProvider(manifest("a"), [ok("not json"), ok()])
        var policy = openPolicy(["a"])
        policy.allowsRelaxedRetry = true
        let result = try await route([a], policy)
        XCTAssertEqual(a.requests.count, 1)
        XCTAssertEqual(result.report.attempts.map(\.result), [.undecodable])
        guard case .failed(.allProvidersFailed) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testRelaxedRetryHappensOnlyOncePerProvider() async throws {
        let a = ScriptedProvider(manifest("a"), [miss(), miss(), ok()])
        var policy = openPolicy(["a"])
        policy.allowsRelaxedRetry = true
        _ = try await route([a], policy)
        XCTAssertEqual(a.requests.map(\.mode), [.strict, .relaxed])
    }

    func testFencedJSONIsRepairedOrRefusedByPolicy() async throws {
        let fenced = "```json\n\(validTripJSON)\n```"
        let a = ScriptedProvider(manifest("a"), [ok(fenced)])
        let r1 = try await route([a], openPolicy(["a"]))
        guard case let .repaired(_, _, repairs) = r1.outcome else { return XCTFail("\(r1.outcome)") }
        XCTAssertEqual(repairs, [.strippedCodeFence])

        let b = ScriptedProvider(manifest("a"), [ok(fenced)])
        var strict = openPolicy(["a"])
        strict.allowsRepair = false
        let r2 = try await route([b], strict)
        XCTAssertEqual(r2.report.attempts.map(\.result), [.undecodable])
    }

    func testOnlyEndTurnIsDecodedEvenWhenTheTextLooksValid() async throws {
        // Claude's docs: parse JSON output only when stop_reason is end_turn.
        let cases: [(CompletionStopReason, AttemptResult)] = [
            (.maxTokens, .truncated), (.refusal, .refused), (.other("pause_turn"), .unexpectedStop("pause_turn")),
            (.schemaEnforcementFailed, .schemaMiss),
        ]
        for (stop, expected) in cases {
            let a = ScriptedProvider(manifest("a"), [.respond(validTripJSON, stop, TokenUsage(input: 1, output: 1))])
            let result = try await route([a], openPolicy(["a"]))
            XCTAssertEqual(result.report.attempts.map(\.result), [expected], "\(stop)")
            XCTAssertNil(result.outcome.value, "\(stop)")
        }
    }

    func testSchemaValidButWrongValueIsRejectedByInvariants() async throws {
        let claude = ScriptedProvider(manifest("claude"), [ok(#"{"title":"Lisbon","nights":0,"budgetUSD":-5}"#)])
        let device = ScriptedProvider(manifest("device"), [ok()])
        let result = try await route([claude, device], openPolicy(["claude", "device"]))
        XCTAssertEqual(result.report.attempts.first?.result, .invariantViolated(["nights < 1", "budget < 0"]))
        guard case let .valid(_, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "device")
    }

    func testAdapterErrorsAreRecordedAndTheRouteMovesOn() async throws {
        let a = ScriptedProvider(manifest("a"), [.fail(ProviderError.rateLimited)])
        let b = ScriptedProvider(manifest("b"), [.fail(UnrelatedError())])
        let c = ScriptedProvider(manifest("c"), [ok()])
        let result = try await route([a, b, c], openPolicy(["a", "b", "c"]))
        XCTAssertEqual(result.report.attempts.map(\.result), [
            .providerFailed(.rateLimited), .providerFailed(.other("UnrelatedError")), .usable(repairs: []),
        ])
    }

    func testFallbackRunsOnlyWhenNoModelSucceeded() async throws {
        let a = ScriptedProvider(manifest("a"), [miss()])
        let result = try await route([a], openPolicy(["a"]), fallback: { Trip(title: "Manual", nights: 1, budgetUSD: nil) })
        guard case let .fallback(trip, reason) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(trip.title, "Manual")
        XCTAssertEqual(reason, .allProvidersFailed)

        let b = ScriptedProvider(manifest("a"), [ok()])
        let counter = CallCounter()
        let used = try await route([b], openPolicy(["a"]), fallback: { counter.tick(); return Trip(title: "Manual", nights: 1, budgetUSD: nil) })
        guard case .valid = used.outcome else { return XCTFail("\(used.outcome)") }
        XCTAssertEqual(counter.count, 0, "the fallback does not run when a model succeeded")

        let c = ScriptedProvider(manifest("a"), [miss()])
        let none = try await route([c], openPolicy(["a"]), fallback: { nil })
        guard case .failed(.allProvidersFailed) = none.outcome else { return XCTFail("\(none.outcome)") }
    }
}

final class RouterEligibilityTests: XCTestCase {
    func testDefaultPolicyKeepsPromptsOnDevice() async throws {
        let cloud = ScriptedProvider(manifest("claude", .bestEffort, .thirdPartyCloud), [ok()])
        let pcc = ScriptedProvider(manifest("pcc", .enforced, .privateCloud), [ok()])
        let device = ScriptedProvider(manifest("device", .enforced, .onDevice), [ok()])
        let router = try GuidedRouter(providers: [cloud, pcc, device], clock: ManualClock())
        let policy = FeaturePolicy(name: "notes", providerOrder: ["claude", "pcc", "device"])
        let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: policy)
        XCTAssertEqual(cloud.requests.count, 0)
        XCTAssertEqual(pcc.requests.count, 0)
        XCTAssertEqual(result.report.skipped, [
            SkippedProvider(provider: "claude", reason: .privacyNotAllowed(.thirdPartyCloud)),
            SkippedProvider(provider: "pcc", reason: .privacyNotAllowed(.privateCloud)),
        ])
        guard case let .valid(_, provider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "device")
    }

    func testEnforcementRequirementSkipsBestEffortProviders() throws {
        let router = try GuidedRouter(providers: [
            ScriptedProvider(manifest("claude", .bestEffort), []), ScriptedProvider(manifest("device", .enforced), []),
        ], clock: ManualClock())
        var policy = openPolicy(["claude", "device"])
        policy.requiresEnforcedSchema = true
        let plan = router.plan(for: policy)
        XCTAssertEqual(plan.eligible, ["device"])
        XCTAssertEqual(plan.skipped, [SkippedProvider(provider: "claude", reason: .schemaNotEnforced)])
        policy.requiresEnforcedSchema = false
        XCTAssertEqual(router.plan(for: policy).eligible, ["claude", "device"])
    }

    func testUnknownAndRepeatedProvidersAreSkipped() throws {
        let router = try GuidedRouter(providers: [ScriptedProvider(manifest("a"), [])], clock: ManualClock())
        let plan = router.plan(for: openPolicy(["a", "ghost", "a"]))
        XCTAssertEqual(plan.eligible, ["a"])
        XCTAssertEqual(plan.skipped, [
            SkippedProvider(provider: "ghost", reason: .unknownProvider),
            SkippedProvider(provider: "a", reason: .listedTwice),
        ])
    }

    func testContextBoundary() throws {
        // openPolicy reserves 500 input + min(1_024, maxOutput) output tokens.
        let fits = manifest("fits", context: 1_524, maxOutput: 1_024)
        let short = manifest("short", context: 1_523, maxOutput: 1_024)
        let router = try GuidedRouter(providers: [ScriptedProvider(fits, []), ScriptedProvider(short, [])],
                                      clock: ManualClock())
        let plan = router.plan(for: openPolicy(["fits", "short"]))
        XCTAssertEqual(plan.eligible, ["fits"])
        XCTAssertEqual(plan.skipped, [SkippedProvider(provider: "short", reason: .contextTooSmall(needed: 1_524, available: 1_523))])
    }

    func testOutputCapIsTheSmallerOfPolicyAndProvider() async throws {
        let small = ScriptedProvider(manifest("small", maxOutput: 256), [ok()])
        let router = try GuidedRouter(providers: [small], clock: ManualClock())
        _ = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["small"]))
        XCTAssertEqual(small.requests.first?.maxOutputTokens, 256)
        let big = ScriptedProvider(manifest("big", maxOutput: 4_096), [ok()])
        let router2 = try GuidedRouter(providers: [big], clock: ManualClock())
        _ = try await router2.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy(["big"]))
        XCTAssertEqual(big.requests.first?.maxOutputTokens, 1_024)
    }

    func testAnEmptyProviderOrderFailsClosed() async throws {
        let a = ScriptedProvider(manifest("a"), [ok()])
        let router = try GuidedRouter(providers: [a], clock: ManualClock())
        let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: openPolicy([]))
        XCTAssertEqual(a.requests.count, 0)
        guard case .failed(.noEligibleProvider) = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testNothingEligibleIsItsOwnFailure() async throws {
        let cloud = ScriptedProvider(manifest("claude", .bestEffort, .thirdPartyCloud), [ok()])
        let router = try GuidedRouter(providers: [cloud], clock: ManualClock())
        let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema,
                                            policy: FeaturePolicy(name: "n", providerOrder: ["claude"]))
        guard case .failed(.noEligibleProvider) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertTrue(result.report.attempts.isEmpty)
    }
}
