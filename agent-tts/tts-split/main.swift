// tts-split: read text on stdin, print one sentence per line (Apple Natural Language tokenizer).
// Language is auto-detected, so mixed Hindi/English text works. Used by speak-summary.sh.
import Foundation
import NaturalLanguage

let data = FileHandle.standardInput.readDataToEndOfFile()
let text = String(decoding: data, as: UTF8.self)
let tokenizer = NLTokenizer(unit: .sentence)
tokenizer.string = text
tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
    let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
    if !s.isEmpty { print(s) }
    return true
}
