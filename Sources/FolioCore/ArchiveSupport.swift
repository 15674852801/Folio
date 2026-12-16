import Foundation
import CryptoKit
import Darwin

/// True when `error` is, or wraps (e.g. Foundation's `NSCocoaErrorDomain` write failure with an
/// underlying POSIX error), a broken-pipe `EPIPE`. Used by the streaming subprocess pipeline to
/// distinguish "the child exited early" from a genuine local read/write failure: macOS
/// `FileHandle.write` reports EPIPE as Cocoa error 512 wrapping `NSPOSIXErrorDomain` 32.
func isBrokenPipeError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPIPE) {
        return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
       isBrokenPipeError(underlying) {
        return true
    }
    return false
}

// MARK: - Archive Tool Environment

/// A clean, deterministic environment for invoking archive tools (`bsdtar`, `zip`, `unzip`).
///
/// A GUI `.app` launched from Finder/Dock has no `LANG` / `LC_CTYPE`, and may inherit
/// `LC_ALL=C`. Under a C locale `bsdtar` prints every non-ASCII filename as octal escapes
/// (`\344\270\255...`). We never inherit the caller's environment for archive tools; instead we
/// pass this explicit environment with a UTF-8 character type (so filenames round-trip as UTF-8),
/// C time/messages (so month names and errors are stable English) and UTC.
enum ArchiveToolEnvironment {
    static let clean: [String: String] = {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "LC_CTYPE": "UTF-8",
            "LC_MESSAGES": "C",
            "LC_TIME": "C",
            "LC_COLLATE": "C",
            "LC_NUMERIC": "C",
            "TZ": "UTC"
        ]
        let tmp = NSTemporaryDirectory()
        if !tmp.isEmpty {
            env["TMPDIR"] = tmp
        }
        return env
    }()
}

// MARK: - Archive File Stamp (exact identity for caching)

/// Precise archive-file identity used for both index caching and materialized-entry cache keys.
/// Uses `stat(2)` nanoseconds so two same-size rewrites within the same second still invalidate.
struct ArchiveFileStamp: Equatable, Sendable {
    let size: Int64
    let mtimeSeconds: Int64
    let mtimeNanoseconds: Int64
    let inode: UInt64

    var modifiedAt: Date {
        Date(timeIntervalSince1970: TimeInterval(mtimeSeconds) + TimeInterval(mtimeNanoseconds) / 1_000_000_000)
    }

    static func read(atPath path: String) -> ArchiveFileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return ArchiveFileStamp(
            size: Int64(info.st_size),
            mtimeSeconds: Int64(info.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            inode: UInt64(info.st_ino)
        )
    }
}

// MARK: - Streaming File Hash & Materialized-Cache Sidecar

/// Streaming content hash for materialized archive entries.
///
/// A cache hit re-hashes the cached file rather than trusting its size and mtime, so silent
/// external tampering of equal length (same size, even same mtime) is detected and repaired by
/// re-extracting the member from the archive.
enum ArchiveFileHash {
    /// Returns the lowercase hex SHA-256 of the file at `path`, or `nil` if it cannot be opened/read.
    static func sha256Hex(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            // Per-chunk autorelease pool: hashing is used on large materialized working copies and
            // cache entries, and Foundation's read buffers would otherwise pile up in the caller's
            // pool for the duration of the file.
            let chunk: Data?
            let readResult: Result<Data?, Error> = autoreleasepool {
                do {
                    return .success(try handle.read(upToCount: 256 * 1024))
                } catch {
                    return .failure(error)
                }
            }
            switch readResult {
            case .success(let data): chunk = data
            case .failure: return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// `lstat`-based file type inspection for cache entries: never follows symlinks, so a planted
/// link (including a dangling one) can never be mistaken for a valid cached regular file.
enum ArchiveFileIdentity {
    /// Size in bytes when `path` is a regular file; `nil` for directories, symlinks, FIFOs, etc.
    static func regularFileSize(atPath path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(info.st_size)
    }
}

/// Sidecar metadata stored next to a materialized cache entry (`<keyHash>.folio-cache-meta`).
///
/// The sidecar is short (key hash only, never the entry name) and records the format version,
/// byte size and SHA-256 of the cached bytes. A cache hit requires the sidecar to exist, decode,
/// match the version and size, and match a freshly computed hash of the cached file.
struct ArchiveCacheMetadata: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let size: Int64
    let sha256: String
}

enum ArchiveMaterializedCache {
    /// Sidecar suffix; the full name is `<64-hex-key>.folio-cache-meta` (80 UTF-16 units, safe).
    static let metadataSuffix = ".folio-cache-meta"

    static func metadataURL(in cacheDirectory: URL, keyHash: String) -> URL {
        cacheDirectory.appendingPathComponent("\(keyHash)\(metadataSuffix)", isDirectory: false)
    }

    static func readMetadata(at url: URL) -> ArchiveCacheMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ArchiveCacheMetadata.self, from: data)
    }

