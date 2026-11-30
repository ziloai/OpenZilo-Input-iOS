import Foundation
import Observation
import os

private let modelLog = Logger(subsystem: "com.openzilo.connect", category: "SpeechModels")

public struct SpeechModelState: Equatable {
    public enum Stage: String, Equatable {
        case checking, missing, downloading, verifying, ready, failed
    }

    public var stage: Stage
    public var downloaded: Int64
    public var total: Int64
    public var error: String?

    public init(stage: Stage, downloaded: Int64 = 0, total: Int64 = 0, error: String? = nil) {
        self.stage = stage
        self.downloaded = downloaded
        self.total = total
        self.error = error
    }
}

/// Downloads, verifies and installs the pinned speech models. Downloads use a background
/// `URLSession` so they continue while the app is suspended. Port of Input's `SpeechModels`.
@MainActor
@Observable
public final class SpeechModels {
    public static let backgroundSessionIdentifier = "com.openzilo.connect.speech-models"
    private static let modelFolderName = "sensevoice-int8-v1"

    public private(set) var state = SpeechModelState(stage: .checking)
    public let modelDirectory: URL

    /// Set by the app delegate from `application(_:handleEventsForBackgroundURLSession:...)`.
    @ObservationIgnored public var backgroundEventsCompletion: (() -> Void)?

    @ObservationIgnored private let pendingDirectory: URL
    @ObservationIgnored private let markerURL: URL
    @ObservationIgnored private var downloader: ModelDownloader!
    @ObservationIgnored private var progress: [String: Int64] = [:]
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var targets: [SpeechAsset] = []

    public init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        modelDirectory = support.appendingPathComponent(Self.modelFolderName, isDirectory: true)
        pendingDirectory = support.appendingPathComponent("speech-download", isDirectory: true)
        markerURL = modelDirectory.appendingPathComponent("verified.json")
        for directory in [modelDirectory, pendingDirectory] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
        downloader = ModelDownloader(identifier: Self.backgroundSessionIdentifier, pendingDirectory: pendingDirectory)
        downloader.onProgress = { @Sendable [weak self] name, written in
            Task { @MainActor in self?.receiveProgress(name: name, written: written) }
        }
        downloader.onFinished = { @Sendable [weak self] name, result in
            Task { @MainActor in self?.receiveFinished(name: name, result: result) }
        }
        downloader.onEventsFinished = { @Sendable [weak self] in
            Task { @MainActor in
                self?.backgroundEventsCompletion?()
                self?.backgroundEventsCompletion = nil
            }
        }
        Task { await self.restore() }
    }

    public var isReady: Bool { state.stage == .ready }

    public var missingBytes: Int64 {
        let missing = state.total > 0 ? state.total : speechAssets.reduce(0) { $0 + $1.size }
        return missing
    }

    // MARK: Startup

    private func restore() async {
        let directory = modelDirectory
        let marker = markerURL
        let missing = await Task.detached(priority: .utility) {
            Self.missingAssets(directory: directory, marker: marker)
        }.value
        if missing.isEmpty {
            clearPending()
            state = SpeechModelState(stage: .ready)
            return
        }
        targets = missing
        if let bundled = Bundle.main.url(forResource: Self.modelFolderName, withExtension: nil) {
            downloader.cancelAll()
            do {
                try await Task.detached(priority: .utility) {
                    try Self.install(missing, from: bundled, into: directory, marker: marker, bundled: true)
                }.value
                clearPending()
                state = SpeechModelState(stage: .ready)
            } catch {
                modelLog.error("Bundled model installation failed: \(error.localizedDescription, privacy: .public)")
                fail(error)
            }
            return
        }
        let running = await downloader.runningTaskNames()
        let pendingComplete = missing.filter { pendingFileIsComplete($0) }.map(\.name)
        if !running.isEmpty || !pendingComplete.isEmpty {
            for name in pendingComplete { progress[name] = speechAssets.first { $0.name == name }?.size ?? 0 }
            state = SpeechModelState(stage: .downloading, downloaded: downloadedBytes(), total: totalBytes())
            if running.isEmpty { finishIfComplete() }
        } else {
            state = SpeechModelState(stage: .missing, total: totalBytes())
        }
    }

    nonisolated private static func missingAssets(directory: URL, marker: URL) -> [SpeechAsset] {
        let verified = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: marker))) ?? [:]
        return speechAssets.filter { asset in
            let url = directory.appendingPathComponent(asset.name)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            return size != asset.size || verified[asset.name] != asset.sha256
        }
    }

    // MARK: Actions

    public func download() {
        guard state.stage == .missing || state.stage == .failed else { return }
        let directory = modelDirectory
        let marker = markerURL
        targets = Self.missingAssets(directory: directory, marker: marker)
        guard !targets.isEmpty else {
            state = SpeechModelState(stage: .ready)
            return
        }
        clearPending()
        progress = [:]
        state = SpeechModelState(stage: .downloading, downloaded: 0, total: totalBytes())
        for asset in targets {
            guard let url = asset.url else { continue }
            downloader.start(name: asset.name, url: url)
        }
    }

    public func cancelDownload() {
        guard state.stage == .downloading || state.stage == .verifying else { return }
        verificationTask?.cancel()
        verificationTask = nil
        downloader.cancelAll()
        clearPending()
        progress = [:]
        state = SpeechModelState(stage: .missing, total: totalBytes())
    }

    /// Deletes the installed models (for example to free storage).
    public func removeModels() {
        cancelDownload()
        try? FileManager.default.removeItem(at: modelDirectory)
        try? FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        targets = speechAssets
        state = SpeechModelState(stage: .missing, total: totalBytes())
    }

    // MARK: Download events

    private func receiveProgress(name: String, written: Int64) {
        guard state.stage == .downloading, targets.contains(where: { $0.name == name }) else { return }
        progress[name] = written
        state.downloaded = downloadedBytes()
    }

    private func receiveFinished(name: String, result: Result<Void, Error>) {
        guard state.stage == .downloading, let asset = targets.first(where: { $0.name == name }) else { return }
        switch result {
        case .success:
            progress[name] = asset.size
            state.downloaded = downloadedBytes()
            finishIfComplete()
        case .failure(let error):
            if (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled { return }
            modelLog.error("Model download failed: \(error.localizedDescription, privacy: .public)")
            fail(error)
        }
    }

    private func finishIfComplete() {
        guard state.stage == .downloading, targets.allSatisfy(pendingFileIsComplete) else { return }
        state = SpeechModelState(stage: .verifying, downloaded: totalBytes(), total: totalBytes())
        let targets = self.targets
        let pending = pendingDirectory
        let directory = modelDirectory
        let marker = markerURL
        verificationTask = Task { [weak self] in
            do {
                try await Task.detached(priority: .utility) {
                    try Self.install(targets, from: pending, into: directory, marker: marker)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.clearPending()
                self.state = SpeechModelState(stage: .ready)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.fail(error)
            }
        }
    }

    nonisolated private static func install(
        _ assets: [SpeechAsset], from source: URL, into directory: URL, marker: URL, bundled: Bool = false
    ) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for asset in assets {
            try Task.checkCancellation()
            try verifySpeechArtifact(at: source.appendingPathComponent(bundled ? asset.name : "\(asset.name).download"), asset: asset)
        }
        var verified = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: marker))) ?? [:]
        for asset in assets {
            let destination = directory.appendingPathComponent(asset.name)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            if bundled {
                try manager.copyItem(at: source.appendingPathComponent(asset.name), to: destination)
            } else {
                try manager.moveItem(at: source.appendingPathComponent("\(asset.name).download"), to: destination)
            }
            verified[asset.name] = asset.sha256
        }
        try JSONEncoder().encode(verified).write(to: marker, options: .atomic)
        guard missingAssets(directory: directory, marker: marker).isEmpty else { throw SpeechModelError.incomplete }
    }

    private func fail(_ error: Error) {
        downloader.cancelAll()
        clearPending()
        progress = [:]
        state = SpeechModelState(stage: .failed, error: error.localizedDescription)
    }

    // MARK: Helpers

    private func pendingFileIsComplete(_ asset: SpeechAsset) -> Bool {
        let url = pendingDirectory.appendingPathComponent("\(asset.name).download")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return size == asset.size
    }

    private func totalBytes() -> Int64 { targets.reduce(0) { $0 + $1.size } }

    private func downloadedBytes() -> Int64 {
        targets.reduce(0) { $0 + min(progress[$1.name] ?? 0, $1.size) }
    }

    private func clearPending() {
        let contents = (try? FileManager.default.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in contents { try? FileManager.default.removeItem(at: file) }
    }
}

