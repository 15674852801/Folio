import Foundation

// MARK: - ZIP Filename Candidate

/// One raw central-directory filename candidate, used for archive-aware decoding.
///
/// `rawName` is the exact byte string stored in the ZIP central directory (never pre-decoded).
/// `utf8Flag` is general-purpose bit 11; `unicodePathExtra` is an already-validated Info-ZIP
/// Unicode Path (0x7075) value, if the archive supplied one whose CRC matched the raw name.
public struct ZIPNameCandidate: Sendable, Equatable {
    public let rawName: Data
    public let utf8Flag: Bool
    public let unicodePathExtra: String?

    public init(rawName: Data, utf8Flag: Bool, unicodePathExtra: String? = nil) {
        self.rawName = rawName
        self.utf8Flag = utf8Flag
        self.unicodePathExtra = unicodePathExtra
    }
}

// MARK: - Archive Filename Decoder

/// Decodes archive member filenames that were stored without a reliable encoding marker.
///
/// ZIP archives are a minefield of encodings:
/// - Spec-compliant archives use CP437 unless general-purpose bit 11 ("UTF-8") is set.
/// - macOS `zip` / `ditto` store UTF-8 bytes *without* setting bit 11.
/// - Windows Explorer / WinRAR / 7-Zip on CJK systems store the ANSI code page
///   (GBK/CP936, Big5/CP950, Shift-JIS/CP932, EUC-KR/CP949) without bit 11.
/// - Info-ZIP "Unicode Path" (0x7075) extras carry an authoritative UTF-8 name.
///
/// Strategy:
/// 1. A validated Unicode Path extra always wins.
/// 2. bit 11 entries are strict UTF-8 (with a legacy fallback only when the bytes are broken).
/// 3. Non-bit-11 entries: strict UTF-8 is preferred when the bytes are valid, because that is
///    what macOS tools produce. Bytes that are not valid UTF-8 are decoded with every supported
///    legacy encoding, requiring a strict round-trip, and ranked with a plausibility heuristic.
///    An archive-level consensus (derived from the entries that cannot be UTF-8) then resolves
///    valid-UTF-8-by-coincidence names such as GBK `路.txt` (`C2 B7`), which is also UTF-8 `·.txt`.
/// 4. CP437 is the last resort, matching the original ZIP specification.
public enum ArchiveFilenameDecoder {

    // MARK: Public API

    /// Decodes a single ZIP filename without cross-entry archive evidence.
    ///
    /// Non-bit-11 valid UTF-8 is always preferred here; call `decodeZIPNames(_:)` when the whole
    /// archive is available so ambiguous names can benefit from archive-level consensus.
    public static func decodeZIPName(
        rawName: Data,
        utf8Flag: Bool,
        unicodePathExtra: String? = nil,
        override: ArchiveFilenameEncodingOverride = .auto
    ) -> String {
        // Authoritative markers (validated Unicode Path extra, or bit 11 UTF-8) win even when the
        // user picked a manual fallback codec: a mixed archive's properly flagged UTF-8 names
        // must not be mojibaked while the override fixes ambiguous legacy names.
        if let extra = usableUnicodePathExtra(unicodePathExtra) {
            return extra
        }
        if utf8Flag {
            if let text = strictUTF8(rawName) { return text }
            return decodeLegacySingle(rawName)
        }
        if override != .auto {
            return forcedDecode(rawName, override: override)
        }
        return decodeLegacySingle(rawName)
    }

