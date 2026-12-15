import Foundation

/// Downloads, verifies and installs one pinned SDK version, beside any others: load the index, check
/// storage, plan the requests (skipping what the journal says is done), fetch, commit. `pause` stops and keeps the journal; `cancel` also deletes the staging dir.
public actor SDKInstaller {
    public struct Progress: Equatable, Sendable {
        public enum Phase: Equatable, Sendable { case preparing, downloading, installing, installed }
        public let completedBytes: Int
        public let totalBytes: Int
        public let phase: Phase
    }

    /// Latest progress; finishes when the SDK is installed or the install is cancelled.
    public nonisolated let progress: AsyncStream<Progress>
    private let progressSink: AsyncStream<Progress>.Continuation

    private let loader: SDKIndexLoader
    /// The SDK's Swift Testing component (guest tests D3); fetched with the SDK, or on its own for an SDK installed before it.
    private let testingLoader: SDKIndexLoader?
    private let session: any AppleSessionProvider
    private let transport: any RangeTransport
    private let sdkRoot: URL
    private let freeSpace: any FreeSpaceProvider
    private let fileSystem: any SDKFileSystem
    private let config: SDKDownloadConfig
    private let xipURL: URL?
    private let toolchain: ToolchainGate
    private var current: Task<Void, Error>?

    init(loader: SDKIndexLoader, testingLoader: SDKIndexLoader? = nil, session: any AppleSessionProvider, transport: any RangeTransport, sdkRoot: URL,
         freeSpace: any FreeSpaceProvider = VolumeFreeSpace(), fileSystem: any SDKFileSystem = LocalFileSystem(),
         config: SDKDownloadConfig = .platformDefault, xipURL: URL? = nil, toolchain: ToolchainGate = .unguarded) {
        (progress, progressSink) = AsyncStream.makeStream(of: Progress.self, bufferingPolicy: .bufferingNewest(1))
        self.loader = loader
        self.testingLoader = testingLoader
        self.session = session
        self.transport = transport
        self.sdkRoot = sdkRoot
        self.freeSpace = freeSpace
        self.fileSystem = fileSystem
        self.config = config
        self.xipURL = xipURL
        self.toolchain = toolchain
    }

    /// The production wiring: URLSession Range requests and the volume's free space.
    public static func live(loader: SDKIndexLoader, testingLoader: SDKIndexLoader? = nil, session: any AppleSessionProvider, sdkRoot: URL,
                            config: SDKDownloadConfig = .platformDefault, xipURL: URL? = nil, cookieScope: CookieScope = .appleDownloads,
                            toolchain: ToolchainGate = .unguarded) -> SDKInstaller {
        SDKInstaller(loader: loader, testingLoader: testingLoader, session: session, transport: URLSessionRangeTransport(cookieScope: cookieScope), sdkRoot: sdkRoot,
                     config: config, xipURL: xipURL, toolchain: toolchain)
    }

    private var area: StagingArea {
        StagingArea(sdkRoot: sdkRoot, sdkName: loader.pin.sdkName, sdkVersion: loader.pin.sdkVersion, fileSystem: fileSystem)
    }

    /// Runs (or joins) the install; throws `SDKDownloadError`. Anything already installed from its pinned index is
    /// kept unless `refetch` asks for all of it again.
    public func start(refetch: Bool = false) async throws {
        let task = current ?? Task { try await install(refetch: refetch) }
        current = task
        defer { current = nil }
        do { try await task.value } catch { throw Self.userError(error) }
    }

    /// Installs from a slice zip made on a Mac; throws `SDKImportError`. Not resumable: a
    /// failure leaves nothing behind.
    public func importSlice(from zipURL: URL) async throws -> SliceImportReport {
        do {
            return try await runImport(zipURL)
        } catch {
            try? area.discard()
            throw Self.importError(error)
        }
    }

    public func pause() { current?.cancel() }

    public func cancel() async throws {
        let task = current
        task?.cancel()
        _ = try? await task?.value
        try area.discard()
        try area.testing.discard()
        progressSink.finish()
    }

    /// Removes the SDK while holding the toolchain lock, so no build is reading it or can start
    /// halfway through. Throws `SDKDeleteError.buildInProgress`, touching nothing, while a build runs.
    public func delete() async throws {
        let area = area
        var failure: Error?
        let ran = toolchain.runExclusive {
            do {
                try area.trashInstalled()
                try area.testing.trashInstalled()
                try area.emptyTrash()
            } catch {
                failure = error
            }
        }
        guard ran else { throw SDKDeleteError.buildInProgress }
        if let failure { throw failure }
    }

    /// Removes replaced SDKs once no build is reading them.
    public func emptyTrashIfIdle() throws { if !toolchain.isBusy() { try area.emptyTrash() } }

    /// One component to fetch: its index, where it stages and installs, and the requests still to make.
    private struct Part {
        let index: SDKIndex
        let area: StagingArea
        let pin: SDKCatalog.Pin
        let plan: [RangeRequest]
        var remaining: Int { plan.reduce(0) { $0 + $1.byteCount } }
    }

    /// The SDK and its Testing component, skipping any already installed from its pinned index, so an SDK installed
    /// before Testing existed tops up only Testing (D2).
    private func pendingParts(refetch: Bool) async throws -> [Part] {
        var parts: [Part] = []
        for (loader, area) in [(loader, area), testingLoader.map { ($0, area.testing) }].compactMap({ $0 }) {
            guard try refetch || area.installedManifest()?.indexSHA256 != loader.pin.indexSHA256 else { continue }
            let index = try await loadIndex(loader)
            parts.append(Part(index: index, area: area, pin: loader.pin, plan: FetchPlan.make(index: index, journal: try area.loadJournal())))
        }
        return parts
    }

    private func install(refetch: Bool) async throws {
        let parts = try await pendingParts(refetch: refetch)
        let total = parts.reduce(0) { $0 + $1.index.totals.downloadBytes }
        let remaining = parts.reduce(0) { $0 + $1.remaining }
        progressSink.yield(Progress(completedBytes: max(total - remaining, 0), totalBytes: total, phase: .preparing))
        try StorageCheck.ensureSpace(forDownload: remaining, at: sdkRoot, provider: freeSpace)
        let counter = ProgressCounter(done: max(total - remaining, 0), total: total) { [progressSink] in progressSink.yield($0) }
        if !parts.isEmpty {
            let cookie = try await session.downloadCookie()
            for part in parts { try await fetch(part, cookie: cookie, progress: counter) }
        }
        done(total)
    }

    private func fetch(_ part: Part, cookie: AppleDownloadCookie, progress counter: ProgressCounter) async throws {
        let (index, area) = (part.index, part.area)
        let recorder = JournalRecorder(try area.loadJournal()) { try? area.saveJournal($0) }
        let writer = try StagingEntryWriter(root: try area.prepare(), onCommitted: { recorder.record($0.path) })
        try writer.createDirectoriesAndSymlinks(index.entries)
        do {
            let fetcher = RangeFetcher(transport: transport, url: xipURL ?? index.xip.url, concurrency: config.concurrency,
                                       window: config.window, retry: config.retry)
            try await fetcher.fetch(part.plan, index: index, cookie: cookie, sink: { writer }, progress: counter.add,
                                    resume: { request in
                                        recorder.save()
                                        return FetchPlan.resume(request, index: index, journal: recorder.snapshot())
                                    },
                                    requestDone: { _ in recorder.save() })
        } catch {
            recorder.save()
            throw error
        }
        recorder.save()
        try commit(index, area: area, pin: part.pin, journal: recorder.snapshot())
    }

    private func runImport(_ zipURL: URL) async throws -> SliceImportReport {
        let index = try await loadIndex(loader)
        let total = index.totals.installedBytes
        try StorageCheck.ensureSpace(total, at: sdkRoot, provider: freeSpace)
        let zip = try ZipReader(url: zipURL, limits: ZipReader.Limits(index: index))
        let area = StagingArea(sdkRoot: sdkRoot, sdkName: index.sdkName, sdkVersion: index.sdkVersion, fileSystem: fileSystem)
        try area.discard()
        let recorder = JournalRecorder(InstallJournal()) { _ in }
        let writer = try StagingEntryWriter(root: try area.prepare(), onCommitted: { recorder.record($0.path) })
        try writer.createDirectoriesAndSymlinks(index.entries)
        let counter = ProgressCounter(done: 0, total: total) { [progressSink] in progressSink.yield($0) }
        let ignored = try SliceZipImporter(index: index).run(zip, into: writer, progress: counter.add)
        try commit(index, area: area, pin: loader.pin, journal: recorder.snapshot())
        done(total)
        return SliceImportReport(ignored: ignored)
    }

    private func commit(_ index: SDKIndex, area: StagingArea, pin: SDKCatalog.Pin, journal: InstallJournal) throws {
        guard Set(index.files.map(\.path)).isSubset(of: journal.completed) else { throw SDKDownloadError.corruptDownload }
        try area.commit(SDKManifest(sdkName: index.sdkName, sdkVersion: index.sdkVersion, indexSHA256: pin.indexSHA256,
                                    files: index.totals.files, installedBytes: index.totals.installedBytes))
    }

    private func done(_ total: Int) {
        progressSink.yield(Progress(completedBytes: total, totalBytes: total, phase: .installing))
        if !toolchain.isBusy() { try? area.emptyTrash() }
        progressSink.yield(Progress(completedBytes: total, totalBytes: total, phase: .installed))
        progressSink.finish()
    }

    private func loadIndex(_ loader: SDKIndexLoader) async throws -> SDKIndex {
        do { return try await loader.load() } catch SDKIndexError.unsupportedFormat { throw SDKDownloadError.updateRequired } catch {
            throw SDKDownloadError.indexUnavailable
        }
    }

    static func importError(_ error: Error) -> SDKImportError {
        switch error {
        case let known as SDKImportError: known
        case is ZipReader.Failure, SliceZipImporter.Failure.duplicateEntry: .notASliceZip
        case let SliceZipImporter.Failure.missingFile(path): .missingFile(path)
        case let SliceZipImporter.Failure.oversized(path): .checksumMismatch(path)
        case let StagingError.checksumMismatch(path), let StagingError.transformFailed(path): .checksumMismatch(path)
        case let SDKDownloadError.insufficientStorage(needed, available): .insufficientStorage(needed: needed, available: available)
        case SDKDownloadError.indexUnavailable, SDKDownloadError.updateRequired: .indexUnavailable
        default: .writeFailed
        }
    }

    static func userError(_ error: Error) -> SDKDownloadError {
        switch error {
        case let known as SDKDownloadError: known
        case is CancellationError: .cancelled
        case is StagingError, is PBZXRunDecoder.Failure, is CPIOExtractor.Failure: RangeFetcher.downloadError(error)
        case is URLError: ResponseClassifier.classify(error)
        default: .writeFailed
        }
    }
}

