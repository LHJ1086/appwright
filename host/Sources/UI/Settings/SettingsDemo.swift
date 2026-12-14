#if DEBUG
import EditRunKit
import Foundation

/// Screenshot scenes for Settings (`-settings-demo <scene>`). Each pushes straight to its screen through
/// `settingsPath`, the way taps would, so a scene needs no scrolling or waiting. Keys and lists are in memory and
/// nothing touches the network or the Keychain.
@MainActor
struct SettingsDemoScenario: ScriptedScenario {
    static let flag = "-settings-demo"

    enum Scene: String, CaseIterable {
        case rootEmpty = "root-empty"
        case rootFilled = "root-filled"
        case keyAnthropicValid = "key-anthropic-valid"
        case keyDeepseekRejected = "key-deepseek-rejected"
        case keyBrave = "key-brave"
        case keyBraveSaved = "key-brave-saved"
        /// The GitHub token screen (Settings › Import › GitHub), with no token saved.
        case keyGitHub = "key-github"
        case customServerEmpty = "custom-server-empty"
        case customServerFilled = "custom-server-filled"
        case customServerErrors = "custom-server-errors"
        /// A saved server whose address no longer passes validation: opens with the error showing, Save disabled.
        case customServerNeedsAttention = "custom-server-needs-attention"
        case signingImported = "signing-imported"
        case signingNotImported = "signing-not-imported"
        /// Not imported yet, with the store that installed Appwright detected (or neither), and the .p12 password prompt.
        case signingStoreSideStore = "signing-store-sidestore"
        case signingStoreAltStore = "signing-store-altstore"
        case signingStoreNone = "signing-store-none"
        case signingP12Password = "signing-p12-password"
        case signingP12Error = "signing-p12-error"
        case developer
        case modelPicker = "model-picker"
        case modelPickerSearch = "model-picker-search"
        case acknowledgements
        /// Release-build behaviour: the Developer row waits for seven taps on the version.
        case settingsLocked = "settings-locked"
        case settingsUnlocked = "settings-unlocked"
        /// The Developer screen with a tool opened as a tap on its row would (share sheet, Build Status, Lab).
        case settingsShareRuns = "settings-share-runs"
        case settingsBuildStatus = "settings-build-status"
        case settingsLab = "settings-lab"
        /// The iOS SDK: the first-launch sheet, a download, two failures, the installed screen and its Settings row.
        case sdkMissing = "sdk-missing"
        case sdkOutdated = "sdk-outdated"
        case sdkDownloading = "sdk-downloading"
        case sdkPaused = "sdk-paused"
        case sdkErrorSession = "sdk-error-session"
        case sdkErrorStorage = "sdk-error-storage"
        case sdkErrorImport = "sdk-error-import"
        case sdkInstalled = "sdk-installed"
        case sdkInstalledRow = "sdk-installed-row"
        case sdkMissingRow = "sdk-missing-row"

        /// No keys, no server: a fresh install.
        var isEmpty: Bool {
            [.rootEmpty, .keyBrave, .customServerEmpty, .customServerErrors, .signingNotImported, .signingStoreSideStore,
             .signingStoreAltStore, .signingStoreNone, .signingP12Password, .signingP12Error].contains(self)
        }

        /// Whether the Developer row is already unlocked (release behaviour); the root scenes keep it hidden.
        var unlocksDeveloper: Bool { ![.rootEmpty, .rootFilled, .settingsLocked].contains(self) }

        var path: [SettingsDestination] {
            switch self {
            case .rootEmpty, .rootFilled, .settingsLocked, .settingsUnlocked: []
            case .keyAnthropicValid: [.key(.anthropic)]
            case .keyDeepseekRejected: [.key(.provider(.deepseek))]
            case .keyBrave, .keyBraveSaved: [.key(.braveSearch)]
            case .keyGitHub: [.gitHub]
            case .customServerEmpty, .customServerFilled, .customServerNeedsAttention: [.customServer(preset: nil)]
            case .customServerErrors:
                [.customServer(preset: CustomEndpointDraft(name: "Office server", url: "http://203.0.113.7:11434/v1", format: .openAIChat,
                                                           contextWindow: "lots"))]
            case .signingImported, .signingNotImported, .signingStoreSideStore, .signingStoreAltStore, .signingStoreNone,
                 .signingP12Password, .signingP12Error: [.signingRuntime]
            case .developer, .settingsShareRuns, .settingsLab: [.developer]
            case .settingsBuildStatus: [.developer, .buildStatus]
            case .modelPicker: [.model(query: "")]
            case .modelPickerSearch: [.model(query: "gpt")]
            case .acknowledgements: [.acknowledgements]
            case .sdkMissing: []
            case .sdkInstalledRow, .sdkMissingRow: [.signingRuntime]
            case .sdkOutdated, .sdkDownloading, .sdkPaused, .sdkErrorSession, .sdkErrorStorage, .sdkErrorImport, .sdkInstalled:
                [.signingRuntime, .iosSDK]
            }
        }