    /// Decodes every filename in an archive, using archive-level consensus to resolve names whose
    /// bytes are valid UTF-8 but were actually written in a legacy encoding.
    ///
    /// The returned array is parallel to `candidates`.
    public static func decodeZIPNames(
        _ candidates: [ZIPNameCandidate],
        override: ArchiveFilenameEncodingOverride = .auto
    ) -> [String] {
        guard !candidates.isEmpty else { return [] }
        if override != .auto {
            // The manual override applies to names without an authoritative UTF-8 marker; bit-11
            // UTF-8 names and validated Unicode Path extras stay authoritative in mixed archives.
            return candidates.map { candidate in
                if let extra = usableUnicodePathExtra(candidate.unicodePathExtra) {
                    return extra
                }
                if candidate.utf8Flag {
                    if let text = strictUTF8(candidate.rawName) { return text }
                    return decodeLegacySingle(candidate.rawName)
                }
                return forcedDecode(candidate.rawName, override: override)
            }
        }

        var decoded = [String?](repeating: nil, count: candidates.count)
        var ambiguous: [(index: Int, rawName: Data, utf8: String)] = []
        var legacyOnly: [(index: Int, rawName: Data, scores: [LegacyEncoding: LegacyDecoded])] = []
        var votes: [LegacyEncoding: Int] = [:]
        var voteScores: [LegacyEncoding: Double] = [:]

        for (index, candidate) in candidates.enumerated() {
            let raw = candidate.rawName
            if let extra = usableUnicodePathExtra(candidate.unicodePathExtra) {
                decoded[index] = extra
                continue
            }
            if candidate.utf8Flag {
                if let text = strictUTF8(raw) {
                    decoded[index] = text
                } else {
                    // A broken bit-11 name is rare; fall back per entry without polluting the
                    // non-bit-11 consensus.
                    decoded[index] = decodeLegacySingle(raw)
                }
                continue
            }
            if raw.isEmpty {
                decoded[index] = ""
                continue
            }
            if isASCII(raw) {
                decoded[index] = String(decoding: raw, as: UTF8.self)
                continue
            }
            if let text = strictUTF8(raw) {
                ambiguous.append((index, raw, text))
                continue
            }
            let scores = legacyScores(for: raw)
            guard let best = chooseLegacy(from: scores) else {
                decoded[index] = String(decoding: raw, as: UTF8.self)
                continue
            }
            votes[best.family, default: 0] += 1
            voteScores[best.family, default: 0] += best.decoded.score
            legacyOnly.append((index, raw, scores))
        }

        // Archive-level consensus: the legacy encoding that best explains the entries which
        // cannot be UTF-8. Ties prefer more total plausibility, then the declared priority order.
        let consensus: LegacyEncoding? = {
            var bestFamily: LegacyEncoding?
            var bestVotes = 0
            var bestScore = -Double.infinity
            for family in LegacyEncoding.allCases {
                let count = votes[family] ?? 0
                guard count > 0 else { continue }
                let score = voteScores[family] ?? 0
                if bestFamily == nil || count > bestVotes || (count == bestVotes && score > bestScore) {
                    bestFamily = family
                    bestVotes = count
                    bestScore = score
                }
            }
            return bestFamily
        }()

        // Entries that are definitely legacy (not valid UTF-8). The archive consensus is trusted
        // whenever the consensus encoding round-trips and produces a plausible reading; this is
        // what rescues rare characters that a wrong CJK codec happens to map to a more frequent
        // one (e.g. GBK `鑫` also decodes as Big5 `則`). CP437 is handled conservatively so an
        // embedded Western name in a CJK archive is not turned into mojibake.
        for item in legacyOnly {
            let chosen = chooseLegacy(from: item.scores)
            guard let consensus else {
                decoded[item.index] = chosen?.decoded.text ?? String(decoding: item.rawName, as: UTF8.self)
                continue
            }
            if let chosen, chosen.family == consensus {
                decoded[item.index] = chosen.decoded.text
                continue
            }
            let consensusDecoded = item.scores[consensus]
            if consensus == .cp437 {
                // CP437 archive: keep CP437 when it is at least close to the best CJK reading;
                // otherwise the entry is probably a real CJK name embedded in a Western archive.
                if let consensusDecoded, let chosen, consensusDecoded.score >= chosen.decoded.score - consensusMargin {
                    decoded[item.index] = consensusDecoded.text
                } else {
                    decoded[item.index] = chosen?.decoded.text ?? consensusDecoded?.text ?? String(decoding: item.rawName, as: UTF8.self)
                }
                continue
            }
            // CJK archive consensus.
            if let chosen, chosen.family == .cp437 {
                // A CP437 reading only survives when it is dramatically more plausible than the
                // consensus reading (e.g. a Western filename stored as CP437 bytes in a CJK archive).
                if let consensusDecoded, consensusDecoded.score >= 0.2,
                   consensusDecoded.score >= chosen.decoded.score - cp437ConsensusTrustMargin {
                    decoded[item.index] = consensusDecoded.text
                } else {
                    decoded[item.index] = chosen.decoded.text
                }
                continue
            }
            if let consensusDecoded, consensusDecoded.score >= 0.2 {
                decoded[item.index] = consensusDecoded.text
            } else {
                decoded[item.index] = chosen?.decoded.text ?? String(decoding: item.rawName, as: UTF8.self)
            }
        }

        // Entries whose bytes are valid UTF-8 but also valid in the archive's legacy encoding.
        // Only override the UTF-8 reading when the legacy reading is clearly more plausible:
        // GBK `路` beats UTF-8 `·`, while UTF-8 `中文`/`😀`/`café` survive against GBK mojibake.
        for item in ambiguous {
            if let consensus, let altText = decode(item.rawName, family: consensus) {
                let altScore = adjustedScore(altText, family: consensus)
                let utf8Score = plausibility(of: item.utf8)
                if altScore >= utf8Score + ambiguousOverrideMargin {
                    decoded[item.index] = altText
                    continue
                }
            }
            decoded[item.index] = item.utf8
        }

        return decoded.map { $0 ?? "" }
    }

