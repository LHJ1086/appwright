import Testing
import Foundation
@testable import EditRunKit

/// `Tests/<name>.swift` travels with a project: Share Source writes it and both import paths bring it back.
@Suite struct ImportTestsFolderTests {
    private let manifest = #"{"formatVersion":2,"name":"Tips","icon":{"symbol":"star","tint":"red"}}"#
    private let testSource = "import Testing\n@Test func split() { #expect(1 + 1 == 2) }\n"

    @Test func aShareSourceTreeKeepsItsTestsAndRefusesAnythingElseUnderTests() throws {
        let mapping = try TreeFixture.map(TreeFixture.tree([
            "Tips/project.json": manifest, "Tips/App.swift": "@main struct A {}", "Tips/Model.swift": "struct M {}",
            "Tips/Tests/TipTests.swift": testSource,
            "Tips/Tests/../evil.swift": "struct Evil {}",
            "Tips/Tests/Nested/Deep.swift": "struct D {}",
            "Tips/Tests/.Hidden.swift": "struct B {}",
            "Tips/Tests/MainTests.swift": "@main struct Runner {}",
            "Tips/Tests/model.swift": "struct Clash {}",
        ]))
        #expect(mapping.plan.tests == [.init(name: "Tests/TipTests.swift", path: "Tips/Tests/TipTests.swift")])
        #expect(!mapping.plan.sources.map(\.name).contains("evil.swift"))
        let skipped = Dictionary(mapping.report.skips.map { ($0.path, $0.reason) }, uniquingKeysWith: { a, _ in a })
        #expect(skipped["Tips/Tests/MainTests.swift"] == .invalidContents)
        #expect(skipped["Tips/Tests/model.swift"] == .invalidName)
        #expect(skipped["Tips/Tests/../evil.swift"] == .invalidName)
        #expect(skipped["Tips/Tests/.Hidden.swift"] == .invalidName)
    }

    @Test func aBestEffortRepoKeepsAFlatTestsFolderButNotSwiftPMTestTargets() throws {
        let mapping = try TreeFixture.map(TreeFixture.tree([
            "Repo/App.swift": "@main struct A {}",
            "Repo/Tests/TipTests.swift": testSource,
            "Repo/Tests/RepoTests/XCTests.swift": "import XCTest",
        ]))
        #expect(mapping.plan.shape == .bestEffort)
        #expect(mapping.plan.tests.map(\.name) == ["Tests/TipTests.swift"])
        #expect(mapping.plan.sources.map(\.name) == ["App.swift"])
    }

    @Test func anOlderSwiftPMReposXCTestScaffoldingIsSkippedAndSaidSo() throws {
        let mapping = try TreeFixture.map(TreeFixture.tree([
            "Repo/App.swift": "@main struct A {}",
            "Repo/Tests/TipTests.swift": testSource,
            "Repo/Tests/LinuxMain.swift": "import XCTest\nimport RepoTests\nXCTMain([testCase(RepoTests.allTests)])\n",
            "Repo/Tests/OldTests.swift": "import Foundation\n@testable import XCTest\nfinal class OldTests: XCTestCase {}\n",
        ]))
        #expect(mapping.plan.tests.map(\.name) == ["Tests/TipTests.swift"])
        let skipped = Dictionary(mapping.report.skips.map { ($0.path, $0.reason) }, uniquingKeysWith: { a, _ in a })
        #expect(skipped["Repo/Tests/LinuxMain.swift"] == .swiftPMTestScaffolding)
        #expect(skipped["Repo/Tests/OldTests.swift"] == .swiftPMTestScaffolding)
        #expect(ImportReport.SkipReason.swiftPMTestScaffolding.text.contains("XCTest"))
    }

    @Test func shareSourceThenImportRoundTripsTheTests() throws {
        let exporting = try ImportFixture(suite: "ImportTestsFolderTests")
        let importing = try ImportFixture(suite: "ImportTestsFolderTests")
        defer { exporting.cleanUp(); importing.cleanUp() }
        let project = try exporting.store.create(name: "Tips")
        try exporting.store.write(path: "Tests/TipTests.swift", contents: testSource, in: project.id)

        let zip = exporting.base.appendingPathComponent("export.zip")
        try SourceArchive.write(project: try exporting.store.load(project.id), dir: exporting.store.directory(project.id), to: zip)
        let extracted = importing.base.appendingPathComponent("extracted")
        try ProjectZipExtractor.extract(zip: zip, to: extracted)
        let tree = try ImportTree.scan(directory: extracted)
        let mapping = try ImportMapper.map(tree, context: ImportContext(fallbackName: "export")).get()
        #expect(mapping.report.isClean)
        let staged = try importing.importer.stage(mapping, from: tree)
        guard case .created(let imported) = try importing.importer.commitNew(staged) else { Issue.record("expected created"); return }
        #expect(try importing.store.testFiles(of: imported.id) == ["Tests/TipTests.swift"])
        #expect(try importing.store.read(path: "Tests/TipTests.swift", in: imported.id) == testSource)
        #expect(try importing.store.load(imported.id).fileOrder == exporting.store.load(project.id).fileOrder)
    }
}
