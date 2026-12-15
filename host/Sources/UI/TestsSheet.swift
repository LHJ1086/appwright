import SwiftUI

/// The project's test files, read-only: the agent writes and runs them with its `test` tool. They never build into the
/// app you run or share.
struct TestsSheet: View {
    let files: [String]
    let contents: (String) -> String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(files, id: \.self) { path in
                        NavigationLink(value: path) {
                            Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: "swift")
                        }
                    }
                } footer: {
                    Text("The assistant writes these tests and runs them to check the app's logic. They aren't part of the app you run or share.")
                }
            }
            .navigationTitle("Tests")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { path in
                TestFileView(path: path, text: contents(path))
            }
        }
    }
}

private struct TestFileView: View {
    let path: String
    let text: String?

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text ?? "This file can't be read.")
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(text == nil ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(URL(fileURLWithPath: path).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
    }
}
