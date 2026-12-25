import Foundation
import XCTest
import GuaranteeRouter

/// The README's "Using it" example, with the two adapters replaced by scripted ones that replay
/// the documented failure: Claude stops with schema_enforcement_failed, the relaxed retry returns
/// a null budget. Imported without @testable, so it uses only the public API.
private struct Itinerary: GuidedValue {
    var title: String
    var nights: Int
    var budgetUSD: Int?

    func invariantViolations() -> [String] {
        var broken: [String] = []
        if nights < 1 { broken.append("nights < 1") }
        if let budgetUSD, budgetUSD < 0 { broken.append("budget < 0") }
        return broken
    }
}

final class ReadmeExampleTests: XCTestCase {
    func testReadmeExampleGivesARelaxedValueWithAnUnknownBudget() async throws {
        let claude = ScriptedProvider(manifest("claude-sonnet-5-6", .bestEffort, .thirdPartyCloud), [
            miss(),
            ok(#"{"title":"Lisbon","nights":3,"budgetUSD":null}"#),
        ])
        let onDevice = ScriptedProvider(manifest("on-device", .enforced, .onDevice), [ok()])
        let telemetry = GuidedTelemetry()
        let router = try GuidedRouter(providers: [onDevice, claude], telemetry: telemetry)

        let policy = FeaturePolicy(
            name: "trip-summary",
            providerOrder: ["claude-sonnet-5-6", "on-device"],
            allowedPrivacy: [.onDevice, .thirdPartyCloud],
            allowsRelaxedRetry: true,
            maxAttempts: 3,
            tokenBudget: 6_000)

        let result = try await router.route(
            Itinerary.self, prompt: "3 nights in Lisbon",
            schema: GuidedSchema(name: "Itinerary", strict: "{}", relaxed: "{}"),
            policy: policy,
            fallback: { nil })

        guard case let .repaired(trip, provider, repairs) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(provider, "claude-sonnet-5-6")
        XCTAssertEqual(repairs, [.relaxedSchema])
        XCTAssertNil(trip.budgetUSD)
        XCTAssertEqual(onDevice.requests.count, 0)
        XCTAssertEqual(result.report.wastedTokens, 140)
        let stats = await telemetry.snapshot()
        XCTAssertEqual(stats.map(\.schemaMisses), [1])
    }
}

/// The README's "What you write" Claude adapter sketch, copied verbatim, so it is compiled and run.
private struct ClaudeAdapter: GuidedProvider {
    let manifest: ProviderManifest
    let send: @Sendable (GuidedRequest) async throws -> Data   // your Messages API call

    func generate(_ request: GuidedRequest) async throws -> ProviderResponse {
        struct Body: Decodable {
            struct Block: Decodable { let type: String; let text: String? }
            struct Usage: Decodable { let input_tokens: Int64; let output_tokens: Int64 }
            let stop_reason: String
            let content: [Block]
            let usage: Usage
        }
        let body = try JSONDecoder().decode(Body.self, from: try await send(request))
        return ProviderResponse(
            text: body.content.compactMap(\.text).joined(),
            stopReason: CompletionStopReason(claudeStopReason: body.stop_reason),  // shipped and tested
            usage: TokenUsage(input: body.usage.input_tokens, output: body.usage.output_tokens))
    }
}

final class ReadmeAdapterSketchTests: XCTestCase {
    private func adapter(_ json: String) -> ClaudeAdapter {
        let claude = ProviderManifest(id: "claude", schemaGuarantee: .bestEffort, privacy: .thirdPartyCloud,
                                      contextTokens: 200_000, maxOutputTokens: 2_048)
        return ClaudeAdapter(manifest: claude, send: { _ in Data(json.utf8) })
    }

    func testTheSketchMapsAMessagesAPISchemaMiss() async throws {
        // Canned Messages API bodies (hand-written), the shapes the docs describe.
        let miss = adapter(#"{"stop_reason":"schema_enforcement_failed","content":[{"type":"text","text":"{\"title\":\"Lis"}],"usage":{"input_tokens":420,"output_tokens":14}}"#)
        let ok = adapter(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"{\"title\":\"Lisbon\",\"nights\":3,\"budgetUSD\":null}"}],"usage":{"input_tokens":430,"output_tokens":36}}"#)
        let request = GuidedRequest(prompt: "p", schemaName: "Itinerary", jsonSchema: "{}", mode: .strict, maxOutputTokens: 100)
        let missed = try await miss.generate(request)
        XCTAssertEqual(missed.stopReason, .schemaEnforcementFailed)
        XCTAssertEqual(missed.usage, TokenUsage(input: 420, output: 14))
        let answered = try await ok.generate(request)
        XCTAssertEqual(answered.stopReason, .endTurn)
        XCTAssertEqual(answered.text, #"{"title":"Lisbon","nights":3,"budgetUSD":null}"#)
    }

    func testResultTypesCanBeBuiltOutsideTheModule() {
        // Plain `import GuaranteeRouter`: these compile only if the inits are public.
        let request = GuidedRequest(prompt: "p", schemaName: "S", jsonSchema: "{}", mode: .relaxed, maxOutputTokens: 7)
        let skipped = SkippedProvider(provider: "x", reason: .unknownProvider)
        let attempt = AttemptRecord(provider: "a", mode: .strict, result: .schemaMiss,
                                    usage: TokenUsage(input: 1, output: 2), charged: 3, elapsedMilliseconds: 4)
        let report = GuidedReport(feature: "f", attempts: [attempt], skipped: [skipped], elapsedMilliseconds: 4)
        let result = GuidedResult<Int>(outcome: .failed(.allProvidersFailed), report: report)
        XCTAssertEqual(request.maxOutputTokens, 7)
        XCTAssertEqual(result.report.wastedTokens, 3)
        XCTAssertEqual(result.report.skipped, [skipped])
        XCTAssertEqual(ManifestError(problems: [.noProviders]).problems, [.noProviders])
    }

    func testDecodedTokenUsageIsClampedLikeTheInit() throws {
        let usage = try JSONDecoder().decode(TokenUsage.self, from: Data(#"{"input":-500,"output":-7}"#.utf8))
        XCTAssertEqual(usage, .zero)
        let kept = try JSONDecoder().decode(TokenUsage.self, from: Data(#"{"input":5,"output":7}"#.utf8))
        XCTAssertEqual(kept.total, 12)
        let roundTrip = try JSONDecoder().decode(TokenUsage.self, from: try JSONEncoder().encode(kept))
        XCTAssertEqual(roundTrip, kept)
    }
}
