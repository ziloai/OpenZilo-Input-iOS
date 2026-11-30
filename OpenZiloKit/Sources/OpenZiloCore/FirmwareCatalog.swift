import Foundation
import LibOpenZilo
import Observation

public enum FirmwareFailure: Equatable, Sendable {
    case check, download, verification
}

public struct FirmwareMetadata: Equatable, Sendable {
    public let version: String
    public let model: String
    public let sourceVersions: [String]

    public init(version: String, model: String, sourceVersions: [String]) {
        self.version = version
        self.model = model
        self.sourceVersions = sourceVersions
    }
}

public struct PreparedFirmware: Equatable, Sendable {
    public let bytes: Data
    public let metadata: FirmwareMetadata
}

public struct FirmwareCatalogState: Equatable {
    public var releases: [FirmwareRelease] = []
    public var selected: FirmwareRelease?
    public var prepared: PreparedFirmware?
    public var checking = false
    public var downloading = false
    public var verifying = false
    public var failure: FirmwareFailure?

    public init(releases: [FirmwareRelease] = [], selected: FirmwareRelease? = nil, prepared: PreparedFirmware? = nil) {
        self.releases = releases
        self.selected = selected
        self.prepared = prepared
    }
}

/// Verifies a downloaded bundle against the pinned production key and the selected release.
public func verifyFirmwareBundle(_ bytes: Data, for release: FirmwareRelease) throws -> FirmwareMetadata {
    let bundle = try inspectFirmwareBundle(bundle: bytes, trustedPublicKey: firmwarePublicKey)
    guard bundle.profile == "production", bundle.version == release.version else {
        throw RingError.message("Firmware bundle does not match the selected production release")
    }
    return FirmwareMetadata(version: bundle.version, model: bundle.model, sourceVersions: bundle.sourceVersions)
}

/// Firmware versions available for download. Checking and selecting never download firmware;
/// downloads start only on request. Port of Connect's `FirmwareCatalog`.
@MainActor
@Observable
public final class FirmwareCatalog {
    public private(set) var state = FirmwareCatalogState()

    @ObservationIgnored private let fetchReleases: () async throws -> [FirmwareRelease]
    @ObservationIgnored private let fetchFirmware: (FirmwareRelease) async throws -> Data
    @ObservationIgnored private let verify: @Sendable (Data, FirmwareRelease) throws -> FirmwareMetadata
    @ObservationIgnored private var checkingTask: Task<Void, Never>?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var checkedAt: Date?

    public init(
        fetchReleases: (() async throws -> [FirmwareRelease])? = nil,
        fetchFirmware: ((FirmwareRelease) async throws -> Data)? = nil,
        verify: @escaping @Sendable (Data, FirmwareRelease) throws -> FirmwareMetadata = { try verifyFirmwareBundle($0, for: $1) }
    ) {
        let repository = FirmwareRepository()
        self.fetchReleases = fetchReleases ?? { try await repository.releases() }
        self.fetchFirmware = fetchFirmware ?? { try await repository.download($0) }
        self.verify = verify
    }

    /// Refreshes at most every 15 minutes.
    public func load() {
        if let checkedAt, Date().timeIntervalSince(checkedAt) < 900 { return }
        refresh()
    }

    public func refresh() {
        guard checkingTask == nil else { return }
        downloadTask?.cancel()
        downloadTask = nil
        state.checking = true
        state.downloading = false
        state.verifying = false
        state.failure = nil
        checkingTask = Task { [weak self] in
            guard let self else { return }
            defer { self.checkingTask = nil }
            do {
                let releases = try await self.fetchReleases()
                let previous = self.state
                let selected = releases.first { $0.id == previous.selected?.id } ?? releases.first
                self.state = FirmwareCatalogState(
                    releases: releases, selected: selected,
                    prepared: previous.selected == selected ? previous.prepared : nil
                )
                self.checkedAt = Date()
            } catch {
                if error is CancellationError { return }
                self.state.checking = false
                self.state.failure = .check
            }
        }
    }

    public func select(_ release: FirmwareRelease) {
        guard !state.checking, state.releases.contains(release), state.selected != release else { return }
        downloadTask?.cancel()
        downloadTask = nil
        state.selected = release
        state.prepared = nil
        state.downloading = false
        state.verifying = false
        state.failure = nil
    }

    public func download() {
        let current = state
        guard let release = current.selected, !current.checking, !current.downloading, current.prepared == nil else { return }
        state.downloading = true
        state.verifying = false
        state.failure = nil
        let verify = self.verify
        downloadTask = Task { [weak self] in
            guard let self else { return }
            let bytes: Data
            do {
                bytes = try await self.fetchFirmware(release)
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                self.state.downloading = false
                self.state.failure = .download
                return
            }
            guard !Task.isCancelled else { return }
            self.state.verifying = true
            do {
                let metadata = try await Task.detached(priority: .userInitiated) { try verify(bytes, release) }.value
                guard !Task.isCancelled else { return }
                self.state.prepared = PreparedFirmware(bytes: bytes, metadata: metadata)
                self.state.downloading = false
                self.state.verifying = false
            } catch {
                if Task.isCancelled { return }
                self.state.downloading = false
                self.state.verifying = false
                self.state.failure = .verification
            }
        }
    }

    public func retry() {
        if state.failure == .check || state.selected == nil { refresh() } else { download() }
    }
}