        /// What the iOS SDK model shows in this scene; nil for the scenes that aren't about it.
        var sdkPhase: SDKSetupModel.Phase? {
            switch self {
            case .sdkMissing, .sdkMissingRow: .missing
            case .sdkOutdated: .outdated(version: "27.1")
            case .sdkDownloading: .downloading(completed: 131_000_000, total: 308_694_968, isPaused: false)
            case .sdkPaused: .downloading(completed: 212_000_000, total: 308_694_968, isPaused: true)
            case .sdkErrorSession: .failed(.download(.sessionExpired))
            case .sdkErrorStorage: .failed(.download(.insufficientStorage(needed: 463_042_452, available: 118_400_000)))
            case .sdkErrorImport: .failed(.importing(.checksumMismatch("System/Library/Frameworks/UIKit.framework/UIKit.tbd"), version: SDKCatalog.iphoneos[0].sdkVersion))
            case .sdkInstalled, .sdkInstalledRow: .installed(version: SDKCatalog.iphoneos[0].sdkVersion /* TODO(multi-sdk B) */, bytes: 83_102_740)
            default: nil
            }
        }
    }

    let scene: Scene
    let settings: AgentSettingsModel
    let developerTools: DeveloperToolsGate
    let openProjectID: UUID? = nil
    /// The first-launch sheet scene opens over the home screen instead of Settings.
    var opensAgentSettings: Bool { scene != .sdkMissing }
    var settingsPath: [SettingsDestination] { scene.path }

    var signingDemo: SigningRuntimeSnapshot? {
        var snapshot = SigningRuntimeSnapshot(hasCertificate: false, teamId: nil, isRuntimeInstalled: true)
        switch scene {
        case .signingStoreSideStore: snapshot.installingStore = .sideStore
        case .signingStoreAltStore: snapshot.installingStore = .altStore
        case .signingP12Password:
            snapshot.installingStore = .altStore
            snapshot.demoPrompt = P12PromptDemo(fileName: "Appwright Certificate.p12")
        case .signingP12Error:
            snapshot.installingStore = .altStore
            snapshot.demoPrompt = P12PromptDemo(fileName: "Appwright Certificate.p12",
                                                error: CertificateImportRejection.openP12.localizedDescription)
        default:
            guard !scene.isEmpty else { break }
            snapshot = SigningRuntimeSnapshot(hasCertificate: true, teamId: "ABCDE12345", isRuntimeInstalled: true,
                                              importMessage: "Certificate imported (team ABCDE12345).")
        }
        snapshot.demoScrollsToEnd = [.sdkInstalledRow, .sdkMissingRow].contains(scene)
        return snapshot
    }

    var opensDeveloperTool: DeveloperTool? {
        switch scene {
        case .settingsShareRuns: .shareRuns
        case .settingsLab: .lab
        default: nil
        }
    }

    func drive(_ model: ProjectEditorModel, showStatus: @escaping () -> Void) async {}

