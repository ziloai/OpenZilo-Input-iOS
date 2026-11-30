import Foundation
import Observation
import OpenZiloSpeech
#if compiler(>=6.2)
import Speech
#endif
import os

private let engineLog = Logger(subsystem: "com.openzilo.connect", category: "SpeechEngine")

enum SpeechEngineKind: String {
    /// sherpa-onnx models downloaded by the app (SenseVoice + streaming Zipformer).
    case local
    /// Apple's on-device `SpeechAnalyzer` (iOS 26).
    case system
}

/// Languages offered for the system engine. SenseVoice detects the language itself; Apple's
/// models need one picked up front.
enum SystemSpeechLanguage: String, CaseIterable, Identifiable {
    case mandarin = "zh-CN"
    case english = "en-US"
    case cantonese = "yue-CN"

    var id: String { rawValue }
    var titleKey: String {
        switch self {
        case .mandarin: return "system_speech_language_mandarin"
        case .english: return "system_speech_language_english"
        case .cantonese: return "system_speech_language_cantonese"
        }
    }
}

/// Which recognizer dictation uses, and the state of Apple's on-device model for it.
@MainActor
@Observable
final class SpeechEngineSettings {
    enum SystemStage: Equatable {
        case checking
        /// Neither Apple module supports the language on this device.
        case unsupported
        case notInstalled
        case downloading
        case ready
        case failed
    }

    private(set) var engine: SpeechEngineKind
    private(set) var language: SystemSpeechLanguage
    private(set) var systemStage: SystemStage = .checking
    private(set) var downloadProgress: Double = 0
    /// Which Apple module and locale will be used, for display.
    private(set) var systemDetail = ""
    /// The system engine, present once its model is installed.
    private(set) var systemEngine: (any SpeechEngine)?

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    private static let engineKey = "speech-engine"
    private static let languageKey = "system-speech-language"

    /// True when this build and OS can run `SpeechAnalyzer` (Xcode 26 SDK and iOS 26).
    static var systemAvailable: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { return true }
        #endif
        return false
    }

    init() {
        let stored = UserDefaults.standard.string(forKey: Self.engineKey).flatMap(SpeechEngineKind.init(rawValue:))
        engine = Self.systemAvailable ? (stored ?? .local) : .local
        language = UserDefaults.standard.string(forKey: Self.languageKey).flatMap(SystemSpeechLanguage.init(rawValue:)) ?? .mandarin
        refreshSystem()
    }

    func setEngine(_ value: SpeechEngineKind) {
        guard value != engine, value == .local || Self.systemAvailable else { return }
        engine = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.engineKey)
        refreshSystem()
    }

    func setLanguage(_ value: SystemSpeechLanguage) {
        guard value != language else { return }
        language = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.languageKey)
        downloadTask?.cancel()
        refreshSystem()
    }

    /// Re-checks whether the system model for the chosen language is installed.
    func refreshSystem() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *) else { return }
        refreshTask?.cancel()
        let language = self.language
        if downloadTask == nil, systemStage != .ready { systemStage = .checking }
        refreshTask = Task { [weak self] in
            guard let transcriber = await SystemTranscriber.resolve(Locale(identifier: language.rawValue)) else {
                guard let self, !Task.isCancelled else { return }
                self.systemEngine = nil
                self.systemDetail = ""
                self.systemStage = .unsupported
                return
            }
            let installed = await transcriber.isInstalled()
            guard let self, !Task.isCancelled, self.language == language else { return }
            let detail = "\(transcriber.name) · \(transcriber.locale.identifier)"
            if installed {
                self.systemStage = .ready
                // Keep the existing engine (and its warm analyzer) when nothing changed.
                if self.systemEngine == nil || self.systemDetail != detail {
                    self.systemEngine = SystemSpeech(transcriber: transcriber)
                    engineLog.info("System speech ready: \(detail, privacy: .public)")
                }
                self.systemDetail = detail
            } else {
                self.systemDetail = detail
                self.systemEngine = nil
                if self.downloadTask == nil { self.systemStage = .notInstalled }
            }
        }
        #endif
    }

    /// Asks the system to download the on-device model for the chosen language.
    func downloadSystemModel() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *), downloadTask == nil else { return }
        let language = self.language
        systemStage = .downloading
        downloadProgress = 0
        downloadTask = Task { [weak self] in
            var failed = false
            do {
                guard let transcriber = await SystemTranscriber.resolve(Locale(identifier: language.rawValue)) else {
                    throw SpeechModelError.engine("This language is not supported on this device")
                }
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber.makeModule()]) {
                    let progress = request.progress
                    let watcher = Task { @MainActor [weak self] in
                        while !Task.isCancelled {
                            self?.downloadProgress = progress.fractionCompleted
                            try? await Task.sleep(nanoseconds: 300_000_000)
                        }
                    }
                    defer { watcher.cancel() }
                    try await request.downloadAndInstall()
                }
            } catch {
                failed = !(error is CancellationError)
                engineLog.error("System speech download failed: \(error.localizedDescription, privacy: .public)")
            }
            guard let self else { return }
            self.downloadTask = nil
            if failed {
                self.systemStage = .failed
            } else {
                self.refreshSystem()
            }
        }
        #endif
    }
}
