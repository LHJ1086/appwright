import SwiftUI

// A main.swift app: top-level code is the entry point. A tests build renames it and runs the tests instead
// when the launch asks for them.
struct CounterApp: App {
    var body: some Scene {
        WindowGroup { Text("Next: \(Counter(start: 1).next())") }
    }
}

CounterApp.main()