/// Background `URLSession` wrapper. Delegate callbacks arrive on a private queue.
final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var onProgress: (@Sendable (String, Int64) -> Void)?
    var onFinished: (@Sendable (String, Result<Void, Error>) -> Void)?
    var onEventsFinished: (@Sendable () -> Void)?

    private let pendingDirectory: URL
    private let identifier: String
    private let lock = NSLock()
    private var moved: Set<Int> = []
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }()

    init(identifier: String, pendingDirectory: URL) {
        self.identifier = identifier
        self.pendingDirectory = pendingDirectory
        super.init()
    }

    func start(name: String, url: URL) {
        var request = URLRequest(url: url)
        request.setValue("OpenZiloConnect-iOS/0.1", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)
        task.taskDescription = name
        task.resume()
    }

    func runningTaskNames() async -> [String] {
        let tasks = await session.allTasks
        return tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription)
    }

    func cancelAll() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let name = downloadTask.taskDescription else { return }
        onProgress?(name, totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let name = downloadTask.taskDescription, speechAssets.contains(where: { $0.name == name }) else { return }
        guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else { return }
        // The temporary file is deleted when this method returns, so move it synchronously.
        let destination = pendingDirectory.appendingPathComponent("\(name).download")
        do {
            try FileManager.default.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            _ = lock.withLock { moved.insert(downloadTask.taskIdentifier) }
        } catch {
            modelLog.error("Could not keep downloaded model: \(error.localizedDescription, privacy: .public)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let name = task.taskDescription else { return }
        if let error {
            onFinished?(name, .failure(error))
            return
        }
        let wasMoved = lock.withLock { moved.remove(task.taskIdentifier) != nil }
        if wasMoved {
            onFinished?(name, .success(()))
        } else {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            onFinished?(name, .failure(SpeechModelError.engine("Model download failed (HTTP \(status))")))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onEventsFinished?()
    }
}
