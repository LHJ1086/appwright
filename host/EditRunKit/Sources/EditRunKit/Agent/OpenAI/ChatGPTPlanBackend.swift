import Foundation

/// The public Responses API with an access token issued to Appwright through Sign in with ChatGPT.
public struct ChatGPTPlanBackend: AgentBackend {
    private static let namespace = "appwright"
    private enum SearchError: Error { case unavailable }
    private let model: AgentModel
    private let effort: String?
    private let authorize: @Sendable () async throws -> String
    private let transport: any HTTPTransport

    public init(model: AgentModel, effort: String?, authorize: @escaping @Sendable () async throws -> String,
                transport: any HTTPTransport) {
        self.model = model
        self.effort = effort
        self.authorize = authorize
        self.transport = transport
    }

    public func turn(system: String, messages: [AgentMessage], tools: [ToolSpec],
                     onDelta: @Sendable (AgentDelta) -> Void) async throws -> AgentTurn {
        let token = try await authorize()
        let failures = BackendFailures(apiKey: token, unauthorizedStatuses: [401, 403], overloadedStatuses: [502, 503, 529])
        var webSearch = true
        var recoveringEmptyTurn = false
        do {
            while true {
                try Task.checkCancellation()
                let instructions = recoveringEmptyTurn
                    ? system + "\n\nThe last attempt produced no visible answer or app tool call. Continue the original request now. For app changes, call the appropriate project tool. Otherwise, respond with visible text."
                    : system
                do {
                    let turn = try await requestTurn(system: instructions, messages: messages, tools: tools, token: token,
                                                     failures: failures, webSearch: webSearch, onDelta: onDelta)
                    guard turn.stopReason == .endTurn,
                          AgentMessage(role: .assistant, content: turn.content).replyText == nil else { return turn }
                    guard !recoveringEmptyTurn else {
                        throw AgentError.invalidResponse("ChatGPT completed without returning an answer or an app tool call. Try the request again or choose a different ChatGPT model.")
                    }
                    recoveringEmptyTurn = true
                    onDelta(.reset)
                } catch SearchError.unavailable {
                    webSearch = false
                }
            }
        } catch {
            throw failures.mapped(error)
        }
    }

