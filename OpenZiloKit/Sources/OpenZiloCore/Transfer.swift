import Foundation

/// The ring accepts at most 495-byte GATT writes (MTU 498 minus the 3-byte ATT header).
/// Port of Connect's `gattPayloadSize`; the argument is the ATT MTU.
public func gattPayloadSize(mtu: Int) -> Int {
    min(max(mtu, 23), 498) - 3
}

/// Splits a protocol frame into ordered GATT writes of at most `payloadSize` bytes.
public func gattChunks(_ frame: Data, payloadSize: Int) -> [Data] {
    precondition(payloadSize > 0)
    var chunks: [Data] = []
    chunks.reserveCapacity((frame.count + payloadSize - 1) / payloadSize)
    var offset = frame.startIndex
    while offset < frame.endIndex {
        let end = min(offset + payloadSize, frame.endIndex)
        chunks.append(Data(frame[offset..<end]))
        offset = end
    }
    return chunks
}

/// Firmware transfer progress in percent; never reports completion for invalid input.
public func transferPercent(sent: UInt32, total: UInt32) throws -> Int {
    guard total > 0, sent <= total else { throw RingError.message("Invalid firmware transfer progress") }
    return Int(UInt64(sent) * 100 / UInt64(total))
}
