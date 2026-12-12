import Foundation

/// What dictation has heard so far: the phrases the recogniser has settled on, then the phrase it is still
/// hearing (which it may still revise). Results arrive as text with a flag for whether that phrase is final.
public struct DictationTranscript: Sendable, Equatable {
    public private(set) var settled = ""
    public private(set) var hearing = ""

    public init() {}

    public mutating func update(_ text: String, isFinal: Bool) {
        if isFinal {
            settled = Self.join(settled, text)
            hearing = ""
        } else {
            hearing = text
        }
    }

    public var text: String { Self.join(settled, hearing) }

    /// Two pieces of speech with one space between them; none before punctuation that belongs to the left side.
    public static func join(_ left: String, _ right: String) -> String {
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        let left = left.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression)
        if right.isEmpty { return left }
        if left.isEmpty { return right }
        if let first = right.first, ".,!?;:)]}…%".contains(first) { return left + right }
        if left.last?.isNewline == true { return left + right }
        return left + " " + right
    }

    /// The composer while dictating: what was typed before the mic started, then the dictated words. A space is added
    /// only when the typed text doesn't already end in whitespace.
    public static func composed(typed: String, dictated: String) -> String {
        let dictated = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        if dictated.isEmpty { return typed }
        if typed.isEmpty || typed.last?.isWhitespace == true { return typed + dictated }
        return join(typed, dictated)
    }
}