    static func writeMetadata(_ metadata: ArchiveCacheMetadata, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(metadata).write(to: url, options: .atomic)
    }
}

// MARK: - Materialized Entry Cache Key

/// Builds stable, collision-resistant cache keys and safe on-disk cache filenames for entries
/// streamed out of archives. SHA-256 replaces Swift's randomized `hashValue` (and avoids
/// `abs(Int.min)` traps) while covering archive path, size, exact mtime, entry path, the filename
/// encoding override and the member identity (`entryIndex`).
enum ArchiveCacheKey {
    private static let formatVersion = "folio-archive-cache-v3"

    /// - Parameters:
    ///   - encodingOverride: The encoding selection used to decode member names. Included so the
    ///     same entry browsed under `.auto` and under a forced legacy codec never shares a cache
    ///     file (the decoded path can differ between the two).
    ///   - entryIndex: Archive-order identity of the member. Included so two members whose decoded
    ///     display paths collide (duplicates disambiguated as `dup.txt` / `dup (2).txt`) never share
    ///     a cache file. Defaults keep the original three-argument call sites source-compatible.
    static func hash(
        archivePath: String,
        stamp: ArchiveFileStamp,
        entryPath: String,
        encodingOverride: ArchiveFilenameEncodingOverride = .auto,
        entryIndex: Int? = nil
    ) -> String {
        let material = [
            formatVersion,
            archivePath,
            String(stamp.size),
            String(stamp.mtimeSeconds),
            String(stamp.mtimeNanoseconds),
            String(stamp.inode),
            entryPath,
            encodingOverride.rawValue,
            entryIndex.map(String.init) ?? "none"
        ].joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Last path component of the archive member, sanitized for safe use as a cache filename
    /// while preserving the extension so Quick Look and document apps can infer the file type.
    static func safeCacheFileName(for entryPath: String) -> String {
        let last = (entryPath as NSString).lastPathComponent
        var sanitized = ""
        sanitized.reserveCapacity(last.count)
        for scalar in last.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F {
                sanitized.append("_")
            } else {
                sanitized.unicodeScalars.append(scalar)
            }
        }
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            sanitized = "file"
        }

        // The caller prefixes the cache filename with "<sha256>-" (65 ASCII chars). APFS/HFS+
        // enforce a 255 UTF-16-unit filename limit, so budget by UTF-16 units including that
        // prefix: 65 + 180 = 245 < 255. (Counting Characters/bytes undercounts non-BMP emoji:
        // 99 emoji are only 99 Characters but 194 UTF-16 units and previously overflowed the FS.)
        let maxSafeNameUTF16Units = 180
        if sanitized.utf16.count > maxSafeNameUTF16Units {
            let ext = (sanitized as NSString).pathExtension
            let extSuffix = ext.isEmpty ? "" : "." + ext
            var truncated = ""
            if extSuffix.utf16.count <= maxSafeNameUTF16Units / 2 {
                let base = (sanitized as NSString).deletingPathExtension
                var used = 0
                let budget = max(0, maxSafeNameUTF16Units - extSuffix.utf16.count)
                for character in base {
                    let units = character.utf16.count
                    if used + units > budget { break }
                    truncated.append(character)
                    used += units
                }
                if !truncated.isEmpty {
                    truncated += extSuffix
                }
            }
            if truncated.isEmpty {
                // Pathological extension longer than the budget: truncate the whole name.
                var used = 0
                for character in sanitized {
                    let units = character.utf16.count
                    if used + units > maxSafeNameUTF16Units { break }
                    truncated.append(character)
                    used += units
                }
            }
            sanitized = truncated
        }
        return sanitized
    }
}