    /// The iOS SDK library for an SDK scene, in memory: nothing is downloaded or read from disk.
    /// `-sdk-missing` alongside another demo (the editor) shows that screen without the SDK.
    static func sdkSetup(_ args: [String]) -> SDKLibrary? {
        let scene = fromLaunchArguments(args)?.scene
        guard let phase = scene?.sdkPhase ?? (args.contains("-sdk-missing") ? .missing : nil) else { return nil }
        let nowhere = FileManager.default.temporaryDirectory.appendingPathComponent("sdk-demo-\(UUID().uuidString)")
        let pin = SDKCatalog.iphoneos[0] // TODO(multi-sdk B)
        let catalog = SDKCatalog.Catalog(pins: [pin])
        let loader = SDKIndexLoader(bundled: FileIndexSource(url: nowhere), remote: nil, pin: pin)
        let sizes = SDKSetupModel.Sizes(download: 308_694_968, installed: 83_102_740,
                                        xipURL: URL(string: "https://download.developer.apple.com/Developer_Tools/Xcode_27.2/Xcode_27.2.xip")!)
        let library = SDKLibrary(
            catalog: catalog, locator: SDKLocator(sdkRoot: nowhere, bundleResources: nowhere, catalog: catalog), buildPlatform: .device,
            defaults: SDKDefaults(storage: UserDefaults(suiteName: "sdk-demo-\(UUID().uuidString)")!, catalog: catalog),
            makeInstaller: { _, session in SDKInstaller.live(loader: loader, session: session, sdkRoot: nowhere) },
            loadSizes: { _ in sizes }, phases: [pin.sdkVersion: phase])
        if scene == .sdkMissing { library.isPresentingSetup = true }
        return library
    }

    static func fromLaunchArguments(_ args: [String]) -> SettingsDemoScenario? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count, let scene = Scene(rawValue: args[index + 1]) else {
            return nil
        }
        return SettingsDemoScenario(scene: scene)
    }

    private init(scene: Scene) {
        self.scene = scene
        developerTools = Self.gate(unlocked: scene.unlocksDeveloper)
        let filled = !scene.isEmpty
        let keys: [ModelProvider: String] = filled ? [.openai: "sk-proj-demo1234", .deepseek: "sk-demo5678", .openrouter: "sk-or-demo9012"] : [:]
        let custom: CustomEndpointConfig? = filled ? (scene == .customServerNeedsAttention ? SettingsDemoData.needsAttention : SettingsDemoData.custom) : nil
        let lists = DemoModelLists(now: Date(), cache: filled ? SettingsDemoData.cache : [:])
        let providers = ProvidersSettingsModel(keyStore: { provider in MemoryKeyStore(key: keys[provider]) }, lists: lists,
                                               customStore: DemoCustomStore(custom))
        let models = SettingsDemoData.models.merging(custom.map { [.custom: [$0.model]] } ?? [:]) { a, _ in a }
        let hasSearchKey = filled || scene == .keyBraveSaved
        settings = AgentSettings.demo(key: filled ? "sk-ant-api03-demo1234" : nil, model: models[.anthropic]?.first,
                                      searchKey: hasSearchKey ? "BSA-demo-1234567890" : nil, providerKeys: keys, models: models,
                                      custom: custom, providers: providers)
        guard filled else { return }
        let settings = settings
        Task {
            // The checks a person would have run: Anthropic passes, DeepSeek rejects, OpenRouter is offline with a cached list.
            await settings.testKey(draft: "")
            await providers.check(.openai)
            await providers.check(.deepseek)
            await providers.check(.openrouter)
        }
    }

    /// The Developer row's gate. A private defaults domain, wiped each launch, so the scenes never touch (or read) the
    /// app's own unlock.
    private static func gate(unlocked: Bool) -> DeveloperToolsGate {
        let suite = "studio.blackpaw.appwright.settings-demo"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let gate = DeveloperToolsGate(storage: defaults, isAlwaysVisible: false)
        if unlocked { (0..<DeveloperToolsGate.tapsToUnlock).forEach { _ in gate.registerVersionTap() } }
        return gate
    }
}

