import EditRunKit
import SwiftUI

/// A project's SDK version, as the item a sheet presents.
struct MissingSDKRequest: Identifiable, Equatable {
    let version: String
    var id: String { version }
}

/// Shown when Run finds the project's iOS SDK isn't installed: download it, or move the project to the default SDK.
/// Only the actions that can work are offered (`MissingSDKPrompt`). It shows the download as it runs and closes itself
/// once the SDK is installed, then Run goes on.
struct MissingSDKSheet: View {
    let version: String
    /// The version the project switches to for "Use <version> for this project".
    let onUseDefault: (String) -> Void
    /// The SDK is installed: Run again.
    let onInstalled: () -> Void

    @Environment(SDKLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    private var catalog: SDKCatalog.Catalog { SDKCatalog.Catalog(pins: library.entries.map(\.pin)) }
    private var model: SDKSetupModel? { library.entry(version)?.model }

    private var prompt: MissingSDKPrompt? {
        MissingSDKPrompt.resolve(projectVersion: version, installed: library.installedVersions, catalog: catalog,
                                 defaultVersion: library.defaultVersion)
    }

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label {
                    Text(prompt?.title ?? "This project uses the iOS \(version) SDK").font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "shippingbox").foregroundStyle(.orange)
                }
                if let message = prompt?.message {
                    Text(message).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                progress
                actions
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("iOS SDK")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Not now") { dismiss() } } }
            .sheet(isPresented: $library.isSigningIn, onDismiss: library.cancelSignIn) {
                if let url = library.signInVersion.flatMap(library.entry)?.model.sizes?.signInURL { AppleSignInSheet(url: url, onSignedIn: library.signedIn) }
            }
            .onAppear { library.isPresentingSetup = false }
            .onChange(of: library.isInstalled(version)) { _, isInstalled in
                guard isInstalled else { return }
                dismiss()
                onInstalled()
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var progress: some View {
        switch model?.phase {
        case let .downloading(completed, total, isPaused):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(completed), total: Double(max(total, 1)))
                Text(isPaused ? "Paused" : "Downloading the iOS \(version) SDK…").font(.footnote).foregroundStyle(.secondary)
            }
        case .importing:
            Label("Installing the iOS \(version) SDK…", systemImage: "arrow.down.circle").font(.footnote).foregroundStyle(.secondary)
        case let .failed(problem):
            VStack(alignment: .leading, spacing: 4) {
                Text(problem.title).font(.subheadline.weight(.semibold))
                Text(problem.message).font(.footnote).foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }

    private var isBusy: Bool {
        switch model?.phase {
        case .downloading, .importing: true
        default: false
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            ForEach(prompt?.actions ?? [], id: \.self) { action in
                switch action {
                case let .download(v):
                    Button { library.download(v) } label: { Text("Download the iOS \(v) SDK").multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                case let .useDefault(d):
                    Button { dismiss(); onUseDefault(d) } label: { Text("Use \(d) for this project").multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                }
            }
        }
        .controlSize(.large)
    }
}
