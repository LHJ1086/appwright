import EditRunKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Signing & Runtime → iOS SDK, and the first-launch setup sheet: get the SDK from Apple (or a Mac),
/// watch the download, recover from a failure, or see, re-download and delete what's installed.
struct IOSSDKView: View {
    @Environment(SDKLibrary.self) private var library
    @Environment(\.openURL) private var openURL
    @State private var isConfirmingDelete = false
    @State private var isConfirmingCancel = false

    // TODO(multi-sdk C): one screen per version; for now this shows the default version.
    private var model: SDKSetupModel { library.currentModel }

    var body: some View {
        @Bindable var library = library
        Form {
            switch model.phase {
            case .missing: getSections(outdated: nil)
            case .outdated(let version): getSections(outdated: version)
            case let .downloading(completed, total, isPaused): downloadSections(completed: completed, total: total, isPaused: isPaused)
            case let .importing(completed, total): importSection(completed: completed, total: total)
            case .failed(let problem): failureSections(problem)
            case let .installed(version, bytes): installedSections(version: version, bytes: bytes)
            }
        }
        .settingsAccessibilityLayout()
        .navigationTitle("iOS SDK")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $library.isSigningIn) {
            if let url = model.sizes?.signInURL { AppleSignInSheet(url: url, onSignedIn: library.signedIn) }
        }
        .copyingFileImporter(isPresented: $library.isChoosingFile, allowedContentTypes: [.zip], onCompletion: library.importChosen)
        .confirmationDialog("Delete the iOS SDK?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: model.delete)
        } message: {
            Text("Building stays off until you get the SDK again.")
        }
        .confirmationDialog("Cancel the download?", isPresented: $isConfirmingCancel, titleVisibility: .visible) {
            Button("Cancel download", role: .destructive, action: model.cancel)
            Button("Keep downloading", role: .cancel) {}
        } message: {
            Text("What has downloaded so far will be deleted.")
        }
    }

    // MARK: Get

    @ViewBuilder private func getSections(outdated version: String?) -> some View {
        Section {
            SDKHeader(title: "Get the iOS SDK",
                      message: "Appwright builds your apps with Apple's iOS SDK. Download it from Apple with your Apple ID. A free one works.")
        }
        if let version {
            Section {
                Label {
                    Text("The installed iOS \(version) SDK doesn't match this version of Appwright. Get the new one to keep building.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
        Section {
            LabeledContent("Download", value: SDKSizes.text(model.sizes?.download))
            LabeledContent("Free storage needed", value: SDKSizes.text(model.sizes?.freeNeeded))
        } footer: {
            Text("Until the SDK is installed, you can browse and edit projects, but not build or run them.")
        }
        Section {
            Button(action: model.startDownload) { Label("Sign in with Apple ID", systemImage: "person.crop.circle") }
        } footer: {
            Text("Appwright reads only Apple's download session from the sign-in page and keeps it in memory. It's never saved.")
        }
        Section {
            Button(action: library.chooseFile) { Label("Import from a Mac", systemImage: "laptopcomputer.and.arrow.down") }
        } footer: {
            Text("On a Mac with Xcode \(SDKCatalog.iphoneos[0].sdkVersion /* TODO(multi-sdk B) */), run make-sdk-slice.py with --zip, then choose the zip here.")
        }
    }

    // MARK: Download

    @ViewBuilder private func downloadSections(completed: Int, total: Int, isPaused: Bool) -> some View {
        Section {
            SDKProgressRow(title: isPaused ? "Paused" : "Downloading", completed: completed, total: total)
        } footer: {
            Text("Keep Appwright open while it downloads. If it stops, it continues from where it left off.")
        }
        Section {
            if isPaused {
                Button(action: model.resume) { Label("Resume", systemImage: "play.fill") }
            } else {
                Button(action: model.pause) { Label("Pause", systemImage: "pause.fill") }
            }
            Button(role: .destructive) { isConfirmingCancel = true } label: { Label("Cancel download", systemImage: "xmark").foregroundStyle(.red) }
        }
    }

    private func importSection(completed: Int, total: Int) -> some View {
        Section {
            SDKProgressRow(title: "Importing", completed: completed, total: total)
        } footer: {
            Text("Every file is checked against Apple's iOS \(SDKCatalog.iphoneos[0].sdkVersion /* TODO(multi-sdk B) */) SDK.")
        }
    }

    // MARK: Failure

    @ViewBuilder private func failureSections(_ problem: SDKProblem) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(problem.title)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.headline)
                Text(problem.message).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
        Section {
            switch problem.action {
            case .signIn: Button { model.perform(.signIn) } label: { Label("Sign in with Apple ID", systemImage: "person.crop.circle") }
            case .openAgreement(let url):
                Button { openURL(url) } label: { Label("Open the agreement", systemImage: "arrow.up.right.square") }
                Button(action: model.startDownload) { Label("Try again", systemImage: "arrow.clockwise") }
            case .retry: Button(action: model.startDownload) { Label("Try again", systemImage: "arrow.clockwise") }
            case .chooseFile: Button(action: library.chooseFile) { Label("Choose another zip", systemImage: "doc.zipper") }
            case .none: EmptyView()
            }
            Button(action: model.dismissFailure) { Label("Start over", systemImage: "arrow.uturn.backward") }
        }
    }

    // MARK: Installed

    @ViewBuilder private func installedSections(version: String?, bytes: Int) -> some View {
        Section {
            LabeledContent("Version", value: version.map { "iOS \($0)" } ?? "Included in this build")
            if bytes > 0 { LabeledContent("Size", value: SDKSizes.text(bytes)) }
        } footer: {
            Text("Appwright builds your apps with this SDK. It came from Apple and stays on this iPhone.")
        }
        if version != nil {
            Section {
                Button(action: model.redownload) { Label("Re-download", systemImage: "arrow.down.circle") }
                Button(role: .destructive) { isConfirmingDelete = true } label: {
                    Label("Delete", systemImage: "trash").foregroundStyle(model.isBuildRunning ? Color.secondary : .red)
                }
                .disabled(model.isBuildRunning)
            } footer: {
                if model.isBuildRunning { Text("You can delete the SDK once the current build finishes.") }
            }
        }
    }
}

/// The large icon, title and explanation at the top of the setup screen.
private struct SDKHeader: View {
    let title: String
    let message: String
    @ScaledMetric(relativeTo: .largeTitle) private var iconSide = 56
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Centred text is hard to read at accessibility sizes, so it lines up on the leading edge there.
    private var alignment: TextAlignment { typeSize.isAccessibilitySize ? .leading : .center }

    var body: some View {
        VStack(alignment: typeSize.isAccessibilitySize ? .leading : .center, spacing: 10) {
            Image(systemName: SettingsIcon.iosSDK.symbol)
                .font(.system(size: min(iconSide, 96) * 0.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: min(iconSide, 96), height: min(iconSide, 96))
                .background(SettingsIcon.iosSDK.color.gradient, in: RoundedRectangle(cornerRadius: min(iconSide, 96) * 0.225, style: .continuous))
                .accessibilityHidden(true)
            Text(title).font(.title2.bold()).multilineTextAlignment(alignment)
            Text(message).multilineTextAlignment(alignment).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: typeSize.isAccessibilitySize ? .leading : .center)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

/// A labelled progress bar with "12 MB of 309 MB" under it.
private struct SDKProgressRow: View {
    let title: String
    let completed: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ProgressView(value: Double(min(completed, max(total, 1))), total: Double(max(total, 1)))
            Text("\(SDKSizes.text(completed)) of \(SDKSizes.text(total))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

enum SDKSizes {
    static func text(_ bytes: Int?) -> String {
        guard let bytes, bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }
}
