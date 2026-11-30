import XCTest
@testable import OpenZiloDictation
import OpenZiloCore
import OpenZiloSpeech

private func hexData(_ hex: String) -> Data {
    var bytes: [UInt8] = []
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return Data(bytes)
}

// Synthetic fixtures: twelve 20 ms frames of a 440 Hz tone encoded with libopus at 16 kHz
// (generated the same way as libopenzilo's audio_decode tests). Not recorded from a device.
private let syntheticMonoPackets = [
    "b878723ad6d5f0b01803bbe524d30135304e4d02552176f1c360217813e883a9fae75e50650e14cbcc2d3e93fe929a620255faf792fd33b8e8fb62c708cb3d2ef1d75d84d66fcc594c94abce",
    "b818243820da6f722358243d188544458c3fef6ef937400367a32cecea9442e85d492ce337cfd41312",
    "b82465a646679df00796ddaecb8e6ccd2b826e34e234c0938bb3bb342fc9124e70790fcf52eb6ed0ef",
    "b80cbbb1e1e2a7cf6fcf3c0ef6e8aad471dc5fa2cdcc8296e4020a5616984a0f67da67a1bac5f6",
    "b822108f60f976f868e0bb260b77d01542531bc2d08b88e04675232c61ded346808ae518bfcd301b33299a59af",
    "b80f35ad0424f9b02357bf702d3a9684a2adb1d473f5f42d8beb4ed594eb7255ad4239ce8ca0a6672c55326b658f0e02",
    "b805e8c106d90afb56083cfffa8abaf5c696bf58e02d2a7bd620614b4ea34699e756e409d182ed8a410cb6d3f4c6ded3",
    "b82465a646b754190ae013c0e3c03395023e9b3231c9fa0b90a76297057b4bbb3c332d7b98a4b1c5aeedb5324d77839e",
    "b80cbca142919b8ee4bc46b333f0f245270d30bb9d4877c67a34b3ea63930c06e04f61746423567abc36cf43f73dcbec",
    "b822108f60f976f89a0bafddba23599ce3820a3b7e37c44829e8bf7232822d36871b39111f5e3103ba6007de4b3459af",
    "b80f35ad02bc2ce976945aa95b5b4f7da8319970e79ed306de07ada16bd6ed6c3ac4739d19414cce58aa64d7dc2e8e02",
    "b805e8c107b0c6d3e33fbfe75df35a515f31f3680336b3f51c621e6d59d468d33ceadc82e8c176c520865b69721f5ed3",
].map(hexData)

private let syntheticStereoPackets = [
    "bc773d5b4479314c1f5fdf41c9e8df39a22ea0f267d0a1f87efa805da553bb786acc23c9ca6555c772f9f7664338f20f36528af6cf293205a4d7bb3196c2e62deef6f7438a0ee183f181f9a69bc803a2050541163caa4748c86e5d1a42bc2b352816bf27",
    "bc14496620191d2b31b8d89a1c6ba8b47126c3ffe14acbf9e8a5bb50707443d7fb26385b3df2c6a08603b8d266d7a0c1174ed780c656ca5be27cb016ebc65e67a6150e7a0f922370eab00c324a",
    "bc1827b2d92ef5866e768dc82a1985aea1f7ef6036ced7db4d74e3a778211816a6ae528093cc9d20b99d86db99443dd67fc486f4a0717228111f7c01cc9e7f3219b8e5a74825e3dab3419f6233f0ee27effaa5aff5cc3f5f",
    "bc02178c652e8a37e51de96140e2852cbf9a2c1a33a86177dd24a4cc9a09d708812c40c611d82a6804162ddb4d0d9b491b7a8eb7ac514d3c9e953bde6551e83a94b640b5f932bf967419445d9cd0eb085cc3e97cc3c0ff5a",
    "bc176ba3446500bc856fa87711d12bbc916687bac1fffe0c160ca16fe9add3a77286452e7cfe97904a7d161b6a5206a53d51592ef44bdefe0f8805706f3c87f974d2d4eff303b7555ee465fc0995353f460ffa5cf503365f",
    "bc0284b3552daba916baebcb68433f5a4b34104bb19da76c62d5cc16c1a6b873d8d1f23c1f38d12f07e70fe21926a5cd350e279c054bd792296852ee7f965981964044d48de91c12220d163154e259a47c0f555f5fc0c005",
    "bc005d57e3b7926009d571e177d03f7416cf1d70f51f8c55ea960d0c5cdd185982ed8dbfbd772199df425d8934577b7e1e23cbce522e3975c86c75f32b48138b6f130fae4d373b5e1b43367da42023e1af00f50f0f3ff6a5",
    "bc1827b2d92ef586705cda34aac7d191932fc855a52fa089f477cb1395d797525cecbd81b8e9162a8643bec10fa5253649e144601c459d9695512f803993cfe6432e3969d2097c1c48ba9f6233f0e05b9305a5acf5f03f5f",
    "bc02178c6c2dcff8f08db0b492710af025ed7bb856330449996d32673b34a1a8b52a2ba605bd5b74db6fb09983ad5c5169d4ea6b5ddd94f981f40e70a3670a78ed7c4341ede4646cd06511767343b16fa3fff5f17ebcff5a",
    "bc176ba3446500bc889cbceaa538087bb0f9eb87d58ed6fac93b9f71e2f9d763999c39147a2afa5f41d33b8aff43ba8a092af0265ae60f07c8cf8064d273c87f974d2e8d7faa97555a7a968c0995342cd450a55cf50f365f",
    "bc0284b3552daba916ab588f7711dde35895bbe985e89062a9f26544ca30c045a2268482587ea944467170e329945f3d99e44243cc37c527c5a164a8aa7c83032c8089a8f3d23824441a2c62a9c4a2d98dfaafafafc0c005",
    "bc005d57e3b7926017d3bdf17d50cc9020505a4fe97072f76551ee36d15138bd3a450a99a8434fba08afbd102d2866bd0e095fe74d30746fe6873c94bfc48138b6f13147726b27bc37ff4a7da42023e1af0fa500ff33f6a5",
].map(hexData)

