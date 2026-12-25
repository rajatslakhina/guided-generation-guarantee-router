#!/usr/bin/env python3
"""Flip-and-delete mutation check for GuaranteeRouter.

Each mutant replaces one exact snippet in one source file, builds the package and its tests
(`swift build --build-tests`), runs `swift test`, and restores the file. A mutant is killed only
when it builds and at least one test fails (a trap counts: the test process fails). A mutant that
does not compile is reported as BUILD-FAIL, not as a kill, because it proves nothing about the
tests. The script first checks that every pattern occurs exactly once (exit 1 otherwise), and
exits 1 if any mutant survives, times out or fails to build, so it can gate a commit.

Every comparison, clamp and early exit in Sources is changed by at least one mutant below (a flip
of the comparison, or for a guard or branch a deletion or a changed body), except these, named
here with the reason:
  - SystemMonotonicClock's `clock_gettime` failure guard: an OS failure the tests cannot inject.
  - SystemMonotonicClock's seconds-to-milliseconds factor: a short sleep cannot tell it apart
    unless it happens to cross a second boundary, so a mutant would pass or fail by chance.
  - The flip `scalars.count >= 6` -> `> 6` in JSONRepair.stripFence is equivalent: at exactly
    6 scalars the text between the fences is empty, so there is no newline and the result is nil
    either way. The guard's deletion mutant (an out-of-range slice on "```") is listed below.

Run it in a clean clone of the commit, never in a working tree someone is building from:
    D=$(mktemp -d) && git clone --quiet . "$D" && cd "$D" && python3 scripts/mutation-test.py
"""
import pathlib
import subprocess
import sys
import time