    /// Decodes a raw member name coming from non-ZIP tools (e.g. `bsdtar` listings).
    ///
    /// Strict UTF-8 is preferred when valid; otherwise legacy CJK/CP437 detection is applied.
    /// There is no archive-level consensus for a single name, so valid-UTF-8 bytes stay UTF-8.
    public static func decodeLegacyName(
        _ rawName: Data,
        override: ArchiveFilenameEncodingOverride = .auto
    ) -> String {
        if override != .auto {
            return forcedDecode(rawName, override: override)
        }
        return decodeZIPName(rawName: rawName, utf8Flag: false, unicodePathExtra: nil)
    }

    /// Manual override path: force the raw filename bytes through the user-selected codec.
    /// ASCII bytes are identical in all supported encodings; invalid legacy sequences fall back
    /// to a lossy UTF-8 rendering rather than auto-detecting a different encoding behind the
    /// user's back.
    private static func forcedDecode(
        _ raw: Data,
        override: ArchiveFilenameEncodingOverride
    ) -> String {
        if raw.isEmpty { return "" }
        switch override {
        case .auto:
            return decodeLegacySingle(raw)
        case .utf8:
            return String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
        case .gb18030:
            return forcedLegacy(raw, encodings: codecsByFamily[.gb18030] ?? [])
        case .big5:
            return forcedLegacy(raw, encodings: codecsByFamily[.big5] ?? [])
        case .shiftJIS:
            return forcedLegacy(raw, encodings: codecsByFamily[.shiftJIS] ?? [])
        case .eucKR:
            return forcedLegacy(raw, encodings: codecsByFamily[.eucKR] ?? [])
        case .cp437:
            return forcedLegacy(raw, encodings: codecsByFamily[.cp437] ?? [])
        }
    }

    private static func forcedLegacy(_ raw: Data, encodings: [String.Encoding]) -> String {
        if isASCII(raw) { return String(decoding: raw, as: UTF8.self) }
        for encoding in encodings {
            if let text = String(data: raw, encoding: encoding) {
                return text
            }
        }
        return String(decoding: raw, as: UTF8.self)
    }

    // MARK: Tuning

    /// Minimum plausibility lead a consensus-encoding reading needs before it overrides a
    /// valid UTF-8 reading. Chosen so single GBK common characters (≈ +1.3..+1.7 over the
    /// UTF-8 misreading) flip, while emoji / kana / accented Latin names do not.
    private static let ambiguousOverrideMargin = 0.5

    /// In a CP437-consensus archive, how much worse than the best CJK reading CP437 may be and
    /// still win.
    private static let consensusMargin = 0.75

    /// CP437 must beat the best CJK reading by this much before winning. CP437 is the ZIP
    /// spec's last-resort encoding and almost every byte pair is valid in some CJK codec, so a
    /// strict lead is required (yet `café`/`naïve`/`über`/`ÄÖ`/`Straße` still win).
    private static let cp437OverrideMargin = 0.75

    /// In a CJK-consensus archive, a CP437 reading is only kept when it is this much more
    /// plausible than the consensus reading (e.g. a Western file embedded in a CJK archive).
    private static let cp437ConsensusTrustMargin = 2.2

    // MARK: Legacy Encoding Families

    private enum LegacyEncoding: Int, CaseIterable, Hashable {
        case gb18030
        case big5
        case shiftJIS
        case eucKR
        case cp437
    }

    private struct LegacyDecoded {
        let text: String
        let score: Double
    }

    private static func nsEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    // GB18030 is a superset of GBK / CP936 (2-byte and 4-byte forms).
    private static let gb18030Encoding = nsEncoding(.GB_18030_2000)
    // Big5 first (CP950), HKSCS as a superset fallback for Hong Kong names.
    private static let big5Encoding = nsEncoding(.big5)
    private static let big5HKSCSEncoding = nsEncoding(.big5_HKSCS_1999)
    // CP932 (Windows-31J) first: it is the Windows code page, keeps 0x5C as "\" (not "¥") and
    // understands NEC/IBM extensions; plain Shift-JIS is the fallback.
    private static let cp932Encoding = nsEncoding(.dosJapanese)
    private static let shiftJISEncoding = nsEncoding(.shiftJIS)
    // CP949 (Unified Hangul Code) first: superset of EUC-KR.
    private static let cp949Encoding = nsEncoding(.dosKorean)
    private static let eucKREncoding = nsEncoding(.EUC_KR)
    private static let cp437Encoding = nsEncoding(.dosLatinUS)

