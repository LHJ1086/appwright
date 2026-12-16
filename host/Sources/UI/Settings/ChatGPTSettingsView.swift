import EditRunKit
import SwiftUI

struct ChatGPTSettingsView: View {
    let settings: AgentSettingsModel
    @State private var connection = ChatGPTConnection.shared
    @AppStorage("chatgptPlanWelcomeSeen") private var welcomeSeen = false
    @State private var showWelcome = false

    var body: some View {
        Form {
            Section {
                if connection.connected, let account = connection.active {
                    LabeledContent("Using ChatGPT plan", value: account.label)
                    Button("Sign Out", role: .destructive) { Task { await connection.signOut() } }
                } else {
                    Button("Continue with ChatGPT") { signIn() }
                }
                ForEach(connection.accounts.filter { $0.id != connection.active?.id || !connection.connected }) { account in
                    Button { signIn(account) } label: {
                        VStack(alignment: .leading) {
                            Text(account.label)
                            Text(String(account.id.suffix(8))).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if connection.connected {
                    Button("Add Another ChatGPT Account") { signIn() }
                }
                if connection.busy { ProgressView() }
                if let message = connection.message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("Appwright sends your prompts and relevant project content to OpenAI when you use the agent. Eligible models can search the web through ChatGPT. Usage counts toward your plan, and requests run while Appwright is in the foreground.")
            }

            if connection.connected {
                Section("ChatGPT Models") {
                    ForEach(connection.catalog) { entry in
                        Button {
                            settings.select(entry.model)
                        } label: {
                            HStack {
                                Text(entry.displayName)
                                Spacer()
                                if settings.model?.key == entry.model.key { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    if let model = settings.model, model.provider == .chatgpt,
                       let entry = connection.catalog.first(where: { $0.id == model.id }), !entry.efforts.isEmpty {
                        Picker("Reasoning Effort", selection: Binding(
                            get: { connection.effort(for: model.id) ?? "" },
                            set: { connection.setEffort($0.isEmpty ? nil : $0, modelID: model.id) }
                        )) {
                            Text("Model Default").tag("")
                            ForEach(entry.efforts, id: \.self) { Text($0.capitalized).tag($0) }
                        }
                    }
                    Button("Refresh Models") { Task { await connection.refreshCatalog() } }
                }
            }
            Section {
                Link("Manage ChatGPT Usage", destination: ChatGPTConnection.usageURL)
                Link("Appwright Privacy", destination: URL(string: "https://github.com/LHJ1086/appwright/blob/iphone-ipa-ci/PRIVACY.md")!)
            }
        }
        .disabled(connection.busy)
        .navigationTitle("ChatGPT")
        .navigationBarTitleDisplayMode(.inline)
        .alert("You’re using your ChatGPT plan", isPresented: $showWelcome) {
            Button("Got it") { welcomeSeen = true }
        } message: {
            Text("Eligible agent requests using a ChatGPT model count toward your plan. Manage your usage in ChatGPT Settings.")
        }
        .task { if connection.connected { await connection.refreshCatalog() } }
    }

    private func signIn(_ account: ChatGPTConnection.Account? = nil) {
        Task {
            guard await connection.signIn(existing: account) else { return }
            if let model = connection.models.first, !settings.canRunAgent ||
                (settings.model?.provider == .chatgpt && !connection.models.contains { $0.id == settings.model?.id }) {
                settings.select(model)
            }
            showWelcome = !welcomeSeen
        }
    }
}
