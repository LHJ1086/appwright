import Testing
import Foundation
@testable import EditRunKit

/// `Tests/<name>.swift`: the one folder the agent's Swift files may live in. Exactly one level, nothing else.
@Suite struct ProjectStoreTestsPathTests {
    let store: ProjectStore
    let project: Project

    init() throws {
        store = ProjectStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("TestsPath-\(UUID().uuidString)"))
        project = try store.create(name: "Tips")
        _ = try store.addFile(project.id, name: "Model.swift", contents: "func split() {}\n")
    }

    @Test func aTestsPathAndAnAppFileNameParse() throws {
        #expect(try ProjectPath("Tests/TipTests.swift") == .test("TipTests.swift"))
        #expect(try ProjectPath("Model.swift") == .app("Model.swift"))
        #expect(try ProjectPath("Tests/TipTests.swift").path == "Tests/TipTests.swift")
    }

    @Test(arguments: ["Tests/../x.swift", "Tests/a/b.swift", "/Tests/x.swift", "/etc/x.swift", "Tests/x.txt",
                      "Other/x.swift", "tests/x.swift", "Tests/.x.swift", "Tests/.swift", "Tests/", "Tests//x.swift",
                      "Tests/x.swift/", "../x.swift", "Tests/x\u{0}.swift"])
    func everyOtherPathIsRejected(_ raw: String) throws {
        #expect(throws: ProjectStoreError.self) { try ProjectPath(raw) }
        #expect(throws: ProjectStoreError.self) { try store.write(path: raw, contents: "x", in: project.id) }
        #expect(!ToolValidator.isValidFileName(raw))
    }

    @Test func aTestFileLivesInTestsAndStaysOutOfTheManifest() throws {
        try store.write(path: "Tests/TipTests.swift", contents: "import Testing\n", in: project.id)
        #expect(try store.read(path: "Tests/TipTests.swift", in: project.id) == "import Testing\n")
        #expect(FileManager.default.fileExists(atPath: store.directory(project.id).appendingPathComponent("Tests/TipTests.swift").path))
        #expect(try store.testFiles(of: project.id) == ["Tests/TipTests.swift"])
        #expect(!(try store.load(project.id).fileOrder.contains { $0.contains("/") }))
        try store.delete(path: "Tests/TipTests.swift", in: project.id)
        #expect(try store.testFiles(of: project.id).isEmpty)
    }

    /// Tests compile into the app module, so a test file can't share an app file's name.
    @Test func aTestFileNamedLikeAnAppFileIsRejected() throws {
        #expect(throws: ProjectStoreError.testNameClash("Tests/model.swift")) {
            try store.write(path: "Tests/model.swift", contents: "import Testing\n", in: project.id)
        }
    }

    @Test func mainInACommentOrStringIsFineButInCodeIsRejected() throws {
        let fine = """
        // @main is the app's
        /* nested /* @main */ still a comment */
        let note = "@main"
        let raw = #"@main"#
        let block = \"\"\"
            @main
            \"\"\"
        @mainActorish func f() {}
        """
        try store.write(path: "Tests/A.swift", contents: fine, in: project.id)
        #expect(throws: ProjectStoreError.testHasMain("Tests/B.swift")) {
            try store.write(path: "Tests/B.swift", contents: "import SwiftUI\n@main struct T: App {}\n", in: project.id)
        }
        #expect(throws: ProjectStoreError.testHasMain("Tests/C.swift")) {
            try store.write(path: "Tests/C.swift", contents: "@MainActor @main\nstruct T {}\n", in: project.id)
        }
    }

    @Test func aBuildFlagsATestFileNamedLikeAnAppFile() {
        let clashes = TestsRules.nameClashes(appFiles: ["Model.swift", "App.swift"],
                                             testFiles: ["Tests/model.swift", "Tests/TipTests.swift"])
        #expect(clashes.map(\.file) == ["Tests/model.swift"])
        #expect(clashes.first?.severity == .error)
    }

    @Test func topLevelCodeInATestFileGetsAPlainMessage() {
        let raw = [Diagnostic(file: "Tests/TipTests.swift", line: 3, column: 1, severity: .error,
                              message: "expressions are not allowed at the top level"),
                   Diagnostic(file: "Model.swift", line: 3, column: 1, severity: .error,
                              message: "expressions are not allowed at the top level")]
        let mapped = TestsRules.mapDiagnostics(raw)
        #expect(mapped[0].message == "Tests/ files can't contain top-level code")
        #expect(mapped[1] == raw[1])
    }
}
