import Foundation

/// Curated list-price table for Coach model pickers. USD per 1M tokens (input / output), standard
/// tier. Twin of Android `AiModelPricing`. Kept beside the curated model ids so a catalogue bump
/// and a price bump land together; live `/models` ids without a row still show as the bare id.
///
/// These are provider list prices, not a live quote — the picker footnote says so. Prefer silence
/// over a guessed number when an id is unknown.
enum AIModelPricing {
    struct Rate: Equatable {
        let inputPerMillion: Double
        let outputPerMillion: Double

        /// Compact picker label, e.g. `"$0.25 / $2.00"`.
        var label: String {
            "\(Self.format(inputPerMillion)) / \(Self.format(outputPerMillion))"
        }

        private static func format(_ dollars: Double) -> String {
            if dollars == 0 { return "$0" }
            if dollars >= 1 || dollars == floor(dollars) {
                return String(format: "$%.2f", dollars)
            }
            // Sub-dollar rates: keep meaningful digits without trailing noise ($0.05, $0.075).
            let s = String(format: "$%.3f", dollars)
            if s.hasSuffix("0") { return String(s.dropLast()) }
            return s
        }
    }

    /// Rate for a known curated id, or nil when we have no published figure.
    static func rate(for model: String) -> Rate? {
        rates[model]
    }

    /// Picker row text: `"gpt-5-mini · $0.25 / $2.00"` when priced, otherwise the bare id.
    static func displayLabel(for model: String) -> String {
        guard let rate = rate(for: model) else { return model }
        return "\(model) · \(rate.label)"
    }

    /// Footnote under the model picker. Twin of Android `AiModelPricing.FOOTNOTE`.
    static let footnote = "USD per 1M tokens (input / output). Provider list prices — confirm on their site."

    // MARK: - Table

    /// Standard-tier list prices. Keys must match curated `AIProvider.modelOptions` ids (and the
    /// Gemini `-latest` aliases). Pro / batch / flex tiers are omitted — Coach only needs the
    /// everyday rate a user sees when comparing models.
    private static let rates: [String: Rate] = [
        // OpenAI — curated recent + cheap first (platform.openai.com/docs/pricing, Dec 2026).
        "gpt-5-nano": .init(inputPerMillion: 0.05, outputPerMillion: 0.40),
        "gpt-6-luna": .init(inputPerMillion: 0.10, outputPerMillion: 0.50),
        "gpt-4o-mini": .init(inputPerMillion: 0.15, outputPerMillion: 0.60),
        "gpt-5.6-luna": .init(inputPerMillion: 0.20, outputPerMillion: 1.20),
        "gpt-5.4-nano": .init(inputPerMillion: 0.20, outputPerMillion: 1.25),
        "gpt-5-mini": .init(inputPerMillion: 0.25, outputPerMillion: 2.00),
        "gpt-5.4-mini": .init(inputPerMillion: 0.75, outputPerMillion: 4.50),
        "gpt-6.1-terra": .init(inputPerMillion: 1.00, outputPerMillion: 5.00),
        "gpt-6.2-sol": .init(inputPerMillion: 2.00, outputPerMillion: 10.00),
        "gpt-6.2-astra": .init(inputPerMillion: 8.00, outputPerMillion: 40.00),
        // Still priced when a saved / refreshed id lands outside the curated shortlist.
        "gpt-5.4": .init(inputPerMillion: 2.50, outputPerMillion: 15.00),
        "gpt-5.2": .init(inputPerMillion: 1.75, outputPerMillion: 14.00),
        "gpt-5.1": .init(inputPerMillion: 1.25, outputPerMillion: 10.00),
        "gpt-5": .init(inputPerMillion: 1.25, outputPerMillion: 10.00),
        "gpt-4o": .init(inputPerMillion: 2.50, outputPerMillion: 10.00),
        "o3": .init(inputPerMillion: 2.00, outputPerMillion: 8.00),
        "o4-mini": .init(inputPerMillion: 1.10, outputPerMillion: 4.40),

        // Anthropic
        "claude-opus-5-5": .init(inputPerMillion: 4.00, outputPerMillion: 20.00),
        "claude-sonnet-5-5": .init(inputPerMillion: 2.00, outputPerMillion: 10.00),
        "claude-haiku-5-5": .init(inputPerMillion: 0.10, outputPerMillion: 0.50),
        "claude-opus-4-8": .init(inputPerMillion: 5.00, outputPerMillion: 25.00),
        "claude-sonnet-4-6": .init(inputPerMillion: 3.00, outputPerMillion: 15.00),
        "claude-haiku-4-5-20251001": .init(inputPerMillion: 1.00, outputPerMillion: 5.00),

        // Gemini — prices for the current stable tier each `-latest` alias resolves to.
        "gemini-pro-latest": .init(inputPerMillion: 1.25, outputPerMillion: 10.00),
        "gemini-flash-latest": .init(inputPerMillion: 0.30, outputPerMillion: 2.50),
        "gemini-flash-lite-latest": .init(inputPerMillion: 0.10, outputPerMillion: 0.40),
    ]
}

/// True for OpenAI chat models that reject `temperature` / `max_tokens` and require
/// `max_completion_tokens` instead (GPT-5+ family and the o-series reasoning models). Twin of
/// Android `AiCoach.requiresOpenAiModernParams`. Used to pick the right request shape up front so
/// streaming does not burn a failed round-trip; the 400-retry path still covers unknown ids.
func openAIRequiresModernParams(_ model: String) -> Bool {
    let m = model.lowercased()
    if m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4") || m.hasPrefix("o5") {
        return true
    }
    // gpt-5, gpt-5-mini, gpt-5.1, gpt-5.2-pro, …
    if m.hasPrefix("gpt-5") || m.hasPrefix("gpt-6") {
        return true
    }
    return false
}

/// True when a provider 400 body is asking for the modern OpenAI param shape. Twin of Android
/// `AiCoach.shouldRetryOpenAiModernParams`.
func openAIShouldRetryModernParams(_ detail: String) -> Bool {
    let d = detail.lowercased()
    return d.contains("max_completion_tokens")
        || d.contains("max_tokens")
        || d.contains("temperature")
        || d.contains("unsupported")
}