    private static let codecsByFamily: [LegacyEncoding: [String.Encoding]] = [
        .gb18030: [gb18030Encoding],
        .big5: [big5Encoding, big5HKSCSEncoding],
        .shiftJIS: [cp932Encoding, shiftJISEncoding],
        .eucKR: [cp949Encoding, eucKREncoding],
        .cp437: [cp437Encoding]
    ]

    // MARK: Strict Decoding

    private static func usableUnicodePathExtra(_ extra: String?) -> String? {
        guard let extra, !extra.isEmpty, !extra.contains("\u{0}") else { return nil }
        return extra
    }

    private static func isASCII(_ raw: Data) -> Bool {
        raw.allSatisfy { $0 < 0x80 }
    }

    private static func strictUTF8(_ raw: Data) -> String? {
        guard !raw.isEmpty else { return "" }
        return String(data: raw, encoding: .utf8)
    }

    /// Strictly decodes `raw` with `encoding` and requires the decoded text to re-encode to the
    /// exact original bytes. This rejects lossy/substituting decoders and invalid byte sequences.
    private static func strictRoundTrip(_ raw: Data, encoding: String.Encoding) -> String? {
        guard let text = String(data: raw, encoding: encoding) else { return nil }
        guard let reencoded = text.data(using: encoding, allowLossyConversion: false), reencoded == raw else {
            return nil
        }
        return text
    }

    private static func decode(_ raw: Data, family: LegacyEncoding) -> String? {
        guard let encodings = codecsByFamily[family] else { return nil }
        for encoding in encodings {
            if let text = strictRoundTrip(raw, encoding: encoding) { return text }
        }
        return nil
    }

    private static func legacyScores(for raw: Data) -> [LegacyEncoding: LegacyDecoded] {
        var result: [LegacyEncoding: LegacyDecoded] = [:]
        for family in LegacyEncoding.allCases {
            if let text = decode(raw, family: family) {
                result[family] = LegacyDecoded(text: text, score: adjustedScore(text, family: family))
            }
        }
        return result
    }

    /// Plausibility score for a reading under a specific legacy family, including family-specific
    /// structural evidence (CP437 Latin coherence, GB18030 4-byte sequences).
    private static func adjustedScore(_ text: String, family: LegacyEncoding) -> Double {
        var score = plausibility(of: text)
        switch family {
        case .cp437:
            score += cp437Adjustment(of: text)
        case .gb18030:
            // A non-BMP scalar can only come from a GB18030 four-byte sequence. That byte
            // pattern is a very strong signature: no other supported codec interprets it the
            // same way (CP437 would turn the bytes into Latin letters + digits).
            if text.unicodeScalars.contains(where: { $0.value > 0xFFFF }) {
                score += 3.0
            }
        default:
            break
        }
        return score
    }

    /// Best reading among the CJK families; ties keep declared priority
    /// (GB18030 → Big5 → Shift-JIS → EUC-KR).
    private static func bestCJK(
        from scores: [LegacyEncoding: LegacyDecoded]
    ) -> (family: LegacyEncoding, decoded: LegacyDecoded)? {
        var best: (family: LegacyEncoding, decoded: LegacyDecoded)?
        for family in [LegacyEncoding.gb18030, .big5, .shiftJIS, .eucKR] {
            guard let candidate = scores[family] else { continue }
            if let current = best {
                if candidate.score > current.decoded.score + 0.000_001 {
                    best = (family, candidate)
                }
            } else {
                best = (family, candidate)
            }
        }
        return best
    }

    /// Chooses the best legacy reading, treating CP437 as the last resort it is in the ZIP spec.
    ///
    /// - With no valid CJK reading, CP437 wins.
    /// - If the best CJK reading contains any meaningful non-ASCII character (CJK script,
    ///   fullwidth forms, currency symbols, …, anything except halfwidth katakana), CP437 must
    ///   beat it by `cp437OverrideMargin`.
    /// - If the best CJK reading is only ASCII plus halfwidth katakana (the CP932 interpretation
    ///   of CP437 high bytes such as `½`→`ｫ` or `ñ`→`､`), CP437 just needs to be at least as
    ///   plausible.
    private static func chooseLegacy(
        from scores: [LegacyEncoding: LegacyDecoded]
    ) -> (family: LegacyEncoding, decoded: LegacyDecoded)? {
        let cp437 = scores[.cp437]
        if let cjk = bestCJK(from: scores) {
            if let cp437 {
                let requiredLead = containsMeaningfulNonASCII(cjk.decoded.text) ? cp437OverrideMargin : 0.0
                if cp437.score > cjk.decoded.score + requiredLead {
                    return (.cp437, cp437)
                }
            }
            return cjk
        }
        if let cp437 { return (.cp437, cp437) }
        return nil
    }

