import XCTest
@testable import GuaranteeRouter

final class ManifestTests: XCTestCase {
    func testNoManifestsIsAProblem() {
        XCTAssertEqual(ManifestCheck.problems(in: []), [.noProviders])
    }

    func testValidManifestAtEveryBoundaryHasNoProblems() {
        // maxOutput == context and prices of 0 are allowed.
        let edge = manifest("a", context: 1, maxOutput: 1, inputPrice: 0, outputPrice: 0)
        XCTAssertEqual(ManifestCheck.problems(in: [edge]), [])
    }

    func testEachProblemIsReported() {
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("")]), [.emptyID])
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("a"), manifest("a")]), [.duplicateID("a")])
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("a", context: 0, maxOutput: 0)]),
                       [.nonPositiveContext("a"), .nonPositiveMaxOutput("a")])
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("a", context: 10, maxOutput: 11)]),
                       [.maxOutputExceedsContext("a")])
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("a", inputPrice: -1)]), [.negativePrice("a")])
        XCTAssertEqual(ManifestCheck.problems(in: [manifest("a", outputPrice: -1)]), [.negativePrice("a")])
    }

    func testRouterInitFailsClosedOnABadManifest() {
        let a = ScriptedProvider(manifest("a"), [])
        let b = ScriptedProvider(manifest("a"), [])
        XCTAssertThrowsError(try GuidedRouter(providers: [a, b])) { error in
            XCTAssertEqual(error as? ManifestError, ManifestError(problems: [.duplicateID("a")]))
        }
        XCTAssertThrowsError(try GuidedRouter(providers: [])) { error in
            XCTAssertEqual(error as? ManifestError, ManifestError(problems: [.noProviders]))
        }
    }
}

final class RepairTests: XCTestCase {
    func testCleanJSONNeedsNoRepair() {
        XCTAssertNil(JSONRepair.repair(validTripJSON))
        XCTAssertNil(JSONRepair.repair("  \n" + validTripJSON + "\t\r\n"))
    }

    func testFenceIsStripped() {
        for fence in ["```json\n\(validTripJSON)\n```", "```\n\(validTripJSON)\n```", "```JSON\n\(validTripJSON)```"] {
            let result = JSONRepair.repair(fence)
            XCTAssertEqual(result?.json, validTripJSON, fence)
            XCTAssertEqual(result?.repairs, [.strippedCodeFence], fence)
        }
    }

    func testFenceWithAnotherLanguageOrNoNewlineIsRefused() {
        XCTAssertNil(JSONRepair.repair("```swift\nlet x = 1\n```"))
        XCTAssertNil(JSONRepair.repair("```swift\n\(validTripJSON)\n```"))
        XCTAssertNil(JSONRepair.repair("```\(validTripJSON)```"), "no newline after the opening fence")
        XCTAssertNil(JSONRepair.repair("```"))
        XCTAssertNil(JSONRepair.repair("``````"))
    }

    func testUnclosedFenceIsRefused() {
        XCTAssertNil(JSONRepair.repair("```json\n" + validTripJSON))
        XCTAssertNil(JSONRepair.repair("```json\n" + validTripJSON + "\n``"))
    }

    func testAFenceAfterLeadingProseIsRefused() {
        XCTAssertNil(JSONRepair.repair("Sure:\n```json\n" + validTripJSON), "unclosed fence after prose")
        XCTAssertNil(JSONRepair.repair("Sure:\n```swift\n\(validTripJSON)\n```"), "another language after prose")
        XCTAssertNil(JSONRepair.repair("Sure:\n```json\n\(validTripJSON)\n```"), "a whole fenced block after prose")
        XCTAssertNil(JSONRepair.repair("Sure:\n```json\n\(validTripJSON)\n```\nand\n```\nnote\n```"), "two blocks after prose")
    }

    func testFenceHelpersAtExactlyThreeBackticks() {
        XCTAssertTrue(JSONRepair.containsFence(Array("```".unicodeScalars)))
        XCTAssertTrue(JSONRepair.startsWithFence(Array("```".unicodeScalars)))
        XCTAssertFalse(JSONRepair.startsWithFence(Array("``".unicodeScalars)))
    }

