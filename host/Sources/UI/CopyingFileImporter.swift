import EditRunKit
import os
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Why a pick couldn't start: there was no screen to present the picker on.
enum CopyingFileImporterError: LocalizedError {
    case noPresenter

    var errorDescription: String? { "There was no screen to show the file picker on." }
}

extension View {
    /// A file picker that hands back a local copy of the chosen file (`asCopy: true`) instead of a security-scoped
    /// link. SwiftUI's `.fileImporter` returns links, and on sideloaded installs re-signed by KSign, Feather and
    /// similar the picker opens but won't select a file. The copy lands in tmp: whoever reads it deletes it
    /// (`PickedCopy.discard`). Cancelling calls nothing. The result is delivered only after the picker has finished
    /// dismissing, so a sheet raised from the handler isn't dropped mid-transition.
    func copyingFileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType],
                             onCompletion: @escaping (Result<URL, Error>) -> Void) -> some View {
        modifier(CopyingFileImporter(isPresented: isPresented, allowedContentTypes: allowedContentTypes,
                                     allowsMultipleSelection: false) { result in
            onCompletion(result.flatMap { urls in urls.first.map { .success($0) } ?? .failure(CocoaError(.fileNoSuchFile)) })
        })
    }

    /// The multi-selection form: one result carrying every chosen copy.
    func copyingFileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType], allowsMultipleSelection: Bool,
                             onCompletion: @escaping (Result<[URL], Error>) -> Void) -> some View {
        modifier(CopyingFileImporter(isPresented: isPresented, allowedContentTypes: allowedContentTypes,
                                     allowsMultipleSelection: allowsMultipleSelection, onCompletion: onCompletion))
    }
}

struct CopyingFileImporter: ViewModifier {
    @Binding var isPresented: Bool
    let allowedContentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onCompletion: (Result<[URL], Error>) -> Void

    func body(content: Content) -> some View {
        content.background {
            CopyingFilePicker(isPresented: $isPresented, allowedContentTypes: allowedContentTypes,
                              allowsMultipleSelection: allowsMultipleSelection, onCompletion: onCompletion)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

/// A picker whose `viewDidDisappear` reports that dismissal has finished.
private final class CopyingDocumentPicker: UIDocumentPickerViewController {
    var onDidDisappear: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Only a real dismissal: a sheet presented over the picker also disappears it for a moment.
        if isBeingDismissed || presentingViewController == nil { onDidDisappear?() }
    }
}

private struct CopyingFilePicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let allowedContentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onCompletion: (Result<[URL], Error>) -> Void

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host = host
        context.coordinator.sync()
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        /// The wait for a transition in the way: the Files menu item or a sheet may still be closing.
        static let retryInterval: Duration = .milliseconds(30)
        static let maxRetries = 100
        private static let log = Logger(subsystem: "studio.blackpaw.appwright", category: "file-picker")

        var parent: CopyingFilePicker
        weak var host: UIViewController?
        private var picker: CopyingDocumentPicker?
        /// What the picker reported: the copies, or empty for a cancel. nil until it reports. For `asCopy` the system
        /// may dismiss the picker before it finishes copying and calls back, so delivery waits for both.
        private var outcome: [URL]?
        private var isDismissed = false
        private var retry: Task<Void, Never>?

        init(parent: CopyingFilePicker) { self.parent = parent }

        func sync() {
            if parent.isPresented {
                guard picker == nil, retry == nil else { return }
                retry = Task { [weak self] in await self?.presentWhenReady() }
            } else if let picker, picker.presentingViewController != nil {
                if outcome == nil { outcome = [] }
                picker.dismiss(animated: true)
            } else {
                retry?.cancel()
                retry = nil
            }
        }

        private func presentWhenReady() async {
            for _ in 0..<Self.maxRetries {
                if Task.isCancelled { return }
                if let top = Self.presenter(from: host) {
                    retry = nil
                    return show(on: top)
                }
                try? await Task.sleep(for: Self.retryInterval)
            }
            retry = nil
            Self.log.error("no view controller to present the file picker on")
            parent.isPresented = false
            parent.onCompletion(.failure(CopyingFileImporterError.noPresenter))
        }

        private func show(on top: UIViewController) {
            let picker = CopyingDocumentPicker(forOpeningContentTypes: parent.allowedContentTypes, asCopy: true)
            picker.allowsMultipleSelection = parent.allowsMultipleSelection
            picker.delegate = self
            picker.onDidDisappear = { [weak self, weak picker] in
                guard let self, let picker, picker === self.picker else { return }
                self.isDismissed = true
                self.finishIfReady()
            }
            self.picker = picker
            outcome = nil
            isDismissed = false
            top.present(picker, animated: true)
            picker.presentationController?.delegate = self
        }

        /// The topmost view controller that is settled enough to present from, or nil to try again shortly.
        static func presenter(from host: UIViewController?) -> UIViewController? {
            guard var top = host?.view.window?.rootViewController else { return nil }
            while let next = top.presentedViewController { top = next }
            let isSettled = !top.isBeingPresented && !top.isBeingDismissed && !top.isMovingToParent
            return isSettled ? top : nil
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            outcome = urls
            finishIfReady()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            outcome = []
            finishIfReady()
        }

        /// A swipe-down dismissal reports nothing else.
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if outcome == nil { outcome = [] }
            finishIfReady()
        }

        /// Picked, cancelled or swiped away, and gone from the screen: close the binding, then report what was chosen.
        private func finishIfReady() {
            guard isDismissed, let urls = outcome, picker != nil else { return }
            picker = nil
            outcome = nil
            parent.isPresented = false
            guard !urls.isEmpty else { return }
            parent.onCompletion(.success(urls))
        }
    }
}
