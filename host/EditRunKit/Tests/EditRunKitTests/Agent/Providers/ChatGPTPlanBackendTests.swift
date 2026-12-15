import Foundation
import Testing
@testable import EditRunKit

@Suite struct ChatGPTPlanBackendTests {
    private let model = ModelMetadataTable.resolve(provider: .chatgpt, id: "gpt-5.5")

    @Test func planRequestUsesPublicResponsesAndNamespacedTools() async throws {
        let events = """
        data: {"type":"response.output_text.delta","delta":"Working"}

        data: {"type":"response.completed","response":{"output":[{"type":"function_call","call_id":"call_1","name":"\(AgentTools.specs[0].name)","arguments":"{}"}],"usage":{"input_tokens":20,"output_tokens":5,"input_tokens_details":{"cached_tokens":10}}}}

        """
        let transport = FakeTransport([FakeTransport.ok(fixture: Data((events + "\n").utf8))])
        let backend = ChatGPTPlanBackend(model: model, effort: "medium", authorize: { "sentinel" }, transport: transport)
        let deltas = Box<[AgentDelta]>([])
        let turn = try await backend.turn(system: "Work on the project", messages: [AgentMessage(role: .user, content: [.text("Build my project")])],
                                          tools: AgentTools.specs) { delta in deltas.mutate { $0.append(delta) } }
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
