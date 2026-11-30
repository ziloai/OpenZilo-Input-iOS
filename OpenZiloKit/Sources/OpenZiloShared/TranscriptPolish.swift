import Foundation

// Port of OpenZilo Input's TranscriptPolish.kt.

private func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
    // The patterns are constants; failing to compile them is a programming error.
    try! NSRegularExpression(pattern: pattern, options: options)
}

private let filler = regex(
    "(^|[\\s，,。.！!？?；;：:…])(?:嗯+|呃+|额+|唔+|um+|uh+|erm?)(?=$|[\\s，,。.！!？?；;：:…])",
    [.caseInsensitive]
)
private let whitespace = regex("[\\s\\u00A0]+")
private let spaceBeforePunctuation = regex("\\s+([，,。.!！?？；;：:、])")
private let repeatedPauses = regex("([，,、；;：:])\\1+")
private let repeatedStops = regex("([。.!！?？])\\1+")
private let spaceAfterFullWidth = regex("([，、；：。！？])\\s+")
private let leadingPauses = regex("^[，,、；;：:]+\\s*")

private extension String {
    func replacing(_ expression: NSRegularExpression, with template: String) -> String {
        expression.stringByReplacingMatches(
            in: self, range: NSRange(startIndex..., in: self), withTemplate: template
        )
    }
}

/// Removes standalone fillers, normalizes spacing and punctuation, capitalizes sentences and
/// closes the final sentence. Returns an empty string when nothing meaningful remains.
public func polishTranscript(_ input: String) -> String {
    var text = input.replacing(whitespace, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { return "" }
    for _ in 0..<4 {
        let reduced = text.replacing(filler, with: "$1")
        if reduced != text { text = reduced }
    }
    text = text.replacing(spaceBeforePunctuation, with: "$1")
    text = text.replacing(repeatedPauses, with: "$1")
    text = text.replacing(repeatedStops, with: "$1")
    text = text.replacing(spaceAfterFullWidth, with: "$1")
    text = text.replacing(leadingPauses, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty || !text.contains(where: { $0.isLetter || $0.isNumber }) { return "" }
    text = capitalizeSentences(text)
    if let last = text.last, last.isLetter || last.isNumber || "）】」’”)]}\"".contains(last) {
        text += text.unicodeScalars.contains(where: isHan) ? "。" : "."
    }
    return text
}

private func isHan(_ scalar: Unicode.Scalar) -> Bool {
    (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
}

private func capitalizeSentences(_ value: String) -> String {
    var output = ""
    output.reserveCapacity(value.utf8.count)
    var sentenceStart = true
    for character in value {
        var emitted = String(character)
        if !character.isWhitespace {
            if sentenceStart {
                if character.isLetter {
                    emitted = character.uppercased()
                    sentenceStart = false
                } else if !character.isNumber {
                    sentenceStart = false
                }
            }
            if ".!?。！？\n".contains(character) { sentenceStart = true }
        }
        output += emitted
    }
    return output
}
