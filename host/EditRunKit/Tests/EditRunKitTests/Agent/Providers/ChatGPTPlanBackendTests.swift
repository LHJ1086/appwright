import Foundation
import Testing
@testable import EditRunKit

@Suite struct ChatGPTPlanBackendTests {
    private let model = ModelMetadataTable.resolve(provider: .chatgpt, id: "gpt-5.5")
    private let tool = ToolSpec(name: "build", description: "Build the open project",
                                inputSchema: .object(["type": .string("object")]))

    @Test func planRequestUsesPublicResponsesAndNamespacedTools() async throws {
        let events = """
        data: {"type":"response.output_text.delta","delta":"Working"}

        data: {"type":"response.completed","response":{"output":[{"type":"function_call","call_id":"call_1","name":"build","arguments":"{}"}],"usage":{"input_tokens":20,"output_tokens":5,"input_tokens_details":{"cached_tokens":10}}}}

        """
        let transport = FakeTransport([FakeTransport.ok(fixture: Data((events + "\n").utf8))])
        let backend = ChatGPTPlanBackend(model: model, effort: "medium", authorize: { "sentinel" }, transport: transport)
        let deltas = Box<[AgentDelta]>([])
        let turn = try await backend.turn(system: "Work on the project", messages: [AgentMessage(role: .user, content: [.text("Build my project")])],
                                          tools: [tool]) { delta in deltas.mutate { $0.append(delta) } }
        #expect(turn.stopReason == .toolUse)
        #expect(turn.usage.input == 10)
        #expect(turn.usage.cacheRead == 10)
        #expect(deltas.value == [.text("Working")])

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sentinel")
        let body = try JSONValue.parse(String(decoding: #require(request.httpBody), as: UTF8.self))
        #expect(body["store"] == .bool(false))
        #expect(body["stream"] == .bool(true))
        #expect(body["reasoning"]?["effort"] == .string("medium"))
        guard case .array(let tools)? = body["tools"], let namespace = tools.first else {
            Issue.record("Missing tool namespace")
            return
        }
        #expect(namespace["type"] == .string("namespace"))
        #expect(namespace["name"] == .string("appwright"))
        #expect(tools.last?["type"] == .string("web_search"))
    }

    @Test func nativeSearchUsesClickableCitationsAndExcludesBrave() async throws {
        let events = """
        data: {"type":"response.output_item.added","item":{"type":"web_search_call"}}

        data: {"type":"response.completed","response":{"output":[{"type":"web_search_call"},{"type":"message","content":[{"type":"output_text","text":"찾았습니다. 확인하세요.","annotations":[{"type":"url_citation","end_index":6,"url":"https://example.com/source"},{"type":"url_citation","end_index":7,"url":"appwright://ignored"}]}]}]}}

        """
        let transport = FakeTransport([FakeTransport.ok(fixture: Data((events + "\n").utf8))])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        let brave = ToolSpec(name: "web_search", description: "Local search", inputSchema: .object([]))
        let deltas = Box<[AgentDelta]>([])
        let turn = try await backend.turn(system: "", messages: [], tools: [brave]) { delta in deltas.mutate { $0.append(delta) } }
        #expect(turn.stopReason == .endTurn)
        #expect(turn.content == [.text("찾았습니다. [1](<https://example.com/source>) 확인하세요.")])
        #expect(deltas.value == [.toolStart(name: "web_search")])
        let request = try #require(transport.requests.first)
        let body = try JSONValue.parse(String(decoding: #require(request.httpBody), as: UTF8.self))
        #expect(body["tools"] == .array([.object(["type": .string("web_search")])]))
    }

    @Test func explicitSearchRejectionRetriesOnceWithoutSearch() async throws {
        let denied = #"{"error":{"code":"subscription_sharing_unsupported_capability","param":"tools[1].type"}}"#
        let reply = #"{"type":"message","content":[{"type":"output_text","text":"The search tool is unavailable."}]}"#
        let events = "data: {\"type\":\"response.completed\",\"response\":{\"output\":[\(reply)]}}\n\n"
        let transport = FakeTransport([FakeTransport.status(400, body: denied), FakeTransport.ok(fixture: Data(events.utf8))])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        _ = try await backend.turn(system: "", messages: [], tools: [tool], onDelta: { _ in })
        #expect(transport.requests.count == 2)
        let retry = try #require(transport.requests.last)
        let body = try JSONValue.parse(String(decoding: #require(retry.httpBody), as: UTF8.self))
        guard case .array(let tools)? = body["tools"] else { Issue.record("Missing app tools"); return }
        #expect(tools.count == 1)
        #expect(tools.first?["type"] == .string("namespace"))
        #expect(body["instructions"]?.stringValue?.contains("Web search is unavailable") == true)
    }

    private let reasoningItem = #"{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"encrypted-reasoning-fixture"}"#
    private let buildCall = #"{"type":"function_call","call_id":"call_1","name":"build","namespace":"appwright","arguments":"{}"}"#

    private func completedEvent(_ items: String) -> FakeTransport.Reply {
        let event = "data: {\"type\":\"response.completed\",\"response\":{\"output\":[\(items)]}}\n\n"
        return FakeTransport.ok(fixture: Data(event.utf8))
    }

    @Test func reasoningOnlyResponseRetriesTheOriginalRequestAndAcceptsAToolCall() async throws {
        let transport = FakeTransport([completedEvent(reasoningItem), completedEvent(reasoningItem + "," + buildCall)])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        let user = AgentMessage(role: .user, content: [.text("want to build camera app")])
        let turn = try await backend.turn(system: "", messages: [user], tools: [tool], onDelta: { _ in })
        #expect(turn.stopReason == .toolUse)
        #expect(transport.requests.count == 2)
        let requests = try transport.requests.map { request in
            try JSONValue.parse(String(decoding: #require(request.httpBody), as: UTF8.self))
        }
        #expect(requests[0]["input"] == requests[1]["input"])
        #expect(requests[1]["instructions"]?.stringValue?.contains("Continue the original request") == true)
    }

    @Test func twoReasoningOnlyResponsesProduceAnActionableError() async {
        let transport = FakeTransport([completedEvent(reasoningItem), completedEvent(reasoningItem)])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        await #expect(throws: AgentError.invalidResponse("ChatGPT completed without returning an answer or an app tool call. Try the request again or choose a different ChatGPT model.")) {
            try await backend.turn(system: "", messages: [], tools: [tool], onDelta: { _ in })
        }
        #expect(transport.requests.count == 2)
    }

    @Test func encryptedReasoningIsReplayedBeforeItsToolCallAndToolResult() throws {
        let response = try JSONValue.parse("{\"output\":[\(reasoningItem),\(buildCall)]}")
        let turn = try ChatGPTPlanBackend.completed(response, modelID: model.id, tools: [tool])
        let history = [AgentMessage(role: .assistant, content: turn.content),
                       AgentMessage(role: .user, content: [.toolResult(toolUseID: "call_1", text: "Compiled", isError: false)])]
        let body = ChatGPTPlanBackend.body(model: model, effort: nil, system: "", messages: history, tools: [tool])
        guard case .array(let items)? = body["input"], items.count == 3 else { Issue.record("Missing tool history"); return }
        #expect(items[0] == (try JSONValue.parse(reasoningItem)))
        #expect(items[1]["type"] == .string("function_call"))
        #expect(items[2]["type"] == .string("function_call_output"))
        #expect(items[2]["call_id"] == items[1]["call_id"])
    }

    @Test func toolResultsReplayWithTheirOriginalCallID() throws {
        let body = ChatGPTPlanBackend.body(model: model, effort: nil, system: "", messages: [
            AgentMessage(role: .assistant, content: [.text("Building"), .toolUse(id: "call_1", name: "build", input: .object([]), rawInput: "{}")]),
            AgentMessage(role: .user, content: [.toolResult(toolUseID: "call_1", text: "Compiled", isError: false)])
        ], tools: [tool])
        guard case .array(let input)? = body["input"], input.count == 3 else {
            Issue.record("Expected assistant text, call, and result in order")
            return
        }
        #expect(input[0]["role"] == .string("assistant"))
        #expect(input[1]["namespace"] == .string("appwright"))
        #expect(input[2]["type"] == .string("function_call_output"))
        #expect(input[1]["call_id"] == input[2]["call_id"])
        #expect(input[2]["output"] == .string("Compiled"))
    }

    @Test func planLimitDoesNotBecomeARetryableRateLimit() async {
        let body = #"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#
        let transport = FakeTransport([FakeTransport.status(429, body: body)])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        await #expect(throws: AgentError.invalidResponse("Your ChatGPT plan usage limit was reached. Check ChatGPT Settings → Usage.")) {
            try await backend.turn(system: "", messages: [], tools: [], onDelta: { _ in })
        }
    }

    @Test func missingTerminalEventFailsTheTurn() async {
        let events = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Partial\"}\n\n"
        let transport = FakeTransport([FakeTransport.ok(fixture: Data(events.utf8))])
        let backend = ChatGPTPlanBackend(model: model, effort: nil, authorize: { "sentinel" }, transport: transport)
        await #expect(throws: AgentError.invalidResponse("The ChatGPT plan stream ended before completion.")) {
            try await backend.turn(system: "", messages: [], tools: [], onDelta: { _ in })
        }
    }
}
