package com.noop.ai

import java.util.Locale
import kotlin.math.floor

/**
 * Curated list-price table for Coach model pickers. USD per 1M tokens (input / output), standard
 * tier. Twin of Swift `AIModelPricing`. Kept beside the curated model ids so a catalogue bump and a
 * price bump land together; live `/models` ids without a row still show as the bare id.
 *
 * These are provider list prices, not a live quote — the picker footnote says so. Prefer silence
 * over a guessed number when an id is unknown.
 */
object AiModelPricing {
    data class Rate(val inputPerMillion: Double, val outputPerMillion: Double) {
        /** Compact picker label, e.g. `"$0.25 / $2.00"`. */
        val label: String
            get() = "${format(inputPerMillion)} / ${format(outputPerMillion)}"

        private fun format(dollars: Double): String {
            if (dollars == 0.0) return "$0"
            if (dollars >= 1.0 || dollars == floor(dollars)) {
                return "$" + "%.2f".format(Locale.US, dollars)
            }
            val s = "$" + "%.3f".format(Locale.US, dollars)
            return if (s.endsWith("0")) s.dropLast(1) else s
        }
    }

    /** Rate for a known curated id, or null when we have no published figure. */
    fun rate(model: String): Rate? = rates[model]

    /** Picker row text: `"gpt-5-mini · $0.25 / $2.00"` when priced, otherwise the bare id. */
    fun displayLabel(model: String): String {
        val rate = rate(model) ?: return model
        return "$model · ${rate.label}"
    }

    /** Footnote under the model picker. Twin of Swift `AIModelPricing.footnote`. */
    const val FOOTNOTE =
        "USD per 1M tokens (input / output). Provider list prices — confirm on their site."

    /**
     * Standard-tier list prices. Keys must match curated [AiProvider.models] ids (and the Gemini
     * `-latest` aliases). Pro / batch / flex tiers are omitted — Coach only needs the everyday rate
     * a user sees when comparing models.
     */
    private val rates: Map<String, Rate> = mapOf(
        // OpenAI — curated recent + cheap first (platform.openai.com/docs/pricing, Dec 2026).
        "gpt-5-nano" to Rate(0.05, 0.40),
        "gpt-6-luna" to Rate(0.10, 0.50),
        "gpt-4o-mini" to Rate(0.15, 0.60),
        "gpt-5.6-luna" to Rate(0.20, 1.20),
        "gpt-5.4-nano" to Rate(0.20, 1.25),
        "gpt-5-mini" to Rate(0.25, 2.00),
        "gpt-5.4-mini" to Rate(0.75, 4.50),
        "gpt-6.1-terra" to Rate(1.00, 5.00),
        "gpt-6.2-sol" to Rate(2.00, 10.00),
        "gpt-6.2-astra" to Rate(8.00, 40.00),
        // Still priced when a saved / refreshed id lands outside the curated shortlist.
        "gpt-5.4" to Rate(2.50, 15.00),
        "gpt-5.2" to Rate(1.75, 14.00),
        "gpt-5.1" to Rate(1.25, 10.00),
        "gpt-5" to Rate(1.25, 10.00),
        "gpt-4o" to Rate(2.50, 10.00),
        "o3" to Rate(2.00, 8.00),
        "o4-mini" to Rate(1.10, 4.40),

        // Anthropic
        "claude-opus-5-5" to Rate(4.00, 20.00),
        "claude-sonnet-5-5" to Rate(2.00, 10.00),
        "claude-haiku-5-5" to Rate(0.10, 0.50),
        "claude-opus-4-8" to Rate(5.00, 25.00),
        "claude-sonnet-4-6" to Rate(3.00, 15.00),
        "claude-haiku-4-5-20251001" to Rate(1.00, 5.00),

        // Gemini — prices for the current stable tier each `-latest` alias resolves to.
        "gemini-pro-latest" to Rate(1.25, 10.00),
        "gemini-flash-latest" to Rate(0.30, 2.50),
        "gemini-flash-lite-latest" to Rate(0.10, 0.40),
    )
}
