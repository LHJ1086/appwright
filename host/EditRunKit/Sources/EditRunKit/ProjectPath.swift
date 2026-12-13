import Foundation

/// Where a project Swift file lives: an app file (`Name.swift`, listed in the manifest's `fileOrder`) or a test file
/// (exactly `Tests/Name.swift`: one level, found by reading the folder, never in the manifest).
public enum ProjectPath: Equatable, Hashable, Sendable {
    case app(String)
    case test(String)

    /// Parses an agent- or user-supplied path. Anything but a plain file name or `Tests/<plain file name>` is rejected,
    /// so no path can climb out of the project or into another folder.
    public init(_ raw: String) throws {
        let prefix = BuildMode.testsFolder + "/"
        if raw.hasPrefix(prefix) {
            let name = String(raw.dropFirst(prefix.count))
            try ProjectStore.validateFileName(name, existing: [])
            self = .test(name)
        } else {
            try ProjectStore.validateFileName(raw, existing: [])
            self = .app(raw)
        }
    }

    /// The path relative to the project folder.
    public var path: String {
        switch self {
        case .app(let name): name
        case .test(let name): "\(BuildMode.testsFolder)/\(name)"
        }
    }

    public var fileName: String {
        switch self {
        case .app(let name), .test(let name): name
        }
    }

    public var isTest: Bool { if case .test = self { true } else { false } }
}