final class AudioHelperTests: XCTestCase {
    private func pcm(_ samples: [Int16]) -> Data {
        Data(samples.flatMap { sample -> [UInt8] in
            let value = UInt16(bitPattern: sample)
            return [UInt8(value & 0xFF), UInt8(value >> 8)]
        })
    }

    func testDownmixAveragesChannels() {
        XCTAssertEqual(pcm([150, -150, 32767]), downmixStereo(pcm([100, 200, -100, -200, 32767, 32767])))
    }

    func testLevelIsBounded() {
        XCTAssertEqual(0, pcmAudioLevel(Data()))
        XCTAssertEqual(0, pcmAudioLevel(pcm([0, 0, 0])))
        XCTAssertEqual(1, pcmAudioLevel(pcm([32767, -32768])), accuracy: 0.0001)
        XCTAssertEqual(0.5, pcmAudioLevel(pcm([3277, -3277])), accuracy: 0.01)
    }
}

final class LiveCaptureTests: XCTestCase {
    /// No model is installed in the test directory, so live preview is unavailable and the
    /// capture must still return the decoded recording.
    private let speech = LocalSpeech(modelDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("no-model"))

    private func frames(_ packets: [Data], session: UInt32 = 7) -> [LiveData] {
        var offset: UInt32 = 0
        return packets.enumerated().map { index, packet in
            defer { offset += UInt32(packet.count) }
            return LiveData(sessionId: session, sequence: UInt32(index), byteOffset: offset, data: packet)
        }
    }

    private func end(_ packets: [Data], session: UInt32 = 7) -> LiveEnd {
        let bytes = UInt32(packets.reduce(0) { $0 + $1.count })
        return LiveEnd(errorCode: 0, sessionId: session, producedBytes: bytes, sentBytes: bytes, droppedFrames: 0)
    }

    private func capture(_ packets: [Data], channels: Int) async throws -> CapturedAudio {
        let capture = LiveCapture(sessionId: 7, channels: channels, token: "token", speech: speech)
        capture.start(onPreview: { _ in }, onLevel: { _ in })
        for frame in frames(packets) { try capture.add(frame) }
        XCTAssertEqual(packets.count, capture.count)
        try capture.checkEnd(end(packets))
        return try await capture.finish()
    }

    func testMonoRecordingDecodesEveryFrame() async throws {
        let audio = try await capture(syntheticMonoPackets, channels: 1)
        XCTAssertEqual(syntheticMonoPackets.count * 640, audio.pcm.count)
        XCTAssertGreaterThan(pcmAudioLevel(audio.pcm), 0.05)
        XCTAssertEqual("", audio.streamingText)
    }

