import Foundation

/// What a `Tests/` file may contain, beyond being Swift. Tests compile into the app module, next to a generated `main`.
public enum TestsRules {
    public static let topLevelCodeMessage = "Tests/ files can't contain top-level code"

    /// Test files whose name matches an app file (ignoring case): one module can't hold two files of one name.
    public static func nameClashes(appFiles: [String], testFiles: [String]) -> [Diagnostic] {
        let app = Set(appFiles.map { $0.lowercased() })
        return testFiles.filter { app.contains(URL(fileURLWithPath: $0).lastPathComponent.lowercased()) }.map { path in
            Diagnostic(file: path, line: 1, column: 1, severity: .error,
                       message: "\(path) has the same name as the app file \(URL(fileURLWithPath: path).lastPathComponent); rename the test file")
        }
    }

    /// Compiler errors about top-level code in a test file, said plainly. Other diagnostics are unchanged.
    public static func mapDiagnostics(_ diagnostics: [Diagnostic]) -> [Diagnostic] {
        diagnostics.map { diagnostic in
            guard diagnostic.severity == .error, let file = diagnostic.file,
                  file.hasPrefix(BuildMode.testsFolder + "/"), diagnostic.message.contains("at the top level") else { return diagnostic }
            return Diagnostic(file: file, line: diagnostic.line, column: diagnostic.column, severity: .error,
                              message: topLevelCodeMessage, notes: diagnostic.notes)
        }
    }

    /// Whether `source` has an `@main` attribute in code, skipping comments (nested block comments too) and string
    /// literals (single-line, multi-line and raw). A macro- or `#if`-produced `@main` isn't seen; the compiler's
    /// duplicate-main error backs this up.
    public static func declaresMain(_ source: String) -> Bool {
        let s = Array(source.unicodeScalars)
        var i = 0
        func at(_ text: String, _ index: Int) -> Bool {
            let t = Array(text.unicodeScalars)
            return index + t.count <= s.count && Array(s[index..<index + t.count]) == t
        }
        func isIdentifier(_ c: Unicode.Scalar) -> Bool { CharacterSet.alphanumerics.contains(c) || c == "_" }
        while i < s.count {
            if at("//", i) {
                while i < s.count, s[i] != "\n" { i += 1 }
            } else if at("/*", i) {
                var depth = 0
                repeat {
                    if at("/*", i) { depth += 1; i += 2 } else if at("*/", i) { depth -= 1; i += 2 } else { i += 1 }
                } while depth > 0 && i < s.count
            } else if s[i] == "#" || s[i] == "\"" {
                var hashes = 0
                while i < s.count, s[i] == "#" { hashes += 1; i += 1 }
                guard i < s.count, s[i] == "\"" else { continue }
                let isBlock = at("\"\"\"", i)
                i += isBlock ? 3 : 1
                let close = (isBlock ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
                while i < s.count, !at(close, i) {
                    if hashes == 0, s[i] == "\\" { i += 2; continue }
                    if !isBlock, s[i] == "\n" { break }
                    i += 1
                }
                i += close.unicodeScalars.count
            } else if at("@main", i), i + 5 >= s.count || !isIdentifier(s[i + 5]), i == 0 || !isIdentifier(s[i - 1]) {
                return true
            } else {
                i += 1
            }
        }
        return false
    }
}
