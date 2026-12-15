import Foundation

/// The public Responses API with an access token issued to Appwright through Sign in with ChatGPT.
public struct ChatGPTPlanBackend: AgentBackend {
    private static let namespace = "appwright"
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
        do {
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.body(model: model, effort: effort, system: system, messages: messages,
                                             tools: tools).serialized().utf8)
            let (response, stream) = try await transport.send(request)
            if response.statusCode == 403 || response.statusCode == 429 {
                let data = await BackendFailures.readBody(stream, limit: BackendFailures.maxErrorBodyBytes)
                let error = try? JSONValue.parse(data)
                if let mapped = Self.planError(error?["error"]?["code"]?.stringValue) { throw mapped }
            }
            guard response.statusCode == 200 else { throw await failures.failure(for: response, body: stream) }

            var parser = SSEParser()
            for try await chunk in stream {
                for event in parser.feed(chunk) {
                    guard let data = try? JSONValue.parse(event.data), let type = data["type"]?.stringValue else { continue }
                    switch type {
                    case "response.output_text.delta":
                        if let delta = data["delta"]?.stringValue { onDelta(.text(delta)) }
                    case "response.output_item.added":
                        if let item = data["item"], item["type"]?.stringValue == "function_call",
                           let name = item["name"]?.stringValue { onDelta(.toolStart(name: name)) }
                    case "response.completed":
                        guard let response = data["response"] else { break }
                        return try Self.completed(response, modelID: model.id, tools: tools)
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
        } catch {
            throw failures.mapped(error)
        }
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
                     tools: [ToolSpec]) -> JSONValue {
        let toolNames = Set(tools.map(\.name))
        let input = messages.flatMap { OpenAIChatRequest.encode($0, images: model.supportsImages) }
            .flatMap { responsesInput($0, toolNames: toolNames) }
        var fields: [String: JSONValue] = [
            "model": .string(model.id), "instructions": .string(system), "input": .array(input),
            "store": .bool(false), "stream": .bool(true)
        ]
        if let effort { fields["reasoning"] = .object(["effort": .string(effort)]) }
        if !tools.isEmpty {
            fields["tools"] = .array([.object([
                "type": .string("namespace"), "name": .string(namespace),
                "description": .string("Appwright's tools for the open project"),
                "tools": .array(tools.map { .object([
                    "type": .string("function"), "name": .string($0.name), "description": .string($0.description),
                    "parameters": $0.inputSchema, "strict": .bool(false)
                ]) })
            ])])
        }
        return .object(fields.map { .init(key: $0.key, value: $0.value) })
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

    static func completed(_ response: JSONValue, modelID: String, tools: [ToolSpec]) throws -> AgentTurn {
        guard case .array(let output)? = response["output"] else {
            throw AgentError.invalidResponse("ChatGPT plan response has no output.")
        }
        var blocks: [ContentBlock] = []
        var reason: StopReason = .endTurn
        for item in output {
            switch item["type"]?.stringValue {
            case "message":
                guard case .array(let parts)? = item["content"] else { continue }
                for part in parts {
                    if let text = part["text"]?.stringValue { blocks.append(.text(text)) }
                    if let refusal = part["refusal"]?.stringValue {
                        blocks.append(.text(refusal))
                        reason = .refusal(category: nil)
                    }
                }
            case "function_call":
                guard let id = item["call_id"]?.stringValue, let name = item["name"]?.stringValue,
                      let raw = item["arguments"]?.stringValue, tools.contains(where: { $0.name == name }) else {
                    throw AgentError.invalidResponse("The ChatGPT plan response returned an unknown or incomplete tool call.")
                }
                blocks.append(.toolUse(id: id, name: name, input: try? JSONValue.parse(raw), rawInput: raw))
                reason = .toolUse
            default: continue
            }
        }
        let usage = response["usage"]
        let cached = usage?["input_tokens_details"]?["cached_tokens"]?.intValue ?? 0
        let input = max(0, (usage?["input_tokens"]?.intValue ?? 0) - cached)
        return AgentTurn(content: blocks, stopReason: reason,
                         usage: TokenUsage(input: input, output: usage?["output_tokens"]?.intValue ?? 0, cacheRead: cached),
                         servedModel: response["model"]?.stringValue ?? modelID, usageMissing: usage == nil)
    }
}