// MARK: - Literal Member Patterns for bsdtar / unzip

/// Archive command-line tools interpret member arguments as glob patterns (`* ? [ ]`) and treat
/// a leading `-` as an option. These helpers make literal member names safe to pass on argv.
enum ArchiveMemberPattern {
    /// Escapes glob metacharacters for libarchive's fnmatch-style member matching.
    /// Callers must pass `--` before the pattern so leading `-` names are not parsed as options.
    static func bsdtarLiteral(_ name: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(name.count + 8)
        for ch in name {
            switch ch {
            case "\\", "*", "?", "[", "]", "{", "}":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }
        return escaped
    }

    /// Info-ZIP `unzip` also treats member arguments as wildcard patterns and honors backslash
    /// escapes. A leading `-` is accepted after the archive argument, so only glob chars are escaped.
    static func unzipLiteral(_ name: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(name.count + 8)
        for ch in name {
            switch ch {
            case "\\", "*", "?", "[", "]":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }
        return escaped
    }
}

// MARK: - bsdtar Listing Parser (non-ZIP formats: tar/tgz/7z/...)

struct ParsedArchiveMember: Sendable {
    /// Zero-based archive order index (stable identity for duplicate member names).
    let entryIndex: Int
    let rawName: String
    let normalizedPath: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    let modifiedAt: Date?
    let posixPermissions: Int?
}

/// Parses `bsdtar -tf` (exact member names) together with `bsdtar -tvf` (mode, size, date).
///
/// `-tvf` alone is ambiguous: a symlink is rendered as `name -> target`, a hardlink as
/// `name link to target`, and regular files may legitimately contain ` -> ` or ` link to ` in
/// their names. Aligning each verbose line with the ordered `-tf` name list removes that
/// ambiguity, and names containing `* ? [ ] \`, spaces, Chinese/emoji, NFD, `->`, or `link to`
/// are preserved verbatim. Names are decoded as UTF-8 with legacy-encoding fallback.
enum BsdtarListingParser {
    static func parse(
        namesOutput: Data,
        verboseOutput: Data,
        encodingOverride: ArchiveFilenameEncodingOverride = .auto
    ) -> [ParsedArchiveMember] {
        // bsdtar escapes backslashes and control characters (including newlines) in list output,
        // e.g. `a\b.txt` prints as `a\\b.txt` and a tab as `\t`. Undo that on the raw bytes before
        // decoding filenames so literal backslashes/control characters survive.
        let nameLines = splitLines(namesOutput).map {
            ArchiveFilenameDecoder.decodeLegacyName(unescapeBsdtarName($0), override: encodingOverride)
        }
        let verboseLines = splitLines(verboseOutput)
        let aligned = nameLines.count == verboseLines.count

        var members: [ParsedArchiveMember] = []
        members.reserveCapacity(verboseLines.count)
        for (lineIndex, lineData) in verboseLines.enumerated() {
            guard !lineData.isEmpty else { continue }
            let expectedName = aligned ? nameLines[lineIndex] : nil
            guard let verbose = parseVerboseLine(lineData) else { continue }

            // When `-tf` and `-tvf` line counts align, the `-tf` name is authoritative: it is
            // the exact member name and preserves leading/trailing spaces that `-tvf`'s
            // column padding makes ambiguous. Only fall back to parsing `-tvf`'s remainder
            // when alignment fails.
            let rawName: String
            let isSymlink: Bool
            if let expectedName, !expectedName.isEmpty {
                rawName = expectedName
                isSymlink = verbose.typeChar == "l"
            } else {
                let remainder = ArchiveFilenameDecoder.decodeLegacyName(
                    unescapeBsdtarName(verbose.remainder),
                    override: encodingOverride
                )
                let resolved = resolveName(
                    remainder: remainder,
                    expectedName: expectedName,
                    typeChar: verbose.typeChar
                )
                rawName = resolved.name
                isSymlink = resolved.isSymlink
            }

            let isDirectory = verbose.typeChar == "d" || rawName.hasSuffix("/")
            var normalized = rawName
            while normalized.hasPrefix("./") {
                normalized = String(normalized.dropFirst(2))
            }
            normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if normalized == "." || normalized.isEmpty { continue }

            let size = Int64(verbose.sizeToken) ?? 0
            let mode = parsePOSIXMode(verbose.modeToken)
            let date = parseBsdtarDate(
                month: verbose.monthToken,
                day: verbose.dayToken,
                timeOrYear: verbose.timeOrYearToken
            )

            members.append(ParsedArchiveMember(
                entryIndex: lineIndex,
                rawName: rawName,
                normalizedPath: normalized,
                isDirectory: isDirectory,
                isSymlink: isSymlink,
                size: isDirectory ? 0 : size,
                modifiedAt: date,
                posixPermissions: mode
            ))
        }
        return members
    }

    // MARK: Line Parsing

    private struct VerboseLine {
        let typeChar: Character
        let modeToken: String
        let sizeToken: String
        let monthToken: String
        let dayToken: String
        let timeOrYearToken: String
        let remainder: Data
    }

    private static func parseVerboseLine(_ line: Data) -> VerboseLine? {
        guard line.count > 12 else { return nil }
        var idx = line.startIndex
        var tokens: [Data] = []
        var tokenStart: Data.Index?

        while idx < line.endIndex && tokens.count < 8 {
            let byte = line[idx]
            if isWhitespace(byte) {
                if let start = tokenStart {
                    tokens.append(line.subdata(in: start..<idx))
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = idx
            }
            idx = line.index(after: idx)
        }
        if let start = tokenStart {
            tokens.append(line.subdata(in: start..<idx))
        }
        guard tokens.count == 8 else { return nil }
        while idx < line.endIndex && isWhitespace(line[idx]) {
            idx = line.index(after: idx)
        }
        // A member name may consist solely of spaces (e.g. `" "`): `-tvf` column padding makes
        // it indistinguishable from the separator, so the remainder can legitimately be empty.
        // The aligned `-tf` name list supplies the authoritative name in that case.
        let remainder = idx < line.endIndex ? line.subdata(in: idx..<line.endIndex) : Data()

        let modeToken = String(decoding: tokens[0], as: UTF8.self)
        guard let firstByte = tokens[0].first else { return nil }
        let typeChar = Character(UnicodeScalar(firstByte))
        // Accept regular/dir/symlink/hardlink/device/fifo/socket type markers.
        guard "-dlhbcps".contains(typeChar) else { return nil }

        return VerboseLine(
            typeChar: typeChar,
            modeToken: modeToken,
            sizeToken: String(decoding: tokens[4], as: UTF8.self),
            monthToken: String(decoding: tokens[5], as: UTF8.self),
            dayToken: String(decoding: tokens[6], as: UTF8.self),
            timeOrYearToken: String(decoding: tokens[7], as: UTF8.self),
            remainder: remainder
        )
    }

    private static func resolveName(
        remainder: String,
        expectedName: String?,
        typeChar: Character
    ) -> (name: String, isSymlink: Bool) {
        if let expectedName {
            if remainder == expectedName {
                return (expectedName, typeChar == "l")
            }
            if remainder.hasPrefix(expectedName + " -> ") {
                return (expectedName, true)
            }
            if remainder.hasPrefix(expectedName + " link to ") {
                return (expectedName, false)
            }
        }

        // Fallback: align by index failed (e.g. output formats differ) — use the type marker.
        var name = remainder
        var isSymlink = typeChar == "l"
        if typeChar == "l", let arrow = name.range(of: " -> ") {
            name = String(name[..<arrow.lowerBound])
            isSymlink = true
        } else if typeChar == "h", let linkRange = name.range(of: " link to ") {
            name = String(name[..<linkRange.lowerBound])
            isSymlink = false
        }
        return (name, isSymlink)
    }

    private static func parsePOSIXMode(_ modeStr: String) -> Int? {
        guard modeStr.count >= 10 else { return nil }
        let chars = Array(modeStr)
        var mode = 0
        let map: [(Int, Character, Int)] = [
            (1, "r", 0o400), (2, "w", 0o200), (3, "x", 0o100),
            (4, "r", 0o040), (5, "w", 0o020), (6, "x", 0o010),
            (7, "r", 0o004), (8, "w", 0o002), (9, "x", 0o001)
        ]
        for (i, expected, bit) in map {
            if chars[i] == expected || (expected == "x" && (chars[i] == "s" || chars[i] == "t")) {
                mode |= bit
            }
        }
        return mode
    }

    private static func parseBsdtarDate(month: String, day: String, timeOrYear: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if timeOrYear.contains(":") {
            let year = Calendar(identifier: .gregorian).component(.year, from: Date())
            formatter.dateFormat = "MMM d HH:mm yyyy"
            return formatter.date(from: "\(month) \(day) \(timeOrYear) \(year)")
        } else {
            formatter.dateFormat = "MMM d yyyy"
            return formatter.date(from: "\(month) \(day) \(timeOrYear)")
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }

    /// Reverses bsdtar's `safe_print` escaping: `\\`, `\n`, `\r`, `\t`, `\a`, `\b`, `\f`, `\v`,
    /// and 3-digit octal escapes (`\344`). Non-escape backslashes are preserved as-is.
    static func unescapeBsdtarName(_ data: Data) -> Data {
        guard data.contains(0x5C) else { return data }
        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            guard byte == 0x5C, i + 1 < bytes.count else {
                out.append(byte)
                i += 1
                continue
            }
            let next = bytes[i + 1]
            switch next {
            case 0x5C: out.append(0x5C); i += 2
            case 0x61: out.append(0x07); i += 2 // \a
            case 0x62: out.append(0x08); i += 2 // \b
            case 0x66: out.append(0x0C); i += 2 // \f
            case 0x6E: out.append(0x0A); i += 2 // \n
            case 0x72: out.append(0x0D); i += 2 // \r
            case 0x74: out.append(0x09); i += 2 // \t
            case 0x76: out.append(0x0B); i += 2 // \v
            case 0x30...0x37:
                // Up to three octal digits (bsdtar always emits three for non-printables).
                var value = 0
                var digits = 0
                var j = i + 1
                while j < bytes.count, digits < 3, bytes[j] >= 0x30, bytes[j] <= 0x37 {
                    value = (value << 3) | Int(bytes[j] - 0x30)
                    digits += 1
                    j += 1
                }
                out.append(UInt8(value & 0xFF))
                i = j
            default:
                out.append(byte)
                i += 1
            }
        }
        return Data(out)
    }

    private static func splitLines(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        var lines: [Data] = []
        var start = data.startIndex
        var cursor = data.startIndex
        while cursor < data.endIndex {
            if data[cursor] == 0x0A {
                var lineEnd = cursor
                if lineEnd > start, data[data.index(before: lineEnd)] == 0x0D {
                    lineEnd = data.index(before: lineEnd)
                }
                lines.append(data.subdata(in: start..<lineEnd))
                start = data.index(after: cursor)
            }
            cursor = data.index(after: cursor)
        }
        if start < data.endIndex {
            var lineEnd = data.endIndex
            if lineEnd > start, data[data.index(before: lineEnd)] == 0x0D {
                lineEnd = data.index(before: lineEnd)
            }
            lines.append(data.subdata(in: start..<lineEnd))
        }
        return lines
    }
}
