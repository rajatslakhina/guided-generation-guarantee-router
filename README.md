# GuaranteeRouter

**One Swift call across model providers that promise different things about your schema, and one typed outcome when the promise breaks.** GuaranteeRouter routes a schema-constrained ("guided generation") request across providers such as Apple's on-device model, the Claude API and Amazon Bedrock, and turns a schema-miss stop reason, a Bedrock 400, a truncated or refused answer, fenced or prose-wrapped JSON, a value that breaks your invariants or a spent budget into one typed outcome: `valid`, `repaired`, `fallback` or `failed`, with a report of every attempt and the tokens it wasted.

<img src="https://raw.githubusercontent.com/rajatslakhina/guided-generation-guarantee-router-demo-app/v1.0.0/Demo/Screenshots/schemaMissrepeat.png" width="300" align="right" alt="Demo app, schema-miss scenario: REPAIRED from claude-sonnet-5-6 with relaxedSchema; 3 nights, budget unknown; strict attempt a schema miss, relaxed attempt usable">

Companion iOS app (seven scripted scenarios, run on the Simulator, with screenshots): **[guided-generation-guarantee-router-demo-app](https://github.com/rajatslakhina/guided-generation-guarantee-router-demo-app)**.

## Why this matters now

On 21 December 2026 Anthropic changed what structured outputs promise. Its changelog says Claude Opus 5.6 and Claude Sonnet 5.6 "use Structured Outputs v2, a breaking change: the API no longer guarantees that a response matches your schema. This applies to JSON outputs and strict tool use." ([Claude changelog](https://claude.com/changelog/structured-outputs-v2))

Anthropic's troubleshooting page ([Troubleshooting structured outputs › The stop reason is `schema_enforcement_failed`](https://platform.claude.com/docs/en/build-with-claude/structured-outputs/troubleshooting#schema-enforcement-failed)) says "In rare cases, a response might not match your schema," and is concrete about what an app then receives:

- "The response has a 200 status code and `stop_reason: "schema_enforcement_failed"`."
- "`content` can be empty, and the JSON can be cut short or absent."
- "You're billed for the response."
- On Amazon Bedrock, "The request returns a 400 error or, on a stream, ends with an error." (The changelog: "On Amazon Bedrock, you get a 400 error instead for now, so apps need to handle both.")
- "At `schema_enforcement_failed`, the SDK doesn't retry the request."

Meanwhile Apple describes guided generation in the Foundation Models framework as giving "strong guarantees that the response is in a format you expect" ([Apple: Generating Swift data structures with guided generation](https://developer.apple.com/documentation/foundationmodels/generating-swift-data-structures-with-guided-generation)).

So an app that hides "the model" behind one protocol now has providers underneath that fail in different shapes: a success status with a stop reason, an HTTP error, prose or a code fence around otherwise good JSON, and (from any provider) JSON that matches the schema but is wrong for the domain, like a trip of zero nights. Each of those needs a decision: retry, repair, ask with a looser schema, switch provider, or fall back to a screen without AI. Leaving that decision to each feature team can leave each feature with its own answer, and no record of which one ran. This package makes it one policy per feature, written down and tested.

## What one `route` call does

```
FeaturePolicy ──► plan: drop providers the feature may not use
                  (declared privacy class, best-effort schema when enforcement is required,
                   unknown or repeated IDs, your input estimate + output cap larger than
                   the context: the router never measures the prompt)
                      │
       for each eligible provider, in order:
                      ▼
   stop if: attempt cap reached · latency budget used up
   skip to the next provider if its token reservation does not fit the budget
                      │
         call with the STRICT schema
                      │
   stop reason ≠ endTurn ──► schemaMiss / truncated / refused / unexpectedStop
   (Bedrock-style 400 = schemaMiss too)            │
                      │                            └─ schemaMiss + policy allows it:
   decode ─ fails ─► JSONRepair (fence / prose)       ask the SAME provider once more
                      │                               with the RELAXED schema
   invariantViolations() non-empty ──► next provider
                      │
                 valid / repaired  ──► done
                      ▼
   nothing usable ──► fallback() (your non-AI path) or failed(reason)
```

Every attempt is recorded (`AttemptRecord`: provider, schema mode, result, reported usage, what it cost the budget, elapsed time), and `GuidedTelemetry` aggregates the reports per provider: attempts, usable results, schema misses, other failures, reported and wasted tokens, and the price of the wasted tokens from the provider's manifest.

## Using it

```swift
import GuaranteeRouter

struct Itinerary: GuidedValue {
    var title: String
    var nights: Int
    var budgetUSD: Int?   // required in the strict schema, nullable in the relaxed one

    func invariantViolations() -> [String] {
        var broken: [String] = []
        if nights < 1 { broken.append("nights < 1") }
        if let budgetUSD, budgetUSD < 0 { broken.append("budget < 0") }
        return broken
    }
}

let telemetry = GuidedTelemetry()
// `onDevice` and `claude` are adapters you write (see "What you write" below).
// Init throws ManifestError if any manifest is invalid: no router beats a wrong one.
let router = try GuidedRouter(providers: [onDevice, claude], telemetry: telemetry)

let policy = FeaturePolicy(
    name: "trip-summary",
    providerOrder: ["claude-sonnet-5-6", "on-device"],
    allowedPrivacy: [.onDevice, .thirdPartyCloud],  // the default is [.onDevice]
    allowsRelaxedRetry: true,
    maxAttempts: 3,
    tokenBudget: 6_000)

let result = try await router.route(
    Itinerary.self, prompt: prompt,
    schema: GuidedSchema(name: "Itinerary", strict: strictJSONSchema, relaxed: relaxedJSONSchema),
    policy: policy,
    fallback: { nil })  // or return a value from a screen without AI

switch result.outcome {
case let .valid(trip, provider): show(trip, from: provider)
case let .repaired(trip, provider, repairs): show(trip, from: provider, note: repairs)  // [.relaxedSchema]: budget may be nil
case let .fallback(trip, reason): show(trip, note: reason)
case let .failed(reason): showManualEntry(reason)
}
print(result.report.wastedTokens)
```

`route` throws only `CancellationError`, and only when the calling task is cancelled (after recording the attempts made so far in telemetry). Everything else is a value in `outcome` or `report`.

**The smallest setup that works** (a solo developer, one feature): one provider adapter, a policy that lists it (`providerOrder: ["<its id>"]`; the default allows only `.onDevice`, so a cloud adapter also needs `allowedPrivacy: [.thirdPartyCloud]`), the other defaults (two attempts, repair on, no relaxed retry), and a `fallback` closure. Add a second provider, the relaxed schema and telemetry when the first one's miss rate shows you need them.

## Design decisions and the alternatives I rejected

1. **Parse only on `endTurn`.** Claude's docs open with "Parse JSON output only when `stop_reason` is `end_turn`". The router never decodes a response that stopped for any other reason, even if the text happens to look like valid JSON, and a test pins that for `maxTokens`, `refusal`, `schema_enforcement_failed` and an unknown stop reason. *Rejected:* "decode whatever came back and see if it fits", which turns a cut-off object with all-optional fields into a quietly incomplete value.
2. **Repair removes text; it never adds any.** `JSONRepair` strips a code fence that starts the text (none, `json` or `JSON` as the language, LF or CRLF) or pulls out the single top-level object from surrounding prose. It returns `nil` for no object, two objects, any object that never closes, a square bracket outside the object (it does not unwrap a top-level array), a fence that is opened but not closed or names another language, more than one fenced block, and any fence after leading prose. Each of those cases has a test. *Rejected:* closing a truncated object by appending brackets, and asking a second model to "fix the JSON". Both can invent structure, and the second also costs another call.
3. **A looser schema after a schema miss.** After a schema miss, the policy can ask the same provider once more with a relaxed schema in which the hard-to-know fields may be `null`. The demo's budget field comes back `nil` ("unknown") instead of a made-up number, and the outcome says `.repaired(..., repairs: [.relaxedSchema])` so the UI can show it. *Trade-off:* that retry is a second billed call; it counts against `maxAttempts` and `tokenBudget`, and the report shows both calls. *What it does not do:* catch a made-up value. Anthropic's docs say: "Keep the property required, and allow `null` if your input might lack a value for it. Otherwise, Claude might make up a value. Claude might also skip an optional property, even when your input has a value for it." A made-up value that matches the schema and passes your invariants comes back `.valid`, and the router cannot tell. So follow that advice in the strict schema for any field your input may lack; the relaxed retry covers the remaining case, a strict schema that the provider could not match at all. The demo's strict schema makes the budget a non-null integer only so the scripted miss can show the retry path.
4. **The same schema miss, whatever shape it arrives in.** `CompletionStopReason.schemaEnforcementFailed` (Claude API; `CompletionStopReason(claudeStopReason:)` maps the API's strings) and `ProviderError.responseDidNotMatchSchema` (an adapter for Bedrock's HTTP 400) both become `AttemptResult.schemaMiss`, with the usage the adapter reports. Feature code never branches on which vendor is underneath.
5. **Domain invariants after decoding.** A value can match the schema and still be wrong. `GuidedValue.invariantViolations()` runs on every decoded value; a violation is a failed attempt and the router moves to the next provider.
6. **A token budget that gates attempts.** An attempt starts only if its reservation (your input estimate plus the output cap) fits what is left. Each finished attempt is charged its reservation or its reported usage, whichever is larger, so an adapter that reports 0 tokens cannot make room for more attempts (tested), and the policy's bounds are clamped on every assignment, not only in `init` (tested). It does not cap the bill: see Honest limits. *Trade-off:* it is conservative; it can refuse an attempt that would have fit.
7. **Privacy fails closed, as declared.** `FeaturePolicy` allows only `.onDevice` unless the feature lists more. A prompt goes to a provider whose manifest declares `.thirdPartyCloud` only when the feature's policy names that class, and the report lists every provider skipped for privacy. The router trusts each adapter's declared class: an adapter labelled `.onDevice` that calls a server defeats this.
8. **The manifest is checked when the router is built.** No providers, an empty or duplicate ID, a context or output cap of 0 or less, an output cap above the context, or a negative price: `GuidedRouter.init` throws `ManifestError` listing every problem.
9. **A stateless router.** `GuidedRouter` is a `Sendable` value type with no mutable state, so concurrent `route` calls cannot interfere; telemetry is an actor whose `record` takes one whole report per route call and has no suspension point inside (a test runs 50 routes concurrently against one router and one telemetry actor and checks exact counts).
10. **No dependency on Foundation Models or any vendor SDK.** The package targets iOS 17+ and macOS 14+; CI builds and tests it on macOS 15 (Xcode 16.4) and on the macos-26 image's default Xcode, without Apple Intelligence hardware. The adapters (where the SDKs live) are yours. *Rejected:* shipping adapters, which would tie every release to three SDKs' release cycles.

## What it adds over the SDKs

The Claude SDK reports `schema_enforcement_failed` and, by its own docs, does not retry. Foundation Models gives you one model. Neither decides, per feature, which providers a prompt may reach, when a looser schema is acceptable, how many tokens a request may reserve before each attempt, or what the screen shows when nothing works. That decision layer, with every attempt recorded, is what this package is.

## How Claude's recovery steps map onto it

The docs list four steps for `schema_enforcement_failed`. Here is what the router does for each, and what stays with you:

| Claude docs step | In GuaranteeRouter |
|---|---|
| "Discard the response. Don't run its tool calls, and leave it out of your conversation history." | The response is never decoded and never returned. The router keeps no history. If your adapter keeps a conversation, dropping the failed turn is the adapter's job. |
| "Send the request again from your own code." | Not as written: the router never resends the identical request to the same provider (a provider listed twice is skipped). It moves to the next provider in the policy, or asks the same provider again with the relaxed schema. To resend the same request, register a second adapter for the same model under another ID. Never an unbounded loop: `maxAttempts`, `tokenBudget` and `latencyBudgetMilliseconds` bound it. |
| "If it fails again, check that your prompt and your schema ask for the same keys and values." | Not automatic. `GuidedTelemetry` shows each provider's miss rate (`schemaMissPercent`), which is where you see that a prompt and schema disagree. |
| "If they do, log the request or send it to a person instead of dropping it." | `fallback` (your path without AI) and `.failed(reason)`, with the full `GuidedReport` to log. |

## What you write

- **The adapters.** One `GuidedProvider` per model: call the SDK, map its stop reason to `CompletionStopReason`, map Bedrock's schema 400 to `ProviderError.responseDidNotMatchSchema(usage:)`, report usage, and declare an honest manifest (privacy class, schema guarantee, caps). For Bedrock, map only the 400 whose message says "the response could not be completed to match the schema" (the docs' wording) to `ProviderError.responseDidNotMatchSchema`; a 400 that rejects your schema as invalid is permanent, so map it to `.other` (the docs also warn that "The error on a stream might not give the reason"). This package ships none; the demo app's are scripted.
- **An on-device adapter that earns `.enforced`.** The router passes JSON Schema strings; Apple's guarantee applies to guided generation with a generation schema (a `@Generable` type, or a schema built at run time). An on-device adapter declares `.enforced` only if it actually generates with such a schema matching the strict (or relaxed) JSON Schema it is handed, then encodes the value to JSON for the router to decode. The schema strings are what the adapter promises to honour; the router cannot check that it does. A sketch of the mapping part of a Claude Messages API adapter (the request builder and HTTP call are yours; this exact code is compiled and run against canned response bodies in `ReadmeExampleTests.swift`):

  ```swift
  struct ClaudeAdapter: GuidedProvider {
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
  ```
- **The two JSON Schemas** per feature (strict and, if you want the relaxed retry, relaxed). The router passes them through as strings and does not validate them.
- **The invariants** for each value type, and the `fallback` path.

## Honest limits

- **Nothing here has called a real model.** The tests and the demo use scripted providers that replay hand-written responses shaped like the documented cases. No Claude, Bedrock or Foundation Models call was made while building or verifying this package.
- **JSON output only.** Strict tool use (where the docs say a non-matching tool call "is left out, with the calls after it") and streaming are not handled.
- **Server-side effects are not undone.** The docs warn that "Server tools might have run already, and they can run again." The router cannot know or reverse that; a retry or a provider switch can repeat them.
- **The latency budget does not interrupt a running call.** It stops new attempts from starting. To stop a call in flight, cancel the calling task. The call ends as soon as the adapter honours cancellation (or runs to the end if it does not); the router records the attempt and throws `CancellationError` instead of starting another attempt or running the fallback. A usable value that arrives after cancellation is still returned. An adapter that throws `CancellationError` while the caller is not cancelled counts as a failed attempt, and the route moves on.
- **The token budget gates attempts; it does not cap the bill.** An attempt starts only if its reservation (your `estimatedInputTokens` plus the output cap) fits. A prompt longer than the estimate, or an adapter that ignores `maxOutputTokens`, is billed more, and the report shows it (a test pins 50,100 reported tokens against a 2,000-token budget). The router never measures the prompt.
- **Budgets are tokens, not money.** Prices are used only to report the cost of wasted tokens, rounded down per attempt (input and output separately).
- **Manifests are declared, not checked.** Privacy class, schema guarantee and caps are whatever each adapter says.
- **Consent is yours to collect.** Before a feature's policy lists `.thirdPartyCloud`, tell the person which provider receives what (the prompt and anything in it), and get consent where the law or your privacy policy requires it. Listing a `.thirdPartyCloud` provider after the on-device one in `providerOrder` sends the prompt off the device whenever the on-device attempt fails or is skipped; listing it first, as the example above does, sends every request off the device.
- **Telemetry lives in memory for one app launch.** Nothing is persisted or sent anywhere. Reports and telemetry hold no prompt or response text from the router itself. They do carry strings your code supplies: `ProviderError.other`, unknown stop reasons, the feature name and your invariant messages. Keep content out of those. The prompt itself goes wherever the policy allows: to a third-party API only when the feature lists `.thirdPartyCloud`, under that provider's own data terms.
- **A made-up value is not detected.** A value that matches the schema and passes your invariants is `.valid`, even if the model invented it. Allow `null` in the strict schema for fields your input may lack, as Anthropic's docs advise.
- **Extracting from prose can turn a non-answer into a value.** "I can't do that, but here is an example: {…}" becomes `.repaired([.extractedFromProse])` if the object decodes and passes your invariants. Turn `allowsRepair` off for features where that matters.
- **Other routes to Claude report the miss differently.** Through the OpenAI SDK compatibility layer, the docs say `finish_reason` is `length`, which an adapter would map to `.maxTokens`: recorded as truncated, not a schema miss, so the relaxed retry never runs. In batch results the result type is `succeeded`; the adapter must read the message's stop reason.
- **Repair handles a single top-level object.** A top-level JSON array, two objects, or a square bracket outside the object makes repair return `nil`.
- **Invariants are only as good as the ones you write**, and the schemas are passed through unchecked.

## Install

```swift
.package(url: "https://github.com/rajatslakhina/guided-generation-guarantee-router.git", from: "1.0.0")
```

Then add `.product(name: "GuaranteeRouter", package: "guided-generation-guarantee-router")` to your target's dependencies (in Xcode: add the package URL and pick GuaranteeRouter). iOS 17+ / macOS 14+, Swift 6 language mode, Xcode 16.4 or later.

## Run the tests

```sh
swift test
# Mutation check (a few minutes); it refuses to run in a working tree with changes:
D=$(mktemp -d) && git clone --quiet . "$D" && cd "$D" && python3 scripts/mutation-test.py
```

## Verification

The local checks below ran on the source of this release, library commit `6cf806d`, before it was squashed into the release commit (same Swift sources and tests).

- **Clean build and tests** (Xcode 27.3, Swift 6.4.4): `rm -rf .build`, then `swift build -Xswiftc -warnings-as-errors` (debug and release) with no warnings, and `swift test -Xswiftc -warnings-as-errors`: **81 tests, 0 failures**.
- **Mutation check**, in a clean clone: `python3 scripts/mutation-test.py` changed one comparison, clamp or early exit at a time, rebuilt and re-ran the suite: **144 of 144 mutants killed**, none survived, none failed to build. The script's docstring names the code paths deliberately left without a mutant and why.
- **Simulator**: the library has no app. The [companion demo](https://github.com/rajatslakhina/guided-generation-guarantee-router-demo-app), built against this source as a local package (demo commit `2b600fe`), was launched on an iOS Simulator (Xcode 27.3) once per scenario, plus a second route of the schema-miss scenario: 8 launches, each still running when its screenshot was taken. Its run against this release, resolved from GitHub, is recorded in the demo's v1.0.0 release notes.
- **CI** ([Actions](https://github.com/rajatslakhina/guided-generation-guarantee-router/actions)), on each push to `main` and on pull requests: `swift build` (debug and release) and `swift test` with warnings as errors on the `macos-26` image's default Xcode; then, in parallel, the same on `macos-15` with Xcode 16.4 selected and asserted (the oldest Xcode this README claims), and an `xcodebuild` build for `generic/platform=iOS Simulator`. Each job's result on the release commit is in the [v1.0.0 release notes](https://github.com/rajatslakhina/guided-generation-guarantee-router/releases/tag/v1.0.0).
- **Not run**: no real model was called (no Claude, Bedrock or Foundation Models request); the adapters in the tests and the demo replay hand-written responses.

## License

MIT. See [LICENSE](LICENSE).
