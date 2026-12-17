import Foundation

/// Statistics word count, identical to the server (`testdata/wordcount.json`, backend design 9.7):
/// each Han, Hiragana, Katakana or Hangul character is 1; a run of Latin letters or digits is 1 word,
/// where `'` or `-` between two letters/digits continues the run; everything else ends a run.
public enum WordCount {
    public static func count(_ text: String) -> Int {
        let scalars = Array(text.unicodeScalars)
        var count = 0
        var inWord = false
        for (index, scalar) in scalars.enumerated() {
            if isCJK(scalar) {
                count += 1
                inWord = false
            } else if isWordScalar(scalar) {
                if !inWord { count += 1; inWord = true }
            } else if (scalar == "'" || scalar == "-"), inWord, index + 1 < scalars.count, isWordScalar(scalars[index + 1]) {
                continue
            } else {
                inWord = false
            }
        }
        return count
    }

    static func isWordScalar(_ s: Unicode.Scalar) -> Bool {
        if s.properties.numericType == .decimal { return true }
        return s.properties.isAlphabetic && s.properties.generalCategory.isLetter && isLatin(s.value)
    }

    static func isCJK(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if v == 0x30FC { return true }
        return inRanges(v, han) || inRanges(v, hiragana) || inRanges(v, katakana) || inRanges(v, hangul)
    }

    private static func isLatin(_ v: UInt32) -> Bool { inRanges(v, latin) }

    private static func inRanges(_ v: UInt32, _ ranges: [ClosedRange<UInt32>]) -> Bool {
        ranges.contains { $0.contains(v) }
    }

    // Unicode Script=Latin letter ranges.
    private static let latin: [ClosedRange<UInt32>] = [
        0x41...0x5A, 0x61...0x7A, 0xAA...0xAA, 0xBA...0xBA, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2B8,
        0x2E0...0x2E4, 0x1D00...0x1D25, 0x1D2C...0x1D5C, 0x1D62...0x1D65, 0x1D6B...0x1D77, 0x1D79...0x1DBE,
        0x1E00...0x1EFF, 0x2071...0x2071, 0x207F...0x207F, 0x2090...0x209C, 0x212A...0x212B, 0x2132...0x2132,
        0x214E...0x214E, 0x2160...0x2188, 0x2C60...0x2C7F, 0xA722...0xA787, 0xA78B...0xA7FF, 0xAB30...0xAB5A,
        0xAB5C...0xAB64, 0xAB66...0xAB69, 0xFB00...0xFB06, 0xFF21...0xFF3A, 0xFF41...0xFF5A,
        0x10780...0x107BA, 0x1DF00...0x1DF2A,
    ]
    private static let han: [ClosedRange<UInt32>] = [
        0x2E80...0x2E99, 0x2E9B...0x2EF3, 0x2F00...0x2FD5, 0x3005...0x3005, 0x3007...0x3007, 0x3021...0x3029,
        0x3038...0x303B, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFA6D, 0xFA70...0xFAD9,
        0x16FE2...0x16FE3, 0x16FF0...0x16FF1, 0x20000...0x2A6DF, 0x2A700...0x2EBEF, 0x2EBF0...0x2EE5D,
        0x2F800...0x2FA1F, 0x30000...0x323AF,
    ]
    private static let hiragana: [ClosedRange<UInt32>] = [
        0x3041...0x3096, 0x309D...0x309F, 0x1B001...0x1B11F, 0x1B132...0x1B132, 0x1B150...0x1B152, 0x1F200...0x1F200,
    ]
    private static let katakana: [ClosedRange<UInt32>] = [
        0x30A1...0x30FA, 0x30FD...0x30FF, 0x31F0...0x31FF, 0x32D0...0x32FE, 0x3300...0x3357, 0xFF66...0xFF6F,
        0xFF71...0xFF9D, 0x1AFF0...0x1AFFE, 0x1B000...0x1B000, 0x1B120...0x1B122, 0x1B155...0x1B155,
        0x1B164...0x1B167,
    ]
    private static let hangul: [ClosedRange<UInt32>] = [
        0x1100...0x11FF, 0x302E...0x302F, 0x3131...0x318E, 0x3200...0x321E, 0x3260...0x327E, 0xA960...0xA97C,
        0xAC00...0xD7A3, 0xD7B0...0xD7C6, 0xD7CB...0xD7FB, 0xFFA0...0xFFBE, 0xFFC2...0xFFC7, 0xFFCA...0xFFCF,
        0xFFD2...0xFFD7, 0xFFDA...0xFFDC,
    ]
}

private extension Unicode.GeneralCategory {
    var isLetter: Bool {
        switch self {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }
}