    private func requestTurn(system: String, messages: [AgentMessage], tools: [ToolSpec], token: String,
                             failures: BackendFailures, webSearch: Bool,
                             onDelta: @Sendable (AgentDelta) -> Void) async throws -> AgentTurn {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.body(model: model, effort: effort, system: system, messages: messages,
                                         tools: tools, webSearch: webSearch).serialized().utf8)
        let (response, stream) = try await transport.send(request)
        if [400, 403, 429].contains(response.statusCode) {
            let data = await BackendFailures.readBody(stream, limit: BackendFailures.maxErrorBodyBytes + token.utf8.count)
            let error = (try? JSONValue.parse(data))?["error"]
            if let mapped = Self.planError(error?["code"]?.stringValue) { throw mapped }
            let webIndex = tools.contains { $0.name != AgentTools.webSearchName } ? 1 : 0
            if webSearch, response.statusCode != 429, Self.rejectedSearch(error, index: webIndex) {
                throw SearchError.unavailable
            }
            let buffered = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(data)
                continuation.finish()
            }
            throw await failures.failure(for: response, body: buffered)
        }
        guard response.statusCode == 200 else { throw await failures.failure(for: response, body: stream) }

        var parser = SSEParser()
        var streamedText = ""
        for try await chunk in stream {
            for event in parser.feed(chunk) {
                guard let data = try? JSONValue.parse(event.data), let type = data["type"]?.stringValue else { continue }
                switch type {
                case "response.output_text.delta":
                    if let delta = data["delta"]?.stringValue {
                        streamedText += delta
                        onDelta(.text(delta))
                    }
                case "response.output_item.added":
                    let item = data["item"]
                    if item?["type"]?.stringValue == "function_call", let name = item?["name"]?.stringValue {
                        onDelta(.toolStart(name: name))
                    } else if item?["type"]?.stringValue == "web_search_call" {
                        onDelta(.toolStart(name: AgentTools.webSearchName))
                    }
                case "response.completed":
                    guard let response = data["response"] else { break }
                    return try Self.completed(response, modelID: model.id, tools: tools, streamedText: streamedText)
                case "response.failed", "response.incomplete", "error":
                    let code = data["response"]?["error"]?["code"]?.stringValue ?? data["code"]?.stringValue
                    let reason = data["response"]?["incomplete_details"]?["reason"]?.stringValue
                    if let error = Self.planError(code) { throw error }
                    if reason == "max_output_tokens" {
                        return AgentTurn(content: [], stopReason: .maxTokens, usage: TokenUsage(),
                                         servedModel: model.id, usageMissing: true)
                    }
                    throw AgentError.invalidResponse("The ChatGPT plan response did not complete.")
                default: break
                }
            }
        }
        try Task.checkCancellation()
        throw AgentError.invalidResponse("The ChatGPT plan stream ended before completion.")
    }

    private static func rejectedSearch(_ error: JSONValue?, index: Int) -> Bool {
        guard let code = error?["code"]?.stringValue,
              ["subscription_sharing_unsupported_capability", "unsupported_tool", "unsupported_value"].contains(code),
              let param = error?["param"]?.stringValue else { return false }
        let paths = ["tools[\(index)]", "tools.\(index)"]
        return param == "web_search" || paths.contains { param == $0 || param.hasPrefix($0 + ".") }
    }

    private static func planError(_ code: String?) -> AgentError? {
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            .invalidResponse("Your ChatGPT plan usage limit was reached. Check ChatGPT Settings → Usage.")
        case "subscription_sharing_user_not_eligible":
            .invalidResponse("ChatGPT plan usage is unavailable for this account or workspace.")
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": .overloaded
        default: nil
        }
    }

    static func body(model: AgentModel, effort: String?, system: String, messages: [AgentMessage],
                     tools: [ToolSpec], webSearch: Bool = true) -> JSONValue {
        let toolNames = Set(tools.map(\.name))
        let input = messages.flatMap { message in
            inputItems(message, images: model.supportsImages, toolNames: toolNames)
        }
        let instructions = webSearch
            ? "Use OpenAI web search when current or unfamiliar public information is needed. Prefer apple_docs for Apple APIs and cite search sources."
            : "Web search is unavailable for this request. Tell the user when a requested search could not be performed."
        var fields: [String: JSONValue] = [
            "model": .string(model.id), "instructions": .string(system + "\n\n" + instructions), "input": .array(input),
            "store": .bool(false), "stream": .bool(true)
        ]
        if let effort { fields["reasoning"] = .object(["effort": .string(effort)]) }
        let localTools = tools.filter { $0.name != AgentTools.webSearchName }
        var offeredTools: [JSONValue] = []
        if !localTools.isEmpty {
            offeredTools.append(.object([
                "type": .string("namespace"), "name": .string(namespace),
                "description": .string("Appwright's tools for the open project"),
                "tools": .array(localTools.map { .object([
                    "type": .string("function"), "name": .string($0.name), "description": .string($0.description),
                    "parameters": $0.inputSchema, "strict": .bool(false)
                ]) })
            ]))
        }
        if webSearch { offeredTools.append(.object(["type": .string("web_search")])) }
        if !offeredTools.isEmpty { fields["tools"] = .array(offeredTools) }
        return .object(fields.map { .init(key: $0.key, value: $0.value) })
    }

    private static func inputItems(_ message: AgentMessage, images: Bool, toolNames: Set<String>) -> [JSONValue] {
        if message.role == .assistant {
            return message.content.flatMap { block -> [JSONValue] in
                if case .opaque(let item) = block, isEncryptedReasoning(item) { return [item] }
                let single = AgentMessage(role: .assistant, content: [block])
                return OpenAIChatRequest.encode(single, images: images).flatMap { responsesInput($0, toolNames: toolNames) }
            }
        }
        return OpenAIChatRequest.encode(message, images: images).flatMap { responsesInput($0, toolNames: toolNames) }
    }

    private static func isEncryptedReasoning(_ item: JSONValue) -> Bool {
        item["type"]?.stringValue == "reasoning" && item["encrypted_content"]?.stringValue?.isEmpty == false
    }

    private static func responsesInput(_ message: JSONValue, toolNames: Set<String>) -> [JSONValue] {
        let role = message["role"]?.stringValue ?? "user"
        if role == "tool", let id = message["tool_call_id"]?.stringValue {
            return [.object(["type": .string("function_call_output"), "call_id": .string(id),
                             "output": message["content"] ?? .string("")])]
        }
        var input: [JSONValue] = []
        var parts: [JSONValue] = []
        if let text = message["content"]?.stringValue, !text.isEmpty {
            input.append(.object(["role": .string(role), "content": .string(text)]))
        } else if case .array(let items)? = message["content"] {
            for part in items {
                if let text = part["text"]?.stringValue {
                    parts.append(.object(["type": .string("input_text"), "text": .string(text)]))
                } else if let url = part["image_url"]?["url"]?.stringValue, role == "user" {
                    parts.append(.object(["type": .string("input_image"), "image_url": .string(url), "detail": .string("auto")]))
                }
            }
        }
        if !parts.isEmpty {
            input.append(.object(["type": .string("message"), "role": .string(role), "content": .array(parts)]))
        }
        if case .array(let calls)? = message["tool_calls"] {
            for call in calls {
                guard let id = call["id"]?.stringValue, let function = call["function"],
                      let name = function["name"]?.stringValue else { continue }
                var fields: [JSONValue.Member] = [
                    .init(key: "type", value: .string("function_call")), .init(key: "call_id", value: .string(id)),
                    .init(key: "name", value: .string(name)), .init(key: "arguments", value: function["arguments"] ?? .string("{}"))
                ]
                if toolNames.contains(name) { fields.append(.init(key: "namespace", value: .string(namespace))) }
                input.append(.object(fields))
            }
        }
        return input
    }

    static func completed(_ response: JSONValue, modelID: String, tools: [ToolSpec], streamedText: String = "") throws -> AgentTurn {
        guard case .array(let output)? = response["output"] else {
            throw AgentError.invalidResponse("ChatGPT plan response has no output.")
        }
        var blocks: [ContentBlock] = []
        var reason: StopReason = .endTurn
        for item in output {
            switch item["type"]?.stringValue {
            case "reasoning" where isEncryptedReasoning(item):
                blocks.append(.opaque(item))
            case "message":
                guard case .array(let parts)? = item["content"] else { continue }
                for part in parts {
                    if let text = part["text"]?.stringValue { blocks.append(.text(withCitations(text, part["annotations"]))) }
                    if let refusal = part["refusal"]?.stringValue {
                        blocks.append(.text(refusal))
                        reason = .refusal(category: nil)
                    }
                }
            case "function_call":
                guard let id = item["call_id"]?.stringValue, let name = item["name"]?.stringValue,
                      name != AgentTools.webSearchName,
                      let raw = item["arguments"]?.stringValue, tools.contains(where: { $0.name == name }) else {
                    throw AgentError.invalidResponse("The ChatGPT plan response returned an unknown or incomplete tool call.")
                }
                blocks.append(.toolUse(id: id, name: name, input: try? JSONValue.parse(raw), rawInput: raw))
                reason = .toolUse
            default: continue
            }
        }
        if reason == .endTurn, AgentMessage(role: .assistant, content: blocks).replyText == nil,
           !streamedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(.text(streamedText))
        }
        let usage = response["usage"]
        let cached = usage?["input_tokens_details"]?["cached_tokens"]?.intValue ?? 0
        let input = max(0, (usage?["input_tokens"]?.intValue ?? 0) - cached)
        return AgentTurn(content: blocks, stopReason: reason,
                         usage: TokenUsage(input: input, output: usage?["output_tokens"]?.intValue ?? 0, cacheRead: cached),
                         servedModel: response["model"]?.stringValue ?? modelID, usageMissing: usage == nil)
    }

    private static func withCitations(_ text: String, _ annotations: JSONValue?) -> String {
        guard case .array(let annotations)? = annotations else { return text }
        let length = text.unicodeScalars.count
        let citations = annotations.compactMap { annotation -> (offset: Int, url: String)? in
            guard annotation["type"]?.stringValue == "url_citation", let raw = annotation["url"]?.stringValue,
                  let url = URL(string: raw), let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty else { return nil }
            let end = annotation["end_index"]?.intValue ?? length
            return (end > 0 && end <= length ? end : length, url.absoluteString)
        }.sorted { $0.offset < $1.offset }
        var rendered = ""
        var cursor = text.unicodeScalars.startIndex
        var offset = 0
        for (number, citation) in citations.enumerated() {
            let end = text.unicodeScalars.index(cursor, offsetBy: citation.offset - offset)
            rendered += String(text.unicodeScalars[cursor..<end]) + " [\(number + 1)](<\(citation.url)>)"
            cursor = end
            offset = citation.offset
        }
        return rendered + String(text.unicodeScalars[cursor...])
    }
}
