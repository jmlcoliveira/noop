package com.noop.ai

/**
 * AI Coach providers. The user brings their own API key for one of these and the app
 * sends a compact text summary of their metrics + their question to the chosen provider.
 *
 * Provider names are the only branding shown — there is no app-author / model-vendor
 * branding beyond the provider name the user picks.
 *
 * Wire formats are encoded in [AiCoach]; this enum only carries the display name, the
 * default model, the curated list of selectable models, the chat HTTPS endpoint, and the
 * models-list endpoint used to fetch the provider's live catalogue.
 *
 * The [models] list is a sensible, curated starting point — the user can also fetch the
 * provider's live list (merged in at runtime) or type any model id via "Custom…", so the
 * app never has to ship an exhaustive or up-to-date catalogue.
 */
enum class AiProvider(
    val displayName: String,
    val defaultModel: String,
    val models: List<String>,
    val endpoint: String,
    val modelsEndpoint: String,
) {
    OPENAI(
        displayName = "OpenAI",
        defaultModel = "gpt-6-luna",
        // Pinned ids, not aliases: OpenAI has no stable per-tier "-latest" alias the way Gemini does
        // (#400), so this list is bumped by hand. The live /models refresh stays the authority for
        // anything released after this.
        //
        // Curated for "recent + cheap first". OpenAI's own guidance (Dec 2026): start cost-sensitive
        // work on GPT-6 Luna; GPT-5 nano remains the absolute cheapest still-listed id.
        // [AiCoach.requiresOpenAiModernParams] picks `max_completion_tokens` up front for GPT-5+ /
        // GPT-6 / o-series. Prices live in [AiModelPricing]. Twin of Swift `AIProvider.modelOptions`.
        models = listOf(
            "gpt-5-nano",       // cheapest listed ($0.05 / $0.40)
            "gpt-6-luna",       // newest efficient default ($0.10 / $0.50)
            "gpt-4o-mini",      // still cheap classic ($0.15 / $0.60)
            "gpt-5.6-luna",     // recent cheap tier ($0.20 / $1.20)
            "gpt-5.4-nano",     // recent nano ($0.20 / $1.25)
            "gpt-5-mini",       // ($0.25 / $2.00)
            "gpt-5.4-mini",     // ($0.75 / $4.50)
            "gpt-6.1-terra",    // recent mid ($1 / $5)
            "gpt-6.2-sol",      // recent everyday ($2 / $10)
            "gpt-6.2-astra",    // recent flagship ($8 / $40)
        ),
        endpoint = "https://api.openai.com/v1/chat/completions",
        modelsEndpoint = "https://api.openai.com/v1/models",
    ),
    ANTHROPIC(
        displayName = "Anthropic",
        defaultModel = "claude-sonnet-5-5",
        models = listOf(
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "claude-haiku-5-5",
            "claude-opus-4-8",
            "claude-sonnet-4-6",
            "claude-haiku-4-5-20251001",
        ),
        endpoint = "https://api.anthropic.com/v1/messages",
        modelsEndpoint = "https://api.anthropic.com/v1/models",
    ),

    /**
     * Google Gemini (BYO key). NATIVE Google format — the byte-for-byte twin of the Swift
     * `GeminiClient` (`Strand/AI/Providers/Gemini.swift`): `x-goog-api-key` auth, a `system_instruction`
     * + `contents`/`parts` body, and `candidates[].content.parts[].text` replies. [endpoint] is the base
     * models URL; the per-call `/<model>:generateContent` suffix is appended in [AiCoach.callGemini]
     * (kept literal so the `:` is never percent-encoded).
     *
     * VERSION-CHURN-FREE (#400): the default + curated list use Google's stable `-latest` ALIASES, which
     * always resolve to the current stable model in each tier — so Gemini's rapid releases (2.5 → 3.x → …)
     * never need a code bump here. The dropdown itself is already version-agnostic: [AiCoach.fetchModels]
     * queries the live `/models` catalogue and [AiCoach.parseGeminiModels] keeps EVERY `gemini*` id, so a
     * user with a key sees whatever concrete versions Google currently serves and can pin one. Same list +
     * default as the Swift enum.
     */
    GEMINI(
        displayName = "Google Gemini",
        defaultModel = "gemini-flash-latest",
        models = listOf(
            "gemini-pro-latest",
            "gemini-flash-latest",
            "gemini-flash-lite-latest",
        ),
        endpoint = "https://generativelanguage.googleapis.com/v1beta/models",
        modelsEndpoint = "https://generativelanguage.googleapis.com/v1beta/models",
    ),

    /**
     * A generic OpenAI-compatible server the user points at — typically a LOCAL LLM such as
     * Ollama, LM Studio or llama.cpp (`http://localhost:11434/v1`), or any self-hosted gateway.
     * The endpoints here are placeholders: the real chat/models URLs are built at call time from
     * the user-set base URL (see [AiCoach] / [AiKeyStore.readCustomBaseUrl]). The API key is
     * optional — local servers usually need none.
     */
    CUSTOM(
        displayName = "Custom (OpenAI-compatible)",
        defaultModel = "",
        models = emptyList(),
        endpoint = "",
        modelsEndpoint = "",
    );

    companion object {
        /** Resolve a provider by its persisted [name], falling back to [OPENAI]. */
        fun fromName(name: String?): AiProvider =
            entries.firstOrNull { it.name == name } ?: OPENAI
    }
}

enum class CustomAiAuthHeader(val displayName: String) {
    BEARER("Bearer"),
    X_API_KEY("x-api-key");

    companion object {
        fun fromName(name: String?): CustomAiAuthHeader =
            entries.firstOrNull { it.name == name } ?: BEARER
    }
}
