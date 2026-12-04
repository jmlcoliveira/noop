package com.noop.ai

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pins the Coach model-pricing labels and the OpenAI modern-params heuristic. Twin of Swift
 * `AIModelPricingTests` / `OpenAIModernParamsTests`. Pure — no network.
 */
class AiModelPricingTest {

    @Test
    fun `display label includes price for curated OpenAI`() {
        assertEquals("gpt-5-nano · $0.05 / $0.40", AiModelPricing.displayLabel("gpt-5-nano"))
        assertEquals("gpt-6-luna · $0.10 / $0.50", AiModelPricing.displayLabel("gpt-6-luna"))
        assertEquals("gpt-6.2-sol · $2.00 / $10.00", AiModelPricing.displayLabel("gpt-6.2-sol"))
    }

    @Test
    fun `display label falls back to bare id when unknown`() {
        assertEquals("my-local-llama", AiModelPricing.displayLabel("my-local-llama"))
    }

    @Test
    fun `anthropic and gemini curated rows are priced`() {
        assertEquals(
            "claude-sonnet-5-5 · $2.00 / $10.00",
            AiModelPricing.displayLabel("claude-sonnet-5-5"),
        )
        assertEquals(
            "gemini-flash-latest · $0.30 / $2.50",
            AiModelPricing.displayLabel("gemini-flash-latest"),
        )
    }

    @Test
    fun `every curated model has a price row`() {
        for (provider in AiProvider.entries) {
            if (provider == AiProvider.CUSTOM) continue
            for (id in provider.models) {
                assertNotNull("Missing AiModelPricing row for ${provider.displayName} id $id", AiModelPricing.rate(id))
            }
        }
    }
}

class OpenAiModernParamsTest {

    @Test
    fun `gpt-5 and gpt-6 family and o-series require modern params`() {
        for (id in listOf(
            "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-6-luna", "gpt-6.2-sol", "gpt-6.2-astra",
            "o3", "o4-mini", "o1-preview",
        )) {
            assertTrue(id, AiCoach.requiresOpenAiModernParams(id))
        }
    }

    @Test
    fun `classic gpt-4 family keeps legacy params`() {
        for (id in listOf("gpt-4o", "gpt-4o-mini", "llama3.1:8b")) {
            assertFalse(id, AiCoach.requiresOpenAiModernParams(id))
        }
    }
}
