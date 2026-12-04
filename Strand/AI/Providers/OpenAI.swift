import Foundation
import StrandAnalytics

struct OpenAIClient: AIProviderClient {

    func send(
        key: String,
        model: String,
        systemPrompt: String,
        messages: [(role: ChatMessage.Role, content: String)],
        session: URLSession
    ) async throws -> String {
        var wire: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        for m in messages { wire.append(["role": m.role.rawValue, "content": m.content]) }

        // Prefer modern params for GPT-5+ / o-series (they reject temperature + max_tokens). For
        // everything else, try the classic shape first and retry on a 400 that names those params.
        let preferModern = openAIRequiresModernParams(model)
        do {
            return try await chat(key: key, model: model, wire: wire, modernParams: preferModern, session: session)
        } catch let AICoachError.server(code, detail) where code == 400 && !preferModern {
            if openAIShouldRetryModernParams(detail) {
                return try await chat(key: key, model: model, wire: wire, modernParams: true, session: session)
            }
            throw AICoachError.server(code, detail)
        }
    }

    /// K1: Stream via `stream: true`. Same body selection as `send` (modern params for GPT-5+ /
    /// o-series; classic otherwise with a 400 → modern retry). SSE parsing via `SseDeltas.openAiDelta`.
    /// Byte-parity pin in `SseDeltasTests.openAiReassembleMatchesFullReply`.
    func stream(
        key: String,
        model: String,
        systemPrompt: String,
        messages: [(role: ChatMessage.Role, content: String)],
        session: URLSession,
        onDelta: (String) -> Void
    ) async throws {
        var wire: [[String: Any]] = [["role": "system", "content": systemPrompt]]
        for m in messages { wire.append(["role": m.role.rawValue, "content": m.content]) }

        let preferModern = openAIRequiresModernParams(model)
        do {
            try await streamChat(key: key, model: model, wire: wire, modernParams: preferModern,
                                 session: session, onDelta: onDelta)
        } catch let AICoachError.server(code, detail) where code == 400 && !preferModern {
            if openAIShouldRetryModernParams(detail) {
                try await streamChat(key: key, model: model, wire: wire, modernParams: true,
                                     session: session, onDelta: onDelta)
                return
            }
            throw AICoachError.server(code, detail)
        }
    }

    func fetchModels(key: String, session: URLSession) async throws -> [String] {
        var req = URLRequest(url: AIProvider.openAI.modelsEndpoint)
        req.httpMethod = "GET"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        return parseModels(try await performRequest(req, session: session))
    }

    /// Pure: unwrap the `/models` body into chat-capable ids (gpt*/o*). No network — unit-tested.
    func parseModels(_ json: [String: Any]) -> [String] {
        guard let list = json["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty else { return nil }
            return (id.hasPrefix("gpt") || id.hasPrefix("o")) ? id : nil
        }
    }

    // MARK: Private

    /// `modernParams`: use `max_completion_tokens`, drop `temperature` — required by reasoning models.
    private func chat(
        key: String,
        model: String,
        wire: [[String: Any]],
        modernParams: Bool,
        session: URLSession
    ) async throws -> String {
        let body = chatBody(model: model, wire: wire, modernParams: modernParams, stream: false)
        var req = URLRequest(url: AIProvider.openAI.endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let json = try await performRequest(req, session: session)
        guard let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = (message["content"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else {
            throw emptyReplyError(json)   // #1074: surface the provider's real error if the 200 body has one
        }
        return content
    }

    private func streamChat(
        key: String,
        model: String,
        wire: [[String: Any]],
        modernParams: Bool,
        session: URLSession,
        onDelta: (String) -> Void
    ) async throws {
        let body = chatBody(model: model, wire: wire, modernParams: modernParams, stream: true)
        var req = URLRequest(url: AIProvider.openAI.endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        try await performStreamingRequest(req, session: session) { payload in
            if let delta = SseDeltas.openAiDelta(payload) {
                onDelta(delta)
            }
        }
    }

    /// Shared request body for chat + stream. #1074: 4096 is a cap, not a target.
    private func chatBody(
        model: String,
        wire: [[String: Any]],
        modernParams: Bool,
        stream: Bool
    ) -> [String: Any] {
        var body: [String: Any] = ["model": model, "messages": wire]
        if stream { body["stream"] = true }
        if modernParams {
            body["max_completion_tokens"] = 4096
        } else {
            body["temperature"] = 0.6
            body["max_tokens"] = 4096
        }
        return body
    }
}
