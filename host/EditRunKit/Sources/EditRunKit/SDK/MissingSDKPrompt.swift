import Foundation

/// What to ask when a project's SDK isn't installed: download it, or move the project to the default SDK.
/// Only actions that can succeed are offered.
public struct MissingSDKPrompt: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case download(String)
        case useDefault(String)
    }

    public let title: String
    /// Extra explanation, when the plain two-action prompt would mislead.
    public let message: String?
    public let actions: [Action]

    /// Nil when the project's SDK is installed.
    public static func resolve(projectVersion: String, installed: [String], catalog: SDKCatalog.Catalog,
                               defaultVersion: String, sdkName: String = "iphoneos") -> MissingSDKPrompt? {
        guard !installed.contains(projectVersion) else { return nil }
        let isCataloged = catalog.pin(sdkName: sdkName, version: projectVersion) != nil
        var actions: [Action] = []
        if isCataloged { actions.append(.download(projectVersion)) }
        if defaultVersion != projectVersion { actions.append(.useDefault(defaultVersion)) }
        return MissingSDKPrompt(title: "This project uses the iOS \(projectVersion) SDK",
                                message: isCataloged ? nil : "This version of Appwright can't download that SDK.",
                                actions: actions)
    }

    /// The settings after `action`: `useDefault` writes that version in; `download` changes nothing.
    public static func apply(_ action: Action, to settings: BuildSettings) -> BuildSettings {
        switch action {
        case .download: settings
        case let .useDefault(version): settings.withSDKVersion(version)
        }
    }
}
