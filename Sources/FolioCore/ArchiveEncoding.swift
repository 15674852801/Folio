import Foundation

// MARK: - Per-Archive Filename Encoding Override

/// Manual filename-encoding override for an archive whose automatic detection is ambiguous
/// (for example a single Windows GBK entry whose bytes are also valid UTF-8).
///
/// `.auto` keeps the existing UTF-8-first + legacy-detection + archive-consensus behaviour.
/// Non-auto values force the raw central-directory name bytes through the chosen codec for
/// members without an authoritative UTF-8 marker (ASCII stays ASCII; chosen legacy codecs are
/// decoded leniently if a byte sequence is invalid). Names carrying general-purpose bit 11 or a
/// validated Info-ZIP Unicode Path extra keep their UTF-8 decoding, so a mixed archive's properly
/// flagged UTF-8 members are not mojibaked while the override fixes ambiguous legacy names.
public enum ArchiveFilenameEncodingOverride: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case auto = "auto"
    case utf8 = "utf8"
    case gb18030 = "gb18030"
    case big5 = "big5"
    case shiftJIS = "shiftJIS"
    case eucKR = "eucKR"
    case cp437 = "cp437"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自动识别"
        case .utf8: return "UTF-8"
        case .gb18030: return "GB18030 / GBK"
        case .big5: return "Big5"
        case .shiftJIS: return "Shift-JIS"
        case .eucKR: return "EUC-KR"
        case .cp437: return "CP437"
        }
    }

    public var shortDisplayName: String {
        switch self {
        case .auto: return "自动"
        case .utf8: return "UTF-8"
        case .gb18030: return "GBK"
        case .big5: return "Big5"
        case .shiftJIS: return "SJIS"
        case .eucKR: return "EUC-KR"
        case .cp437: return "CP437"
        }
    }
}

// MARK: - Process-Wide Registry

/// Process-wide map from canonical archive host path to the user's chosen filename-encoding
/// override. Shared by `ArchiveFileProvider`, `VFSRouter`, and `ArchiveUtility.extract` so full
/// extraction obeys the same selection as browsing. Entries are in-memory only (a manual
/// troubleshooting choice, not persisted preferences).
public final class ArchiveEncodingRegistry: @unchecked Sendable {
    public static let shared = ArchiveEncodingRegistry()

    private let lock = NSLock()
    private var overrides: [String: ArchiveFilenameEncodingOverride] = [:]

    public init() {}

    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func override(forArchivePath path: String) -> ArchiveFilenameEncodingOverride {
        let key = Self.canonicalPath(path)
        return lock.withLock { overrides[key] ?? .auto }
    }

    public func setOverride(_ override: ArchiveFilenameEncodingOverride, forArchivePath path: String) {
        let key = Self.canonicalPath(path)
        lock.withLock {
            if override == .auto {
                overrides.removeValue(forKey: key)
            } else {
                overrides[key] = override
            }
        }
    }

    public func removeOverride(forArchivePath path: String) {
        let key = Self.canonicalPath(path)
        _ = lock.withLock { overrides.removeValue(forKey: key) }
    }

    public func removeAll() {
        lock.withLock { overrides.removeAll() }
    }
}
