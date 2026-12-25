/// A stable name for one model provider ("on-device", "claude-sonnet-5-6", ...).
public struct ProviderID: Hashable, Sendable, Codable, Comparable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public var description: String { rawValue }
    public static func < (lhs: ProviderID, rhs: ProviderID) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What a provider promises about schema-constrained output.
public enum SchemaGuarantee: String, Sendable, Codable, Equatable {
    /// The provider constrains decoding to the schema (Apple's on-device model with `@Generable`
    /// types, which Apple says gives "strong guarantees that the response is in a format you
    /// expect"). The router still decodes and validates the response; it only uses this to decide
    /// which providers a feature that requires enforcement may use.
    case enforced
    /// The provider tries to match the schema but can, in rare cases, finish without doing so
    /// (Claude Opus 5.6 and Sonnet 5.6: HTTP 200 with `stop_reason: schema_enforcement_failed`).
    case bestEffort
}

/// Where an adapter declares that the prompt and the response go. The router cannot check it.
public enum PrivacyClass: String, Sendable, Codable, CaseIterable {
    /// Inference on this device; nothing leaves it.
    case onDevice
    /// A cloud the platform vendor operates for the user (Apple's Private Cloud Compute).
    case privateCloud
    /// A third party's API (the Claude API, Amazon Bedrock).
    case thirdPartyCloud
}

/// The capabilities one provider declares. Checked once, when the router is built.
///
/// Token counts and prices are `Int64`, so the arithmetic is the same on 32-bit and 64-bit
/// platforms. Prices are in millionths of a US dollar per million tokens (a $3.00 per million
/// token price is `3_000_000`).
public struct ProviderManifest: Sendable, Codable, Equatable {
    public var id: ProviderID
    public var schemaGuarantee: SchemaGuarantee
    public var privacy: PrivacyClass
    public var contextTokens: Int64
    public var maxOutputTokens: Int64
    public var inputMicroUSDPerMillionTokens: Int64
    public var outputMicroUSDPerMillionTokens: Int64

    public init(
        id: ProviderID,
        schemaGuarantee: SchemaGuarantee,
        privacy: PrivacyClass,
        contextTokens: Int64,
        maxOutputTokens: Int64,
        inputMicroUSDPerMillionTokens: Int64 = 0,
        outputMicroUSDPerMillionTokens: Int64 = 0
    ) {
        self.id = id
        self.schemaGuarantee = schemaGuarantee
        self.privacy = privacy
        self.contextTokens = contextTokens
        self.maxOutputTokens = maxOutputTokens
        self.inputMicroUSDPerMillionTokens = inputMicroUSDPerMillionTokens
        self.outputMicroUSDPerMillionTokens = outputMicroUSDPerMillionTokens
    }
}

/// One thing wrong with the set of manifests handed to the router.
public enum ManifestProblem: Sendable, Equatable {
    case noProviders
    case emptyID
    case duplicateID(ProviderID)
    case nonPositiveContext(ProviderID)
    case nonPositiveMaxOutput(ProviderID)
    case maxOutputExceedsContext(ProviderID)
    case negativePrice(ProviderID)
}

/// Thrown by `GuidedRouter.init` when any manifest is invalid. The router fails closed: an app
/// with a bad manifest gets no router at all, instead of one that routes on wrong capabilities.
public struct ManifestError: Error, Sendable, Equatable {
    public let problems: [ManifestProblem]

    public init(problems: [ManifestProblem]) { self.problems = problems }
}

public enum ManifestCheck {
    /// Every problem in `manifests`, in input order. Empty means valid.
    public static func problems(in manifests: [ProviderManifest]) -> [ManifestProblem] {
        guard !manifests.isEmpty else { return [.noProviders] }
        var problems: [ManifestProblem] = []
        var seen: Set<ProviderID> = []
        for manifest in manifests {
            let id = manifest.id
            if id.rawValue.isEmpty { problems.append(.emptyID) }
            if !seen.insert(id).inserted { problems.append(.duplicateID(id)) }
            if manifest.contextTokens <= 0 { problems.append(.nonPositiveContext(id)) }
            if manifest.maxOutputTokens <= 0 { problems.append(.nonPositiveMaxOutput(id)) }
            if manifest.maxOutputTokens > manifest.contextTokens { problems.append(.maxOutputExceedsContext(id)) }
            if manifest.inputMicroUSDPerMillionTokens < 0 || manifest.outputMicroUSDPerMillionTokens < 0 {
                problems.append(.negativePrice(id))
            }
        }
        return problems
    }
}
