import AVFoundation
import Foundation

/// Captures the iPhone microphone as 16 kHz mono PCM16LE (for the other person's turns).
final class PhoneMicrophone {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// `onAudio` runs on an audio thread with PCM16LE chunks and their 0...1 level.
    func start(onAudio: @escaping (Data, Float) -> Void) throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw NSError(domain: "PhoneMicrophone", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported microphone format"])
        }
        self.converter = converter
        let outputFormat = self.outputFormat
        input.installTap(onBus: 0, bufferSize: 1_600, format: inputFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / inputFormat.sampleRate) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var supplied = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, converted.frameLength > 0, let samples = converted.int16ChannelData else { return }
            let count = Int(converted.frameLength)
            let data = Data(bytes: samples[0], count: count * 2)
            var energy: Float = 0
            for index in 0..<count {
                let value = Float(samples[0][index]) / 32_768
                energy += value * value
            }
            onAudio(data, min((energy / Float(count)).squareRoot() * 5, 1))
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
    }
}
