import XCTest
@testable import Strand

/// Pins the Coach model-pricing labels and the OpenAI modern-params heuristic. Twin of Android
/// `AiModelPricingTest` / `OpenAiModernParamsTest`. Pure — no network.
final class AIModelPricingTests: XCTestCase {

    func testDisplayLabelIncludesPriceForCuratedOpenAI() {
        XCTAssertEqual(AIModelPricing.displayLabel(for: "gpt-5-nano"), "gpt-5-nano · $0.05 / $0.40")
        XCTAssertEqual(AIModelPricing.displayLabel(for: "gpt-6-luna"), "gpt-6-luna · $0.10 / $0.50")
        XCTAssertEqual(AIModelPricing.displayLabel(for: "gpt-6.2-sol"), "gpt-6.2-sol · $2.00 / $10.00")
    }

    func testDisplayLabelFallsBackToBareIdWhenUnknown() {
        XCTAssertEqual(AIModelPricing.displayLabel(for: "my-local-llama"), "my-local-llama")
    }

    func testAnthropicAndGeminiCuratedRowsArePriced() {
        XCTAssertEqual(AIModelPricing.displayLabel(for: "claude-sonnet-5-5"),
                       "claude-sonnet-5-5 · $2.00 / $10.00")
        XCTAssertEqual(AIModelPricing.displayLabel(for: "gemini-flash-latest"),
                       "gemini-flash-latest · $0.30 / $2.50")
    }

    func testEveryCuratedModelHasAPriceRow() {
        for provider in AIProvider.allCases where provider != .custom {
            for id in provider.modelOptions {
                XCTAssertNotNil(AIModelPricing.rate(for: id),
                                "Missing AIModelPricing row for \(provider.displayName) id \(id)")
            }
        }
    }
}

final class OpenAIModernParamsTests: XCTestCase {

    func testGpt5AndGpt6FamilyAndOSeriesRequireModernParams() {
        for id in ["gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-6-luna", "gpt-6.2-sol", "gpt-6.2-astra",
                   "o3", "o4-mini", "o1-preview"] {
            XCTAssertTrue(openAIRequiresModernParams(id), id)
        }
    }

    func testClassicGpt4FamilyKeepsLegacyParams() {
        for id in ["gpt-4o", "gpt-4o-mini", "llama3.1:8b"] {
            XCTAssertFalse(openAIRequiresModernParams(id), id)
        }
    }

    func testRetryHeuristicMatchesProviderErrorCopy() {
        let detail = "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead."
        XCTAssertTrue(openAIShouldRetryModernParams(detail))
        XCTAssertFalse(openAIShouldRetryModernParams("model not found"))
    }
}