S = "Sources/GuaranteeRouter/"
R = S + "GuidedRouter.swift"
J = S + "JSONRepair.swift"
P = S + "ProviderManifest.swift"
T = S + "GuidedTelemetry.swift"
V = S + "Provider.swift"
O = S + "Outcome.swift"
MUTANTS = [
    # (file, original, mutant, what it breaks)
    (P, "guard !manifests.isEmpty else { return [.noProviders] }", "guard true else { return [.noProviders] }", "empty manifest list refused"),
    (P, "if id.rawValue.isEmpty { problems.append(.emptyID) }", "", "empty id refused"),
    (P, "if !seen.insert(id).inserted { problems.append(.duplicateID(id)) }", "seen.insert(id)", "duplicate id refused"),
    (P, "if manifest.contextTokens <= 0 {", "if manifest.contextTokens < 0 {", "context boundary"),
    (P, "if manifest.maxOutputTokens <= 0 {", "if manifest.maxOutputTokens < 0 {", "max output boundary"),
    (P, "if manifest.maxOutputTokens > manifest.contextTokens {", "if manifest.maxOutputTokens >= manifest.contextTokens {", "output vs context boundary"),
    (P, "if manifest.inputMicroUSDPerMillionTokens < 0 || manifest.outputMicroUSDPerMillionTokens < 0 {", "if manifest.inputMicroUSDPerMillionTokens < 0 {", "negative output price refused"),
    (P, "if manifest.inputMicroUSDPerMillionTokens < 0 || manifest.outputMicroUSDPerMillionTokens < 0 {", "if manifest.outputMicroUSDPerMillionTokens < 0 {", "negative input price refused"),
    (P, "if manifest.inputMicroUSDPerMillionTokens < 0 ||", "if manifest.inputMicroUSDPerMillionTokens <= 0 ||", "input price boundary"),
    (P, "|| manifest.outputMicroUSDPerMillionTokens < 0 {", "|| manifest.outputMicroUSDPerMillionTokens <= 0 {", "output price boundary"),
    (R, "        if Task.isCancelled {\n            await telemetry?.record(report(), manifests: manifests)\n            throw CancellationError()\n        }\n        let failure", "        let failure", "cancelled caller gets no fallback"),
    (R, "guard problems.isEmpty else { throw ManifestError(problems: problems) }", "", "router fails closed on bad manifests"),
    (R, "guard seen.insert(id).inserted else {", "guard seen.insert(id).inserted || true else {", "listed twice skipped"),
    (R, "guard policy.allowedPrivacy.contains(manifest.privacy) else {", "guard true else {", "privacy class enforced"),
    (R, "guard !policy.requiresEnforcedSchema || manifest.schemaGuarantee == .enforced else {", "guard true else {", "enforcement requirement"),
    (R, "guard needed <= manifest.contextTokens else {", "guard needed < manifest.contextTokens else {", "context fit boundary"),
    (R, "guard attempts.count < policy.maxAttempts else {", "guard attempts.count <= policy.maxAttempts else {", "attempt cap boundary"),
    (R, "guard elapsed(since: start) < policy.latencyBudgetMilliseconds else {", "guard elapsed(since: start) <= policy.latencyBudgetMilliseconds else {", "latency boundary"),
    (R, "guard reservation <= remaining else {", "guard reservation < remaining else {", "token budget boundary"),
    (R, "let cost = max(reservation, usage.total)", "let cost = usage.total", "under-reporting adapter charged its reservation"),
    (R, "let cost = max(reservation, usage.total)", "let cost = reservation", "over-reporting adapter charged its usage"),
    (R, "                    budgetSkipped = true\n", "", "budget skip reported as budget failure"),
    (R, "                    continue providers\n                }\n                if Task.isCancelled {", "                    break providers\n                }\n                if Task.isCancelled {", "budget skip tries the next provider"),
    (R, "                if Task.isCancelled {\n                    await telemetry?.record(report(), manifests: manifests)\n                    throw CancellationError()\n                }\n", "", "cancelled caller makes no call"),
    (R, "jsonSchema: mode == .strict ? schema.strict : (schema.relaxed ?? schema.strict),", "jsonSchema: schema.strict,", "relaxed request carries the relaxed schema"),
    (R, "if result == .schemaMiss, mode == .strict, policy.allowsRelaxedRetry,", "if result == .schemaMiss, policy.allowsRelaxedRetry,", "relaxed retry only once"),
    (R, "if result == .schemaMiss, mode == .strict, policy.allowsRelaxedRetry,", "if result == .schemaMiss, mode == .strict,", "relaxed retry needs the policy"),
    (R, "policy.allowsRelaxedRetry, schema.relaxed != nil {", "policy.allowsRelaxedRetry {", "relaxed retry needs a relaxed schema"),
    (R, "if result == .schemaMiss, mode == .strict,", "if mode == .strict,", "relaxed retry only after a schema miss"),
    (R, "let all = mode == .relaxed ? [RepairKind.relaxedSchema] + repairs : repairs", "let all = repairs", "relaxed result reported as repaired"),
    (R, "let all = mode == .relaxed ? [RepairKind.relaxedSchema] + repairs : repairs", "let all = mode == .relaxed ? [RepairKind.relaxedSchema] : repairs", "relaxed result keeps text repairs"),
    (R, "        if let value = fallback?() {\n            return await finish(.fallback(value, because: failure))\n        }\n", "", "fallback used"),
    (R, "(attempts.isEmpty ? .noEligibleProvider : .allProvidersFailed))", "(attempts.isEmpty ? .allProvidersFailed : .allProvidersFailed))", "no eligible provider reported"),
    (R, "if case let .responseDidNotMatchSchema(usage) = error { return (.schemaMiss, usage, nil) }", "", "Bedrock 400 is a schema miss"),
    (R, "if case let .responseDidNotMatchSchema(usage) = error { return (.schemaMiss, usage, nil) }", "if case .responseDidNotMatchSchema = error { return (.schemaMiss, .zero, nil) }", "Bedrock 400 usage kept"),
    (R, "        case .endTurn: break\n", "        case .endTurn, .maxTokens: break\n", "truncated output never decoded"),
    (R, "        case .schemaEnforcementFailed: return (.schemaMiss, usage, nil)\n", "        case .schemaEnforcementFailed: break\n", "schema_enforcement_failed never decoded"),
    (R, "        case .refusal: return (.refused, usage, nil)\n", "        case .refusal: return (.unexpectedStop(\"refusal\"), usage, nil)\n", "refusal recorded"),
    (R, "        guard violations.isEmpty else { return (.invariantViolated(violations), usage, nil) }\n", "", "invariants checked"),
    (R, "guard allowsRepair, let (json, repairs)", "guard let (json, repairs)", "repair can be turned off"),
    (R, "min(policy.maxOutputTokens, manifest.maxOutputTokens)", "policy.maxOutputTokens", "provider output cap respected"),
    (R, "max(0, Saturating.subtract(clock.nowMilliseconds(), start))", "Saturating.subtract(clock.nowMilliseconds(), start)", "backwards clock clamped to 0"),
    (R, "max(0, Saturating.subtract(clock.nowMilliseconds(), start))", "min(0, Saturating.subtract(clock.nowMilliseconds(), start))", "elapsed time measured"),
    (R, "return (.providerFailed(.other(String(describing: type(of: error)))), .zero, nil)", "return (.providerFailed(.unavailable), .zero, nil)", "unknown errors named"),
    (J, "guard !repairs.isEmpty else { return nil }", "", "clean JSON needs no repair"),
    (J, "                } else if scalar == \"\\\\\" {\n                    escaped = true\n", "", "escaped quotes stay in the string"),
    (J, "                if escaped {\n                    escaped = false\n", "                if escaped {\n                    escaped = true\n", "escape ends after one character"),
    (J, "            case \"\\\"\": inString = true\n", "", "braces inside strings ignored"),
    (J, "            case \"{\": depth += 1\n", "", "nested objects"),
    (J, "while start < end, isSpace(scalars[start]) { start += 1 }", "", "leading whitespace trimmed"),
    (J, "while end > start, isSpace(scalars[end - 1]) { end -= 1 }", "", "trailing whitespace trimmed"),
    (T, "entry.attempts = Saturating.add(entry.attempts, 1)", "entry.attempts = Saturating.add(entry.attempts, 2)", "attempts counted"),
    (T, "entry.reportedTokens = Saturating.add(entry.reportedTokens, attempt.usage.total)", "entry.reportedTokens = attempt.usage.total", "reported tokens summed"),
    (T, "entry.usable = Saturating.add(entry.usable, 1)", "entry.usable = Saturating.add(entry.usable, 0)", "usable counted"),
    (T, "entry.schemaMisses = Saturating.add(entry.schemaMisses, 1)", "entry.otherFailures = Saturating.add(entry.otherFailures, 1)", "schema misses counted apart"),
    (T, "entry.otherFailures = Saturating.add(entry.otherFailures, 1)", "entry.otherFailures = Saturating.add(entry.otherFailures, 0)", "other failures counted"),
    (T, "if !attempt.result.isUsable {", "if true {", "usable attempts are not waste"),
    (T, "routes = Saturating.add(routes, 1)", "routes = Saturating.add(routes, 0)", "routes counted"),
    (T, "stats.values.sorted { $0.provider < $1.provider }", "stats.values.sorted { $0.provider > $1.provider }", "snapshot order"),
    (T, "guard attempts > 0 else { return 0 }", "guard attempts >= 0 else { return 0 }", "miss percent with no attempts"),
    (T, "Saturating.multiply(usage.output, manifest.outputMicroUSDPerMillionTokens) / 1_000_000", "Saturating.multiply(usage.output, manifest.inputMicroUSDPerMillionTokens) / 1_000_000", "output price used"),
    (T, "Saturating.multiply(usage.input, manifest.inputMicroUSDPerMillionTokens) / 1_000_000", "Saturating.multiply(usage.input, manifest.inputMicroUSDPerMillionTokens) / 1_000", "price unit"),
    (O, "attempts.filter { !$0.result.isUsable }", "attempts.filter { $0.result.isUsable }", "wasted tokens"),
    (O, "self.maxAttempts = max(1, maxAttempts)", "self.maxAttempts = max(0, maxAttempts)", "attempt clamp"),
    (O, "self.tokenBudget = max(0, tokenBudget)", "self.tokenBudget = tokenBudget", "budget clamp"),
    (O, "self.latencyBudgetMilliseconds = max(0, latencyBudgetMilliseconds)", "self.latencyBudgetMilliseconds = latencyBudgetMilliseconds", "latency clamp"),
    (O, "self.maxOutputTokens = max(1, maxOutputTokens)", "self.maxOutputTokens = max(0, maxOutputTokens)", "output clamp"),
    (O, "self.estimatedInputTokens = max(0, estimatedInputTokens)", "self.estimatedInputTokens = estimatedInputTokens", "input estimate clamp"),
    (O, "allowedPrivacy: Set<PrivacyClass> = [.onDevice],", "allowedPrivacy: Set<PrivacyClass> = Set(PrivacyClass.allCases),", "privacy fails closed by default"),
    (V, "self.input = max(0, input)", "self.input = input", "negative input usage clamped"),
    (V, "self.output = max(0, output)", "self.output = output", "negative output usage clamped"),
    (V, "        return b > 0 ? .max : .min\n", "        return .max\n", "add saturates downward"),
    (V, "        return b < 0 ? .max : .min\n", "        return .min\n", "subtract saturates upward"),
    (V, "        return (a < 0) == (b < 0) ? .max : .min\n", "        return .max\n", "multiply saturates downward"),
    (J, "guard let objects = topLevelObjects(in: body), objects.count == 1, let only", "guard let objects = topLevelObjects(in: body), let only", "two objects refused"),
    (J, "if only.count != body.count {", "if only.count == body.count {", "prose extraction recorded"),
    (J, "guard language.isEmpty || language == \"json\" || language == \"JSON\" else { return nil }", "", "other fence languages refused"),
    (J, "guard language.isEmpty || language == \"json\" || language == \"JSON\" else { return nil }", "guard language == \"json\" || language == \"JSON\" else { return nil }", "bare fence stripped"),
    (J, "guard language.isEmpty || language == \"json\" || language == \"JSON\" else { return nil }", "guard language.isEmpty || language == \"json\" else { return nil }", "upper-case JSON fence stripped"),
    (J, "Array(scalars[(scalars.count - 3)...]) == fence else { return nil }", "true else { return nil }", "fence must close at the end"),
    (J, "            guard let inner = stripFence(body) else { return nil }\n            body = trimmed(inner)", "            if let inner = stripFence(body) { body = trimmed(inner) }", "unclosed or foreign fence refused"),
    (J, "if info.last == \"\\r\" { info = info.dropLast() }", "", "CRLF after the fence language"),
    (J, "guard let newline = inner.firstIndex(of: \"\\n\") else { return nil }", "guard let newline = inner.firstIndex(of: \"\\r\") else { return nil }", "fence language ends at a newline"),
    (J, "if scalar == \"[\" || scalar == \"]\" { return nil }", "if scalar == \"[\" { return nil }", "stray closing bracket refused"),
    (J, "if scalar == \"[\" || scalar == \"]\" { return nil }", "if scalar == \"]\" { return nil }", "top-level array refused"),
    (J, "return depth == 0 ? objects : nil", "return objects", "unclosed object refused"),
    (J, "                } else if scalar == \"\\\"\" {\n                    inString = false\n", "", "strings end at the closing quote"),
    (J, "                if depth == 0 {\n                    objects.append(current)", "                if depth <= 1 {\n                    objects.append(current)", "object ends at depth 0"),
    (J, "scalars.count >= 3 && Array(scalars[0..<3]) == fence", "scalars.count >= 3", "fence detection"),
    (R, "        if let value = try? decoder.decode(Value.self, from: Data(text.utf8)) { return (value, []) }\n", "", "clean JSON decodes without repair"),
    (R, "return await finish(all.isEmpty\n                        ? .valid(value, provider: id)", "return await finish(false\n                        ? .valid(value, provider: id)", "valid vs repaired"),
    (R, "let failure = stop ?? (budgetSkipped", "let failure = Optional<GuidedFailure>.none ?? (budgetSkipped", "attempt cap and latency reported"),
    (R, "        } catch is CancellationError {\n            return (.cancelled, .zero, nil)\n", "", "adapter cancellation recorded as cancelled"),
    (R, "case let .other(reason): return (.unexpectedStop(reason), usage, nil)", "case .other: return (.unexpectedStop(\"other\"), usage, nil)", "unknown stop reason kept"),
    (R, "skipped.append(SkippedProvider(provider: id, reason: .unknownProvider))", "skipped.append(SkippedProvider(provider: id, reason: .listedTwice))", "unknown provider reported"),
    (R, "                if let (value, repairs) = produced {", "                if Task.isCancelled { throw CancellationError() }\n                if let (value, repairs) = produced {", "usable value kept after cancellation"),
    (T, "if let manifest = manifests[attempt.provider] {", "if let manifest = manifests.values.first {", "waste priced with its own manifest"),
    (V, "        case \"end_turn\": self = .endTurn\n", "", "end_turn mapped"),
    (V, "        case \"max_tokens\": self = .maxTokens\n", "", "max_tokens mapped"),
    (V, "        case \"schema_enforcement_failed\": self = .schemaEnforcementFailed\n", "", "schema_enforcement_failed mapped"),
    (V, "        case \"refusal\": self = .refusal\n", "", "refusal mapped"),
    (V, "        let (sum, overflow) = a.addingReportingOverflow(b)\n        guard overflow else", "        let (sum, overflow) = a.addingReportingOverflow(b)\n        guard !overflow else", "add overflow check"),
    (V, "        let (difference, overflow) = a.subtractingReportingOverflow(b)\n        guard overflow else", "        let (difference, overflow) = a.subtractingReportingOverflow(b)\n        guard !overflow else", "subtract overflow check"),
    (V, "        let (product, overflow) = a.multipliedReportingOverflow(by: b)\n        guard overflow else", "        let (product, overflow) = a.multipliedReportingOverflow(by: b)\n        guard !overflow else", "multiply overflow check"),
    (V, "let milliseconds = Int64(spec.tv_nsec) / 1_000_000", "let milliseconds = Int64(spec.tv_nsec) / 1_000", "clock nanoseconds to milliseconds"),
    (O, "didSet { maxAttempts = max(1, maxAttempts) }", "didSet {}", "attempt clamp after init"),
    (O, "didSet { tokenBudget = max(0, tokenBudget) }", "didSet {}", "budget clamp after init"),
    (O, "didSet { latencyBudgetMilliseconds = max(0, latencyBudgetMilliseconds) }", "didSet {}", "latency clamp after init"),
    (O, "didSet { maxOutputTokens = max(1, maxOutputTokens) }", "didSet {}", "output clamp after init"),
    (O, "didSet { estimatedInputTokens = max(0, estimatedInputTokens) }", "didSet {}", "input estimate clamp after init"),
    (J, "scalar == \" \" ||", "scalar == \"x\" ||", "space trimmed"),
    (J, "|| scalar == \"\\n\" ||", "|| scalar == \"x\" ||", "newline trimmed"),
    (J, "|| scalar == \"\\r\" ||", "|| scalar == \"x\" ||", "carriage return trimmed"),
    (J, "|| scalar == \"\\t\"", "|| scalar == \"x\"", "tab trimmed"),
    (J, "scalars.count >= 3 && Array(scalars[0..<3]) == fence", "Array(scalars[0..<3]) == fence", "short text cannot slice out of range (fence start)"),
    (J, "        guard !containsFence(content) else { return nil }\n", "", "second fenced block refused"),
    (J, "guard scalars.count >= 6, startsWithFence(scalars),", "guard startsWithFence(scalars),", "short fence cannot slice out of range"),
    (J, "        guard scalars.count >= 3 else { return false }\n", "", "short text cannot form an empty range (fence search)"),
    (J, "where scalars[start] == \"`\" && scalars[start + 1] == \"`\" && scalars[start + 2] == \"`\"", "where scalars[start] == \"`\" && scalars[start + 2] == \"`\"", "fence search needs three backticks"),
    (R, "charged = Saturating.add(charged, cost)", "charged = cost", "charges accumulate across attempts"),
    (R, "elapsedMilliseconds: elapsed(since: attemptStart)", "elapsedMilliseconds: elapsed(since: start)", "per-attempt elapsed time"),
    (R, "        if Task.isCancelled {\n            await telemetry?.record(report(), manifests: manifests)\n            throw CancellationError()\n        }\n        let failure", "        if Task.isCancelled {\n            throw CancellationError()\n        }\n        let failure", "cancelled route recorded before the fallback check throws"),
    (J, "scalars.count >= 3 && Array(scalars[0..<3]) == fence", "scalars.count > 3 && Array(scalars[0..<3]) == fence", "fence start length boundary"),
    (J, "guard scalars.count >= 3 else { return false }", "guard scalars.count > 3 else { return false }", "fence search length boundary"),
    (J, "        } else if containsFence(body) {", "        } else if false {", "fence after leading prose refused"),
    (J, "                if scalar == \"{\" {\n                    depth = 1", "                if scalar == \"(\" {\n                    depth = 1", "objects start at an opening brace"),
    (J, "                depth -= 1\n", "", "closing brace lowers the depth"),
    (J, "            if inString {\n", "            if false {\n", "string contents are skipped"),
    (J, "            if depth == 0 {\n                if scalar == \"[\"", "            if depth == 1 {\n                if scalar == \"[\"", "top-level scan starts at depth 0"),
    (J, "where scalars[start] == \"`\" && scalars[start + 1]", "where scalars[start] == \"x\" && scalars[start + 1]", "fence search first backtick"),
    (J, "&& scalars[start + 2] == \"`\"", "&& scalars[start + 2] == \"x\"", "fence search third backtick"),
    (J, "while start < end, isSpace", "while start <= end, isSpace", "leading trim bound"),
    (J, "while end > start, isSpace", "while end >= start, isSpace", "trailing trim bound"),
    (J, "        if startsWithFence(body) {\n", "        if false {\n", "a fence at the start is stripped"),
    (R, "|| manifest.schemaGuarantee == .enforced else {", "|| manifest.schemaGuarantee != .enforced else {", "enforced providers kept"),
    (R, "guard !policy.requiresEnforcedSchema ||", "guard policy.requiresEnforcedSchema ||", "enforcement only when required"),
    (R, "            return (.undecodable, usage, nil)\n", "            return (.refused, usage, nil)\n", "undecodable recorded"),
    (T, "?? ProviderStats(provider: attempt.provider)", "?? ProviderStats(provider: \"x\")", "new provider entry named"),
    (T, "entry.wastedTokens = Saturating.add(entry.wastedTokens, attempt.usage.total)", "entry.wastedTokens = attempt.usage.total", "wasted tokens accumulate"),
    (T, "entry.wastedMicroUSD = Saturating.add(entry.wastedMicroUSD, Self.price(attempt.usage, manifest))", "entry.wastedMicroUSD = Self.price(attempt.usage, manifest)", "wasted price accumulates"),
    (O, "if case .usable = self { return true }", "if case .usable = self { return false }", "usable is usable"),
    (P, "{ lhs.rawValue < rhs.rawValue }", "{ lhs.rawValue > rhs.rawValue }", "provider ids sort ascending"),
    (V, "        self.init(input: try container.decode(Int64.self, forKey: .input),\n                  output: try container.decode(Int64.self, forKey: .output))", "        self.input = try container.decode(Int64.self, forKey: .input)\n        self.output = try container.decode(Int64.self, forKey: .output)", "decoded usage clamped"),
    (R, "let reason: SkipReason = mode == .strict", "let reason: SkipReason = true", "relaxed retry over budget reported as a retry"),
]