/// The demo's lists: cached entries per provider, and what a check returns (DeepSeek rejects its key; OpenRouter is
/// offline, so its cached list stays in use).
actor DemoModelLists: ModelListStoring {
    nonisolated let now: Date
    nonisolated let cache: [String: [ModelListEntry]]

    init(now: Date, cache: [String: [ModelListEntry]]) { self.now = now; self.cache = cache }

    nonisolated func cached(_ endpoint: ProviderEndpoint) -> (entries: [ModelListEntry], fetchedAt: Date)? {
        cache[endpoint.cacheKey].map { ($0, now.addingTimeInterval(-3 * 3600)) }
    }

    func refreshIfStale(_ endpoint: ProviderEndpoint, key: String) async -> ModelListState { await forceRefresh(endpoint, key: key) }

    func forceRefresh(_ endpoint: ProviderEndpoint, key: String) async -> ModelListState {
        let old = cached(endpoint)
        switch endpoint.provider {
        case .deepseek: return ModelListState(entries: old?.entries ?? [], fetchedAt: old?.fetchedAt, outcome: .invalid)
        case .openrouter:
            return ModelListState(entries: old?.entries ?? [], fetchedAt: old?.fetchedAt,
                                  outcome: .failed("The Internet connection appears to be offline."))
        default: return ModelListState(entries: old?.entries ?? [], fetchedAt: now, outcome: .fetched)
        }
    }

    func remove(_ endpoint: ProviderEndpoint) {}
}

final class DemoCustomStore: CustomEndpointStoring, @unchecked Sendable {
    private var config: CustomEndpointConfig?
    init(_ config: CustomEndpointConfig?) { self.config = config }
    func load() -> CustomEndpointConfig? { config }
    func save(_ config: CustomEndpointConfig?) { self.config = config }
}

enum SettingsDemoData {
    static let custom = CustomEndpointConfig(name: "Mac Studio", baseURL: URL(string: "http://studio.local:11434/v1")!,
                                             format: .openAIChat, modelID: "qwen3-coder:30b")

    /// Saved before plain http was limited to local networks, so it fails validation today.
    static let needsAttention = CustomEndpointConfig(name: "Office server", baseURL: URL(string: "http://203.0.113.7:11434/v1")!,
                                                     format: .openAIChat, modelID: "llama3.1:8b")

    static let openAI = ["gpt-5.5", "gpt-5.4", "gpt-5-mini", "o3"]
    static let deepSeek = ["deepseek-v4-pro", "deepseek-flash"]
    static let openRouter: [(String, String)] = [
        ("anthropic/claude-opus-5.5", "Anthropic: Claude Opus 5.5"), ("anthropic/claude-sonnet-5.5", "Anthropic: Claude Sonnet 5.5"),
        ("openai/gpt-5.5", "OpenAI: GPT-5.5"), ("openai/gpt-5-mini", "OpenAI: GPT-5 Mini"),
        ("google/gemini-3-pro", "Google: Gemini 3 Pro"), ("google/gemini-3-flash", "Google: Gemini 3 Flash"),
        ("deepseek/deepseek-v4-pro", "DeepSeek: V4 Pro"), ("qwen/qwen3-coder", "Qwen: Qwen3 Coder"),
        ("qwen/qwen3-235b", "Qwen: Qwen3 235B"), ("mistralai/devstral-2", "Mistral: Devstral 2"),
        ("mistralai/mistral-large-3", "Mistral: Mistral Large 3"), ("x-ai/grok-5", "xAI: Grok 5"),
        ("moonshotai/kimi-k3", "MoonshotAI: Kimi K3"), ("z-ai/glm-5", "Z.ai: GLM 5"),
        ("meta-llama/llama-4-maverick", "Meta: Llama 4 Maverick"), ("openai/gpt-oss-120b", "OpenAI: gpt-oss-120b"),
    ]

    static var cache: [String: [ModelListEntry]] {
        [ProviderEndpoint.openAI.cacheKey: openAI.map { ModelListEntry(id: $0) },
         ProviderEndpoint.deepSeek.cacheKey: deepSeek.map { ModelListEntry(id: $0) },
         ProviderEndpoint.openRouter.cacheKey: openRouter.map { ModelListEntry(id: $0.0, displayName: $0.1) }]
    }

    static var models: [ModelProvider: [AgentModel]] {
        [.anthropic: [DemoModelID.opus, DemoModelID.sonnet, DemoModelID.haiku].map { ModelMetadataTable.resolve(provider: .anthropic, id: $0) },
         .openai: openAI.map { ModelMetadataTable.resolve(provider: .openai, id: $0) },
         .deepseek: deepSeek.map { ModelMetadataTable.resolve(provider: .deepseek, id: $0) },
         .openrouter: openRouter.map { ModelMetadataTable.resolve(provider: .openrouter, id: $0.0,
                                                                   listEntry: ModelListEntry(id: $0.0, displayName: $0.1)) }]
    }
}
#endif