    /// True when the text contains any non-ASCII scalar other than halfwidth katakana/Hangul.
    private static func containsMeaningfulNonASCII(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0xA0 { continue }
            if value >= 0xFF61 && value <= 0xFFDC { continue } // halfwidth katakana / Hangul
            return true
        }
        return false
    }

    private static func decodeLegacySingle(_ raw: Data) -> String {
        if raw.isEmpty { return "" }
        if isASCII(raw) { return String(decoding: raw, as: UTF8.self) }
        if let text = strictUTF8(raw) { return text }
        let scores = legacyScores(for: raw)
        if let best = chooseLegacy(from: scores) { return best.decoded.text }
        return String(decoding: raw, as: UTF8.self)
    }

    // MARK: Plausibility Heuristic

    /// Scores how much a decoded filename "looks like a real filename".
    ///
    /// All supported legacy encodings are permissive 2-byte encodings, so a wrong guess usually
    /// still round-trips; e.g. GBK `中文` decoded as Big5 gives `笢恅` and as CP932 gives halfwidth
    /// katakana `ﾖﾐﾎﾄ`. The score rewards frequent Chinese/Korean characters and Japanese kana,
    /// normal ASCII/punctuation and emoji, and penalizes rare CJK, private-use code points,
    /// control characters, box-drawing noise and implausible script mixing (CJK directly glued
    /// to Latin letters, as in `caf茅` / `na久e`). It is only used for ranking legacy candidates
    /// and for close calls between a legacy reading and an equally valid UTF-8 reading.
    private static func plausibility(of text: String) -> Double {
        let scalars = Array(text.unicodeScalars)
        var score = 0.0
        for (index, scalar) in scalars.enumerated() {
            let value = scalar.value
            switch value {
            case 0x20...0x7E:
                score += 1.0
            case 0x00...0x1F, 0x7F:
                score -= 10.0
            case 0x80...0x9F:
                score -= 4.0
            case 0xA0...0xBF:
                score += 0.35
            case 0xC0...0x24F:
                score += (value == 0xD7 || value == 0xF7) ? 0.35 : 0.6
            case 0x250...0x2FF:
                score += 0.2
            case 0x300...0x36F:
                score += 0.2
            case 0x370...0x3FF:
                score += 0.1
            case 0x400...0x52F:
                score += 0.25
            case 0x2000...0x206F:
                score += 0.4
            case 0x20A0...0x20CF:
                score += 0.5 // currency symbols such as €, ¥, £
            case 0x2100...0x214F:
                score += 0.6
            case 0x2160...0x217F:
                score += 0.8
            case 0x2190...0x21FF:
                score += 0.3
            case 0x2200...0x22FF:
                score += 0.2
            case 0x2460...0x24FF:
                score += 0.8
            case 0x2500...0x257F:
                score -= 0.5
            case 0x2580...0x259F:
                score -= 0.3
            case 0x25A0...0x25FF:
                score -= 0.1
            case 0x2600...0x27BF:
                score += 0.7
            case 0x2E80...0x2FDF:
                score += 0.2
            case 0x3000...0x303F:
                score += 0.8
            case 0x3040...0x30FF:
                score += 1.5
            case 0x3100...0x312F:
                score += 0.6
            case 0x3130...0x318F:
                score += 0.3
            case 0x3200...0x33FF:
                score += 0.5
            case 0x3400...0x4DBF:
                score += 0.3
            case 0x4E00...0x9FFF:
                if vocabularyScalars.contains(scalar) {
                    score += 2.2
                } else if commonScalars.contains(scalar) {
                    score += 2.0
                } else {
                    score += 0.7
                }
            case 0xAC00...0xD7A3:
                if vocabularyScalars.contains(scalar) {
                    score += 2.6
                } else if commonScalars.contains(scalar) {
                    score += 2.4
                } else {
                    score += 0.9
                }
            case 0xE000...0xF8FF:
                score -= 6.0
            case 0xF900...0xFAFF:
                score += commonScalars.contains(scalar) ? 1.8 : 0.6
            case 0xFE30...0xFE4F:
                score += 0.4
            case 0xFF00...0xFF60:
                score += 0.5
            case 0xFF61...0xFF9F:
                score += 0.2
            case 0xFFA0...0xFFDC:
                score += 0.2
            case 0xFFFD:
                score -= 12.0
            case 0x1F000...0x1FAFF:
                score += 1.5
            case 0x20000...0x2FA1F:
                score += 0.4
            case 0xF0000...0xFFFFD, 0x100000...0x10FFFD:
                score -= 6.0
            default:
                score += 0.2
            }
            // Structural check: a CJK ideograph glued directly to a Latin letter is a classic
            // wrong-codec artifact (`na久e`, `caf茅`, `Stra醗`) and is rare in real names.
            if isCJKIdeograph(value) {
                if index > 0, isASCIIAlpha(scalars[index - 1]) { score -= 0.6 }
                if index + 1 < scalars.count, isASCIIAlpha(scalars[index + 1]) { score -= 0.6 }
            }
        }
        return score
    }

    private static func isCJKIdeograph(_ value: UInt32) -> Bool {
        (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0x20000 && value <= 0x2FA1F)
    }

    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isAccentedLatinLetter(_ value: UInt32) -> Bool {
        value >= 0xC0 && value <= 0x24F && value != 0xD7 && value != 0xF7
    }

    /// Structural adjustment for CP437 readings.
    ///
    /// CP437's high bytes overlap the Shift-JIS lead bytes (0x80–0x9F, 0xE0–0xFC), so kana names
    /// like `テスト` read as `âeâXâg`. Genuine Western names place accented letters inside words
    /// (`café`, `naïve`, `über`, `Straße`); mojibake alternates accented letters with uppercase
    /// letters/symbols, repeats the same accented letter, or puts accents next to digits
    /// (`Õ2é6`). Reward coherent Latin readings and penalize those artifacts.
    private static func cp437Adjustment(of text: String) -> Double {
        let scalars = Array(text.unicodeScalars)
        var latinCount = 0
        var violations = false
        var counts: [UInt32: Int] = [:]
        for (index, scalar) in scalars.enumerated() {
            let value = scalar.value
            guard isAccentedLatinLetter(value) else { continue }
            latinCount += 1
            counts[value, default: 0] += 1
            guard index + 1 < scalars.count else { continue }
            let next = scalars[index + 1]
            if next.value >= 0x41, next.value <= 0x5A {
                violations = true // accented letter glued to an uppercase letter: `âX`, `âJ`
            } else if isASCIIDigit(next) {
                violations = true // `Õ2`, `é6`
            } else if isASCIIPunctuationNoise(next) {
                violations = true // `â@`, `â^`, `ü[`
            }
        }
        var adjustment = 0.0
        if violations { adjustment -= 1.0 }
        for (_, count) in counts where count >= 3 {
            adjustment -= 0.7 * Double(count - 2)
        }
        if latinCount >= 1, !violations, counts.values.allSatisfy({ $0 <= 2 }) {
            adjustment += 0.5
        }
        return adjustment
    }

    private static func isASCIIPunctuationNoise(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "^", "[", "]", "{", "}", "\\", "|", "~", "`", "#", "$", "%", "&", "*", "+", "=", "<", ">", "/", ";", ":", "!", "?":
            return true
        default:
            return false
        }
    }

    // MARK: Common Character Table

    /// Frequent characters across Simplified Chinese, Traditional Chinese, Japanese and Korean
    /// filenames. A curated table is needed because CJK unified ideographs share one Unicode
    /// block: a frequency-free range check cannot tell `中文` from the Big5-misdecoded `笢恅`.
    private static let commonScalars: Set<Unicode.Scalar> = makeScalarSet(commonCharacters, capacity: 2400)

    /// Characters that appear in common filename vocabulary (files, folders, reports, tests,
    /// photos, archives, contracts, meetings, …) across Simplified/Traditional Chinese, Japanese
    /// and Korean. They get a small extra plausibility bonus over generic frequent characters:
    /// e.g. Big5 `測試` (test) beats the GBK misreading `代刚` (both readings use frequent chars).
    private static let vocabularyScalars: Set<Unicode.Scalar> = makeScalarSet(vocabularyCharacters, capacity: 480)

    private static func makeScalarSet(_ text: String, capacity: Int) -> Set<Unicode.Scalar> {
        var set = Set<Unicode.Scalar>()
        set.reserveCapacity(capacity)
        for scalar in text.unicodeScalars {
            set.insert(scalar)
        }
        return set
    }

    /// Simplified/Traditional common characters plus filename vocabulary (files, folders,
    /// reports, tests, photos, archives, downloads, contracts, invoices, meetings, …).
    private static let commonCharacters: String = {
        var result = ""
        result.reserveCapacity(2400)
        result = "的一是不了在人有我他这个们中来上大为和国地到以说时要就出会可也你对生能而子那得于着下自之年过发后作里用道行所然家种事成方多经么去法学如都同现当没动面起看定天分还"
        + "进好小部其些主样理心她本前开但因只从想实日军者意无力它与长把机十民第公此已工使情明性知全三又关点正业外将两高间由问很最重并物手应战向头文体政美相见被利什二等产或"
        + "新己制身果加西斯月话合回特代内信表化老给世位次度门任常先海通教儿原东声提立及比员解水名真论处走义各入几口认条平系气题活尔更别打女变四神总何电数安少报才结反受目太"
        + "量再感建务做接必场件计管期市直德资命山金指克许统区保至队形社便空决治展马科司五基眼书非则听白却界达光放强即像难且权思王象完设式色路记南品住告类求据程北边死张该交"
        + "规万取拉格望觉术领共确传师观清今切院让识候带导争运笑飞风步改收根干造言联持组每济车亲极林服快办议往元英士证近失转夫令准布始怎呢存未远叫台单影具罗字爱击流备兵连调"
        + "深商算质团集百需价花党华城石级整府离况亚请技际约示复病息究线似官火断精满支视消越器容照须九增研写称企八功吗包片史委乎查轻易早曾除农找装广显吧阿李标谈吃图念六引历"
        + "首医局突专费号尽另周较注语仅考落青随选列武红响虽推势参希古众构房半节土投某案黑维革划敌致陈律足态护七兴派孩验责营星够章音跟志底站严巴例防族供效续施留讲型料终答紧"
        + "黄绝奇察母京段依批群项故按河米围江织害斗双境客纪采举杀攻父苏密低朝友诉止细愿千值仍男钱破网热助倒育属坐帝限船脸职速刻乐否刚威毛状率甚独球般普怕弹校苦创假久错承印"
        + "晚兰试股拿脑预谁益阳若哪微尼继送急血惊伤素药适波夜省初喜卫源食险待述陆习置居劳财环排福纳欢雷警获模充负云停木游龙树疑层冷洲冲射略范竟句室异激汉村哈策演简卡罪判担"
        + "州静退既衣您宗积余痛检差富灵协角占配征修皮挥胜降阶审沉坚善妈刘读啊超免压银买皇养伊怀执副乱抗犯追帮宣佛岁航优怪香著田铁控税左右份穿艺背阵草脚概恶块顿敢守酒岛托央"
        + "户烈洋哥索胡款靠评版宝座释景顾弟登货互付伯慢欧换闻危忙核暗姐介坏讨丽良序升监临亮露永呼味野架域沙掉括舰鱼杂误湾吉减编楚肯测败屋跑梦散温困剑渐封救贵枪缺楼县尚毫移"
        + "娘朋画班智亦耳恩短掌恐遗固席松秘谢鲁遇康虑幸均销钟诗藏赶剧票损忽巨炮旧端探湖录叶春乡附吸予礼港雨呀板庭妇归睛饭额含顺输摇招婚脱补谓督毒油疗旅泽材灭逐莫笔亡鲜词圣"
        + "择寻厂睡博勒烟授诺伦岸奥唐卖俄炸载洛健堂旁宫喝借君禁阴园谋避抓荣姑孙逃牙束跳顶玉镇雪午练迫爷篇肉嘴馆遍凡础洞卷坦牛宁纸诸训私庄祖丝翻暴森塔默握戏隐熟骨访弱蒙歌店"
        + "鬼软典欲萨伙遭盘爸扩盖弄雄稳忘亿刺拥徒姆杨齐赛趣曲刀床迎冰虚玩析窗醒妻透购替塞努休虎扬途侵刑绿兄迅套贸毕唯谷轮库迹尤竞街促延震弃甲伟麻川申缓潜闪售灯针哲络抵朱埃"
        + "抱鼓植纯夏忍页杰筑折郑贝尊吴秀混臣雅振染盛怒舞圆搞狂措姓残秋培迷诚宽宇猛摆梅毁伸摩盟末乃悲拍丁赵硬麦蒋操耶阻订彩抽赞魔纷沿喊违妹浪汇币丰蓝殊献桌啦瓦莱援译夺汽烧"
        + "距裁偏符勇触课敬哭懂墙袭召罚侠厅拜巧侧韩冒债曼融惯享戴童犹乘挂奖绍厚纵障讯涉彻刊丈爆乌役描洗玛患妙镜唱烦签仙彼弗症仿倾牌陷鸟轰咱菜闭奋庆撤泪茶疾缘播朗杜奶季丹狗"
        + "尾仪偷奔珠虫驻孔宜艾桥淡翼恨繁寒伴叹旦愈潮粮缩罢聚径恰挑袋灰捕徐珍幕映裂泰隔启尖忠累炎暂估泛荒偿横拒忆孤鼻闹羊呆厉衡胞零穷舍码赫婆魂灾洪腿胆津俗辩胸晓劲贫仁偶辑"
        + "邦恢赖圈摸仰润堆碰艇稍迟辆废净凶署壁御奉旋冬矿抬蛋晨伏吹鸡倍糊秦盾杯租骑乏隆诊奴摄丧污渡旗甘耐凭扎抢绪粗肩梁幻菲皆碎宙叔岩荡综爬荷悉蒂返井壮薄悄扫敏碍殖详迪矛霍"
        + "允幅撒剩凯颗骂赏液番箱贴漫酸郎腰舒眉忧浮辛恋餐吓挺励辞艘键伍峰尺昨黎辈贯侦滑券崇扰宪绕趋慈乔阅汗枝拖墨胁插箭腊粉泥氏拔骗凤慧媚這個們來為國說時會對於過發後裡種經"
        + "麼學現當沒動還進樣開從實軍無與長機關點業將兩間問並應戰頭體見產話內給門兒東聲員論處義幾認條氣題爾別變總電數報結務場計資許統區隊決馬書則聽卻達強難權設記類據邊張該"
        + "規萬覺術領確傳師觀讓識帶導爭運飛風乾聯組濟車親極辦議證轉準遠單羅愛擊備連調質團價黨華級離況亞請際約復線斷滿視須寫稱嗎輕農裝廣顯標談圖歷醫專費號盡較語僅隨選紅響雖"
        + "勢參眾構節維劃敵陳態護興驗責營夠嚴續講終緊黃絕項圍織鬥雙紀採舉殺蘇訴細願錢網熱屬臉職樂剛狀獨彈創錯蘭試腦預誰陽繼驚傷藥適衛險陸習勞財環納歡獲負雲遊龍樹層衝範異漢"
        + "簡擔靜積餘檢靈協佔揮勝階審堅媽劉讀壓銀買養懷執亂幫歲優鐵稅藝陣腳惡塊頓島戶評寶釋顧貨歐換聞壞討麗監臨艦魚雜誤灣減編測敗夢溫劍漸貴槍樓縣畫遺謝魯慮銷鐘詩趕劇損舊錄"
        + "葉鄉禮婦歸飯額順輸搖脫補謂療澤滅筆鮮詞聖擇尋廠煙諾倫奧賣載宮陰園謀榮孫頂鎮練爺館礎寧紙諸訓莊絲戲隱訪軟薩盤擴蓋穩億擁楊齊賽虛購揚綠貿畢輪庫跡競棄偉緩潛閃燈針絡純"
        + "頁傑築鄭貝吳圓殘誠寬擺毀趙麥蔣訂贊紛違匯幣豐藍獻萊譯奪燒觸課牆襲罰俠廳側韓債慣猶掛獎紹縱訊徹烏瑪鏡煩簽傾鳥轟閉奮慶淚緣儀蟲駐橋嘆糧縮罷徑啟暫償橫憶鬧厲窮碼災膽辯"
        + "曉勁貧輯賴潤遲輛廢淨兇礦雞騎診攝喪憑搶緒蕩綜壯掃礙詳凱顆罵賞貼憂戀嚇勵辭鍵輩貫偵擾憲繞趨喬閱脅臘騙鳳夹频档稿截屏绩夾頻檔履誌績佈阪楽フォルダ圧凍ウンロードデスク"
        + "トップレポテタバアサァイ録歴週説扱マニュ한글파일사진문서폴더음악영상다운로드바탕화면보고테스트데이터백업압축새대민국울부산인천구전광주세종경기강원충북남제회의계"
        + "획예객품디자소설치안녕하요랑가나라마아차카타노도모오조초코토포호누두루무수우추쿠투푸후니리미비시지키티피히"
        return result
    }()

    /// Common filename vocabulary characters (a curated subset of `commonCharacters`).
    private static let vocabularyCharacters: String = {
        var result = ""
        result.reserveCapacity(480)
        result = "文件夹目录子报告测试数据照片图视频音乐档新建压缩备份下载桌面稿表格演示合同发票简历项资料素材设计源码截屏安装包配置日志记说明笔作业论成绩名单通讯会议总结划预算财"
        + "务销凭证客户产品需求原型接口开上线版本布更修复中体繁韩路库号校园最终订完整資夾錄報測試數據圖視頻樂檔壓縮備載發履歷項設計碼裝誌記說筆業論績單訊會議總結劃預財務銷"
        + "憑證戶產開線佈復簡體韓庫號園案影定增約專始正終訂語東京大阪都写真画像動楽書類規フォルダ圧解凍ウンロードデスクトップレポテタバアサァイ事録請見積歴週月企提説取扱マ"
        + "ニュ한글파일사진문서폴더음악영상다운로드바탕화면보고테스트데이터백업압축새대민국울부산인천구전광주세종경기강원충북남제회의계획예객품디자소설치안녕하요랑가나라마"
        + "아차카타노도모오조초코토포호누두루무수우추쿠투푸후니리미비시지키티피히"
        return result
    }()
}
