import Foundation

/// A recognizer the dictation pipeline can drive: a streaming session for the live preview and,
/// when `needsFinalPass` is true, a second whole-utterance pass for the final text.
///
/// `LocalSpeech` (sherpa-onnx) uses a light streaming model for the preview and SenseVoice for
/// the final pass. The app's Apple `SpeechAnalyzer` engine produces its final text from the
/// streaming session itself, so it skips the second pass.
public protocol SpeechEngine: AnyObject, Sendable {
    /// True when `recognize` should be run on the whole recording after streaming ends.
    var needsFinalPass: Bool { get }

    /// Loads everything ahead of use. Errors are ignored; real use reports them.
    func prepare() async
    /// Loads what the final pass needs ahead of use. Errors are ignored.
    func prepareFinal() async

    func beginStreaming() async throws
    /// Feeds mono PCM16LE and returns the transcript so far.
    func acceptStreaming(_ pcm: Data, sampleRate: Int) async throws -> String
    /// Ends the session and returns its transcript.
    func finishStreaming() async throws -> String
    func cancelStreaming() async

    /// Recognizes a whole utterance (mono PCM16LE).
    func recognize(_ pcm: Data, sampleRate: Int) async throws -> String

    /// Frees what can be freed; it is reloaded on the next use.
    func release() async
}

extension LocalSpeech: SpeechEngine {
    public var needsFinalPass: Bool { true }
}