def check_patterns() -> bool:
    ok = True
    for index, (path, original, _, what) in enumerate(MUTANTS, 1):
        hits = pathlib.Path(path).read_text().count(original)
        if hits != 1:
            print(f"BAD {index} ({what}): pattern occurs {hits} times in {path}")
            ok = False
    return ok


def run_tests(timeout: int, show_failures: bool = False) -> str:
    """Returns "build-fail", "timeout", "failed" (a test failed) or "passed"."""
    try:
        build = subprocess.run(["swift", "build", "--build-tests"], capture_output=True, text=True, timeout=timeout)
        if build.returncode != 0:
            if show_failures:
                print(build.stdout[-3000:] + build.stderr[-3000:])
            return "build-fail"
        result = subprocess.run(["swift", "test", "--skip-build"], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "timeout"
    if result.returncode != 0 and show_failures:
        print("\n".join(line for line in (result.stdout + result.stderr).splitlines() if "error:" in line or "failed" in line))
    return "passed" if result.returncode == 0 else "failed"


def main() -> int:
    commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True).stdout.strip()
    print(f"commit: {commit}", flush=True)
    print("command: python3 scripts/mutation-test.py", flush=True)
    print(subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()[0], flush=True)
    if dirty:
        print("the working tree has changes; run this in a clean clone of a commit")
        return 1
    if not check_patterns():
        return 1
    print(f"{len(MUTANTS)} patterns each occur exactly once", flush=True)
    if run_tests(600, show_failures=True) != "passed":
        print("the unmutated suite does not pass; stopping")
        return 1
    killed, survived, timed_out, build_failed = 0, [], [], []
    start = time.time()
    for index, (path, original, mutant, what) in enumerate(MUTANTS, 1):
        file = pathlib.Path(path)
        source = file.read_text()
        file.write_text(source.replace(original, mutant, 1))
        try:
            outcome = run_tests(300)
        finally:
            file.write_text(source)
        if outcome == "failed":
            killed += 1
            print(f"killed   {index:2} {what}", flush=True)
        elif outcome == "build-fail":
            build_failed.append(what)
            print(f"BUILD-FAIL {index:2} {what}", flush=True)
        elif outcome == "timeout":
            timed_out.append(what)
            print(f"TIMEOUT  {index:2} {what}", flush=True)
        else:
            survived.append(what)
            print(f"SURVIVED {index:2} {what}", flush=True)
    print(f"{killed} of {len(MUTANTS)} killed; {len(survived)} survived; {len(timed_out)} timed out; "
          f"{len(build_failed)} failed to build; {time.time() - start:.0f} s")
    return 0 if not survived and not timed_out and not build_failed else 1


if __name__ == "__main__":
    sys.exit(main())
