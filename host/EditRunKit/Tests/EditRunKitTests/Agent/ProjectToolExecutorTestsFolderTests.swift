import Testing
import Foundation
@testable import EditRunKit

/// The file tools reach `Tests/<name>.swift`, and only that folder.
@Suite struct ProjectToolExecutorTestsFolderTests {
    struct NoBuilder: AgentBuilding {
        func build(projectID: UUID) async -> AgentBuildResult { .succeeded }
    }

    let store: ProjectStore
    let project: Project
    let exec: ProjectToolExecutor

    init() throws {
        store = ProjectStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("ToolTests-\(UUID().uuidString)"))
        project = try store.create(name: "Tips")
        exec = ProjectToolExecutor(store: store, projectID: project.id, builder: NoBuilder(), isKnownSymbol: { _ in true })
    }

    @Test func writeReadEditListAndDeleteATestFile() async throws {
        let source = "import Testing\n@Test func a() {}\n"
        let written = await exec.run(.writeFile(name: "Tests/TipTests.swift", contents: source))
        #expect(!written.isError)
        #expect(written.effect == .wroteFile(name: "Tests/TipTests.swift", bytes: source.utf8.count,
                                             change: LineDiff.compute(old: nil, new: source)))
        #expect(await exec.run(.readFile(name: "Tests/TipTests.swift")).text == source)

        let edited = await exec.run(.editFile(name: "Tests/TipTests.swift", edits: [FileEdit(oldText: "a()", newText: "b()")]))
        #expect(!edited.isError)
        #expect(try store.read(path: "Tests/TipTests.swift", in: project.id).contains("func b()"))

        let listing = await exec.run(.listFiles)
        #expect(listing.text.contains("Tests/TipTests.swift"))

        let deleted = await exec.run(.deleteFile(name: "Tests/TipTests.swift"))
        #expect(deleted.effect == .deletedFile(name: "Tests/TipTests.swift"))
        #expect(try store.testFiles(of: project.id).isEmpty)
    }

    @Test func aTestFileWithMainIsRefusedWithAReason() async {
        let out = await exec.run(.writeFile(name: "Tests/Bad.swift", contents: "@main struct T {}\n"))
        #expect(out.isError)
        #expect(out.text.contains("@main"))
    }

    @Test func editingAMissingTestFileSaysToWriteIt() async {
        let out = await exec.run(.editFile(name: "Tests/None.swift", edits: [FileEdit(oldText: "a", newText: "b")]))
        #expect(out.isError)
        #expect(out.text.contains("write_file"))
    }

    @Test func theValidatorAcceptsATestsPathAndRejectsTraversal() {
        func validate(_ tool: String, _ name: String) -> Bool {
            let input: JSONValue = tool == "write_file" ? .object(["name": .string(name), "contents": .string("")])
                : .object(["name": .string(name)])
            if case .success = ToolValidator.validate(name: tool, input: input) { return true }
            return false
        }
        for tool in ["read_file", "write_file", "delete_file"] {
            #expect(validate(tool, "Tests/TipTests.swift"))
            #expect(!validate(tool, "Tests/../TipTests.swift"))
            #expect(!validate(tool, "Tests/a/TipTests.swift"))
        }
    }
}