    func testStereoRecordingIsDownmixedToMono() async throws {
        let audio = try await capture(syntheticStereoPackets, channels: 2)
        XCTAssertEqual(syntheticStereoPackets.count * 640, audio.pcm.count)
        XCTAssertGreaterThan(pcmAudioLevel(audio.pcm), 0.05)
    }

    func testForeignAndDuplicateFrames() throws {
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        let all = frames(syntheticMonoPackets)
        XCTAssertThrowsError(try capture.add(frames(syntheticMonoPackets, session: 8)[0]))
        XCTAssertEqual(.accepted, try capture.add(all[0]))
        XCTAssertEqual(.ignored, try capture.add(all[0]))
        XCTAssertEqual(1, capture.count)
        capture.abort()
    }

    func testOffsetMustFollowTheLastFrame() throws {
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        let all = frames(syntheticMonoPackets)
        try capture.add(all[0])
        let shifted = LiveData(sessionId: 7, sequence: 1, byteOffset: all[1].byteOffset + 1, data: all[1].data)
        XCTAssertThrowsError(try capture.add(shifted))
        let rewound = LiveData(sessionId: 7, sequence: 2, byteOffset: 0, data: all[2].data)
        XCTAssertThrowsError(try capture.add(rewound))
        capture.abort()
    }

    func testShortGapIsFilledWithSilence() async throws {
        let packets = syntheticMonoPackets
        let all = frames(packets)
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        capture.start(onPreview: { _ in }, onLevel: { _ in })
        try capture.add(all[0])
        XCTAssertEqual(.gap(missing: packets.count - 2), try capture.add(all[packets.count - 1]))
        XCTAssertEqual(packets.count, capture.count)
        XCTAssertEqual(0, try capture.checkEnd(end(packets)))
        XCTAssertEqual(packets.count - 2, capture.missingFrames)
        let audio = try await capture.finish()
        XCTAssertEqual(packets.count * LiveCapture.frameBytes, audio.pcm.count)
    }

    func testLongGapFailsTheRecording() throws {
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        let packet = syntheticMonoPackets[0]
        try capture.add(LiveData(sessionId: 7, sequence: 0, byteOffset: 0, data: packet))
        let late = UInt32(LiveCapture.maxMissingFrames + 2)
        XCTAssertThrowsError(try capture.add(LiveData(sessionId: 7, sequence: late,
                                                      byteOffset: late * UInt32(packet.count), data: packet)))
        capture.abort()
    }

    func testEndAccountsForMissingFrames() throws {
        let packets = syntheticMonoPackets
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        try capture.add(frames(packets)[0])
        let trailing = try capture.checkEnd(end(packets))
        XCTAssertGreaterThan(trailing, 0)
        XCTAssertLessThanOrEqual(trailing, packets.count - 1)
        let bytes = UInt32(packets[0].count)
        XCTAssertThrowsError(try capture.checkEnd(end(packets, session: 8)))
        XCTAssertThrowsError(try capture.checkEnd(LiveEnd(errorCode: 3, sessionId: 7, producedBytes: bytes,
                                                         sentBytes: bytes, droppedFrames: 0)))
        XCTAssertThrowsError(try capture.checkEnd(LiveEnd(errorCode: 0, sessionId: 7, producedBytes: bytes - 1,
                                                         sentBytes: bytes - 1, droppedFrames: 0)))
        capture.abort()
    }

    func testEndRejectsTooManyDroppedFrames() throws {
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        try capture.add(frames(syntheticMonoPackets)[0])
        let bytes = UInt32(syntheticMonoPackets[0].count)
        XCTAssertThrowsError(try capture.checkEnd(LiveEnd(errorCode: 0, sessionId: 7, producedBytes: bytes,
                                                         sentBytes: bytes, droppedFrames: UInt32(LiveCapture.maxMissingFrames + 1))))
        capture.abort()
    }

    func testAbortedCaptureDoesNotReturnAudio() async throws {
        let capture = LiveCapture(sessionId: 7, channels: 1, token: "token", speech: speech)
        capture.start(onPreview: { _ in }, onLevel: { _ in })
        try capture.add(frames(syntheticMonoPackets)[0])
        capture.abort()
        do {
            _ = try await capture.finish()
            XCTFail("Expected the aborted capture to fail")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