    func testTwoFencedBlocksAreRefused() {
        XCTAssertNil(JSONRepair.repair("```json\n\(validTripJSON)\n```\nNote\n```"))
        XCTAssertNil(JSONRepair.repair("```json\n\(validTripJSON)\n```\n```json\n\(validTripJSON)\n```"))
        XCTAssertTrue(JSONRepair.containsFence(Array("a```".unicodeScalars)))
        XCTAssertFalse(JSONRepair.containsFence(Array("``".unicodeScalars)))
        XCTAssertFalse(JSONRepair.containsFence(Array("`a``b`".unicodeScalars)))
        XCTAssertNil(JSONRepair.repair("```json\n```"), "an empty fenced block")
        XCTAssertNil(JSONRepair.repair("```json\n{}\n```x"), "text after the closing fence")
    }

    func testEveryKindOfSurroundingWhitespaceIsTrimmed() {
        for space in [" ", "\n", "\r", "\t"] {
            XCTAssertNil(JSONRepair.repair(space + validTripJSON + space), "clean JSON with \(space.debugDescription) around it")
        }
    }

    func testCRLFFenceIsStripped() {
        let result = JSONRepair.repair("```json\r\n\(validTripJSON)\r\n```")
        XCTAssertEqual(result?.json, validTripJSON)
        XCTAssertEqual(result?.repairs, [.strippedCodeFence])
    }

    func testTopLevelArrayIsNotUnwrapped() {
        XCTAssertNil(JSONRepair.repair("[" + validTripJSON + "]"))
        XCTAssertNil(JSONRepair.repair("Here: [" + validTripJSON))
        XCTAssertNil(JSONRepair.repair(validTripJSON + "]"))
    }

