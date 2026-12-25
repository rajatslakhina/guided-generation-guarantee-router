/// A change the router made to get a usable value. Repairs only remove text around the JSON or
/// ask again with a looser schema; none of them adds a key, a value or a closing bracket.
public enum RepairKind: String, Sendable, Equatable, Codable {
    /// The JSON was wrapped in a Markdown code fence (three backticks, optionally `json`).
    case strippedCodeFence
    /// The JSON was the only top-level object in surrounding prose.
    case extractedFromProse
    /// The strict schema failed and the value came from a retry with the relaxed schema.
    case relaxedSchema
}

/// Deterministic, conservative text repair before decoding.
///
/// It returns `nil` instead of guessing: for text with no JSON object, more than one top-level
/// object, any unclosed object, a square bracket outside the object (a top-level array is not
/// unwrapped), a code fence that is opened and never closed, more than one fenced block, or any
/// fence that does not start the text (after leading prose). Completing truncated JSON would
/// mean inventing structure, so it is never attempted. Line endings may be LF or CRLF.
public enum JSONRepair {
    public static func repair(_ text: String) -> (json: String, repairs: [RepairKind])? {
        var repairs: [RepairKind] = []
        var body = trimmed(Array(text.unicodeScalars))
        if startsWithFence(body) {
            guard let inner = stripFence(body) else { return nil }
            body = trimmed(inner)
            repairs.append(.strippedCodeFence)
        } else if containsFence(body) {
            // A fence after leading prose: unclosed, another language or several blocks look the
            // same from here, so refuse rather than guess.
            return nil
        }
        guard let objects = topLevelObjects(in: body), objects.count == 1, let only = objects.first else {
            return nil
        }
        if only.count != body.count {
            repairs.append(.extractedFromProse)
        }
        guard !repairs.isEmpty else { return nil }
        return (String(String.UnicodeScalarView(only)), repairs)
    }

    static func trimmed(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var start = 0
        var end = scalars.count
        while start < end, isSpace(scalars[start]) { start += 1 }
        while end > start, isSpace(scalars[end - 1]) { end -= 1 }
        return Array(scalars[start..<end])
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
    }

    static let fence: [Unicode.Scalar] = ["`", "`", "`"]

    static func startsWithFence(_ scalars: [Unicode.Scalar]) -> Bool {
        scalars.count >= 3 && Array(scalars[0..<3]) == fence
    }

    /// The text between an opening fence line (language none, `json` or `JSON`, LF or CRLF) and a
    /// closing fence at the very end, or `nil` if `scalars` is not exactly one such block (no
    /// other three-backtick run inside it).
    static func stripFence(_ scalars: [Unicode.Scalar]) -> [Unicode.Scalar]? {
        guard scalars.count >= 6, startsWithFence(scalars),
              Array(scalars[(scalars.count - 3)...]) == fence else { return nil }
        let inner = Array(scalars[3..<(scalars.count - 3)])
        guard let newline = inner.firstIndex(of: "\n") else { return nil }
        var info = inner[0..<newline]
        if info.last == "\r" { info = info.dropLast() }
        let language = String(String.UnicodeScalarView(info))
        guard language.isEmpty || language == "json" || language == "JSON" else { return nil }
        let content = Array(inner[(newline + 1)...])
        guard !containsFence(content) else { return nil }
        return content
    }

    /// Whether three backticks appear anywhere in `scalars` (a second fenced block).
    static func containsFence(_ scalars: [Unicode.Scalar]) -> Bool {
        guard scalars.count >= 3 else { return false }
        for start in 0...(scalars.count - 3) where scalars[start] == "`" && scalars[start + 1] == "`" && scalars[start + 2] == "`" {
            return true
        }
        return false
    }

    /// Every balanced top-level `{...}` in `scalars`, scanning strings and escapes so a brace
    /// inside a string value does not count. `nil` (refuse) if an object is still open at the end
    /// or a square bracket appears outside every object.
    static func topLevelObjects(in scalars: [Unicode.Scalar]) -> [[Unicode.Scalar]]? {
        var objects: [[Unicode.Scalar]] = []
        var current: [Unicode.Scalar] = []
        var depth = 0
        var inString = false
        var escaped = false
        for scalar in scalars {
            if depth == 0 {
                if scalar == "[" || scalar == "]" { return nil }
                if scalar == "{" {
                    depth = 1
                    current = ["{"]
                }
                continue
            }
            current.append(scalar)
            if inString {
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                } else if scalar == "\"" {
                    inString = false
                }
                continue
            }
            switch scalar {
            case "\"": inString = true
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    objects.append(current)
                    current = []
                }
            default: break
            }
        }
        return depth == 0 ? objects : nil
    }
}