/// Files verified so far; thread-safe, saved after each request and on exit.
final class JournalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Set<String>
    private let persist: (InstallJournal) -> Void

    init(_ journal: InstallJournal, persist: @escaping (InstallJournal) -> Void) {
        completed = journal.completed
        self.persist = persist
    }

    func record(_ path: String) { lock.lock(); completed.insert(path); lock.unlock() }
    func snapshot() -> InstallJournal { lock.lock(); defer { lock.unlock() }; return InstallJournal(completed: completed) }
    func save() { lock.lock(); defer { lock.unlock() }; persist(InstallJournal(completed: completed)) }
}

/// Sums compressed bytes from concurrent requests; reports at most every 256 KB.
final class ProgressCounter: @unchecked Sendable {
    private static let step = 256 << 10
    private let lock = NSLock()
    private var done: Int
    private var reported: Int
    private let total: Int
    private let emit: (SDKInstaller.Progress) -> Void

    init(done: Int, total: Int, emit: @escaping (SDKInstaller.Progress) -> Void) {
        self.done = done; reported = done; self.total = total; self.emit = emit
    }

    func add(_ bytes: Int) {
        lock.lock()
        done += bytes
        let value = min(done, total)
        let due = value - reported >= Self.step || value == total
        if due { reported = value }
        lock.unlock()
        if due { emit(SDKInstaller.Progress(completedBytes: value, totalBytes: total, phase: .downloading)) }
    }
}