    func testAnObjectFollowedByAnUnclosedOneIsRefused() {
        XCTAssertNil(JSONRepair.repair(validTripJSON + #" and {"title":"B""#))
    }

    func testBracketsInsideTheObjectAreFine() {
        let withArray = #"{"title":"x","nights":1,"budgetUSD":1,"tags":["a","b"]}"#
        XCTAssertEqual(JSONRepair.repair("ok: " + withArray)?.json, withArray)
    }

    func testSingleObjectIsExtractedFromProse() {
        let result = JSONRepair.repair("Here is your trip: \(validTripJSON) Enjoy!")
        XCTAssertEqual(result?.json, validTripJSON)
        XCTAssertEqual(result?.repairs, [.extractedFromProse])
    }

    func testFenceAndProseBothRecorded() {
        let result = JSONRepair.repair("```json\nSure: \(validTripJSON)\n```")
        XCTAssertEqual(result?.json, validTripJSON)
        XCTAssertEqual(result?.repairs, [.strippedCodeFence, .extractedFromProse])
    }

    func testTwoObjectsAreRefused() {
        XCTAssertNil(JSONRepair.repair("\(validTripJSON) or \(validTripJSON)"))
    }

    func testTruncatedObjectIsRefusedNotCompleted() {
        XCTAssertNil(JSONRepair.repair(#"Sure: {"title":"Lisbon","nights":3"#))
        XCTAssertNil(JSONRepair.repair(#"{"title":"Lis"#))
        XCTAssertNil(JSONRepair.repair(""))
        XCTAssertNil(JSONRepair.repair("no json here"))
    }

    func testBracesAndEscapedQuotesInsideStringsDoNotCount() {
        let tricky = #"{"title":"a } \" { b","nights":1,"budgetUSD":null}"#
        let result = JSONRepair.repair("note: " + tricky)
        XCTAssertEqual(result?.json, tricky)
        // An escaped backslash ends the escape, so the quote after it closes the string.
        let backslash = #"{"title":"c:\\","nights":2,"budgetUSD":1}"#
        XCTAssertEqual(JSONRepair.repair("x " + backslash)?.json, backslash)
    }

    func testNestedObjectsCountOnceAtTopLevel() {
        let nested = #"{"title":"x","nights":1,"budgetUSD":1,"meta":{"a":{"b":1}}}"#
        XCTAssertEqual(JSONRepair.repair("prefix " + nested + " suffix")?.json, nested)
    }

    func testDecodeUsesRepairOnlyWhenAllowed() {
        let fenced = "```json\n\(validTripJSON)\n```"
        XCTAssertNil(GuidedRouter.decode(Trip.self, fenced, allowsRepair: false))
        XCTAssertEqual(GuidedRouter.decode(Trip.self, fenced, allowsRepair: true)?.1, [.strippedCodeFence])
        XCTAssertEqual(GuidedRouter.decode(Trip.self, validTripJSON, allowsRepair: true)?.1, [])
    }
}

final class ArithmeticTests: XCTestCase {
    func testSaturatingOperationsNeverTrap() {
        XCTAssertEqual(Saturating.add(.max, 1), .max)
        XCTAssertEqual(Saturating.add(.min, -1), .min)
        XCTAssertEqual(Saturating.add(2, 3), 5)
        XCTAssertEqual(Saturating.subtract(.min, 1), .min)
        XCTAssertEqual(Saturating.subtract(.max, -1), .max)
        XCTAssertEqual(Saturating.subtract(5, 3), 2)
        XCTAssertEqual(Saturating.multiply(.max, 2), .max)
        XCTAssertEqual(Saturating.multiply(.max, -2), .min)
        XCTAssertEqual(Saturating.multiply(.min, -1), .max)
        XCTAssertEqual(Saturating.multiply(-3, 4), -12)
    }

    func testTokenUsageClampsNegativesAndSaturates() {
        let usage = TokenUsage(input: -5, output: -1)
        XCTAssertEqual(usage, .zero)
        XCTAssertEqual(TokenUsage(input: .max, output: 1).total, .max)
    }

    func testPolicyClampsAssignmentsAfterInit() {
        var policy = FeaturePolicy(name: "p", providerOrder: [])
        policy.maxAttempts = -3
        policy.tokenBudget = -1
        policy.latencyBudgetMilliseconds = -1
        policy.maxOutputTokens = -1_000_000
        policy.estimatedInputTokens = -9
        XCTAssertEqual(policy.maxAttempts, 1)
        XCTAssertEqual(policy.tokenBudget, 0)
        XCTAssertEqual(policy.latencyBudgetMilliseconds, 0)
        XCTAssertEqual(policy.maxOutputTokens, 1)
        XCTAssertEqual(policy.estimatedInputTokens, 0)
        policy.maxAttempts = 4
        XCTAssertEqual(policy.maxAttempts, 4, "in-range values are kept")
    }

    func testAMutatedPolicyCannotStretchTheBudgetOrSendANegativeCap() async throws {
        // An adapter that reports 0 tokens; a policy mutated after init toward a negative cap.
        let a = ScriptedProvider(manifest("a"), [miss(input: 0, output: 0)])
        let b = ScriptedProvider(manifest("b"), [ok(input: 0, output: 0)])
        var policy = openPolicy(["a", "b"], budget: 10)
        policy.maxOutputTokens = -1_000_000
        policy.estimatedInputTokens = -1_000_000
        let router = try GuidedRouter(providers: [a, b], clock: ManualClock())
        let result = try await router.route(Trip.self, prompt: "p", schema: tripSchema, policy: policy)
        // Reservation is 0 input + 1 output = 1 per attempt; both fit in 10, each charged 1.
        XCTAssertEqual(a.requests.first?.maxOutputTokens, 1)
        XCTAssertEqual(result.report.attempts.map(\.charged), [1, 1])
    }

    func testClaudeStopReasonStringsMap() {
        XCTAssertEqual(CompletionStopReason(claudeStopReason: "end_turn"), .endTurn)
        XCTAssertEqual(CompletionStopReason(claudeStopReason: "max_tokens"), .maxTokens)
        XCTAssertEqual(CompletionStopReason(claudeStopReason: "schema_enforcement_failed"), .schemaEnforcementFailed)
        XCTAssertEqual(CompletionStopReason(claudeStopReason: "refusal"), .refusal)
        XCTAssertEqual(CompletionStopReason(claudeStopReason: "tool_use"), .other("tool_use"))
    }

    func testPolicyClampsItsBounds() {
        let policy = FeaturePolicy(name: "p", providerOrder: [], maxAttempts: 0, tokenBudget: -1,
                                   latencyBudgetMilliseconds: -1, maxOutputTokens: 0, estimatedInputTokens: -1)
        XCTAssertEqual(policy.maxAttempts, 1)
        XCTAssertEqual(policy.tokenBudget, 0)
        XCTAssertEqual(policy.latencyBudgetMilliseconds, 0)
        XCTAssertEqual(policy.maxOutputTokens, 1)
        XCTAssertEqual(policy.estimatedInputTokens, 0)
        XCTAssertEqual(FeaturePolicy(name: "d", providerOrder: []).allowedPrivacy, [.onDevice])
    }

    func testSystemClockAdvancesWithRealTime() async throws {
        let clock = SystemMonotonicClock()
        let first = clock.nowMilliseconds()
        try await Task.sleep(nanoseconds: 20_000_000)
        let second = clock.nowMilliseconds()
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThanOrEqual(second - first, 10, "a 20 ms sleep moves the clock at least 10 ms")
        XCTAssertLessThan(second - first, 10_000, "milliseconds, not microseconds")
    }
}
