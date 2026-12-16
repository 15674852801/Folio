import Foundation

/// Runtime CPU architectures the updater can validate a downloaded executable against.
public enum RuntimeArchitecture: String, Sendable, Equatable, CaseIterable {
    case arm64
    case x86_64

    /// Architecture of the currently running process (`arm64` on Apple Silicon, `x86_64` on Intel
    /// or when the app runs translated under Rosetta).
    public static var current: RuntimeArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    /// Parses architecture identifiers/markers such as `arm64`, `arm64e`, `aarch64`, `x86_64`,
    /// `x86-64`, `amd64`, `x64`, `intel` (case-insensitive).
    public init?(identifier: String) {
        let lower = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("arm64") || lower.contains("aarch64") {
            self = .arm64
        } else if lower.contains("x86_64")
            || lower.contains("x86-64")
            || lower.contains("amd64")
            || lower.contains("x64")
            || lower.contains("intel") {
            self = .x86_64
        } else {
            return nil
        }
    }
}

/// Errors raised while parsing a Mach-O / Fat (universal) header natively, without `lipo`.
public enum MachOArchitectureError: LocalizedError, Equatable, Sendable {
    case unreadableFile(String)
    case truncatedHeader
    case unsupportedFormat
    case invalidFatHeader(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let detail):
            return "无法读取可执行文件：\(detail)"
        case .truncatedHeader:
            return "Mach-O 头被截断"
        case .unsupportedFormat:
            return "不是有效的 Mach-O 可执行文件"
        case .invalidFatHeader(let detail):
            return "Fat/Universal 头无效：\(detail)"
        }
    }
}

/// Parsed architecture information for a thin or fat (universal) Mach-O binary.
public struct MachOBinaryArchitectureInfo: Equatable, Sendable {
    /// Runtime architectures present in the binary. `arm64e` maps to `.arm64`, `x86_64h` to
    /// `.x86_64`; 32-bit slices are reported in `detectedDescription` but never satisfy a runtime
    /// architecture check.
    public let architectures: Set<RuntimeArchitecture>
    /// Human-readable names of every slice declared in the header (for diagnostics/messages).
    public let sliceNames: [String]
    /// `true` for FAT/universal binaries, `false` for thin Mach-O binaries.
    public let isFat: Bool

    public init(architectures: Set<RuntimeArchitecture>, sliceNames: [String], isFat: Bool) {
        self.architectures = architectures
        self.sliceNames = sliceNames
        self.isFat = isFat
    }

    public func supports(_ architecture: RuntimeArchitecture) -> Bool {
        architectures.contains(architecture)
    }

    /// Description used in user-facing mismatch messages, e.g. `x86_64` or `arm64, x86_64`.
    public var detectedDescription: String {
        guard !sliceNames.isEmpty else { return "未包含 arm64 / x86_64 架构" }
        return sliceNames.joined(separator: ", ")
    }
}

/// Native Mach-O / Fat header reader used to verify that an extracted update executable matches
/// the host CPU without depending on `lipo` or any external tool.
///
/// Supported layouts:
/// - thin 32-bit and 64-bit Mach-O headers, both little-endian (macOS default) and big-endian;
/// - fat/universal headers (`FAT_MAGIC`), including `FAT_MAGIC_64` and both byte orders.
public enum MachOArchitectureInspector {
    // CPU types from <mach/machine.h>.
    private static let cpuTypeX86: UInt32 = 7
    private static let cpuTypeX86_64: UInt32 = 0x0100_0007
    private static let cpuTypeArm: UInt32 = 12
    private static let cpuTypeArm64: UInt32 = 0x0100_000C
    private static let cpuTypeArm64_32: UInt32 = 0x0200_000C

    // CPU subtypes used to spell arm64e / x86_64h in diagnostics.
    private static let cpuSubtypeArm64e: UInt32 = 2
    private static let cpuSubtypeX86_64h: UInt32 = 8

    // Magic values as read in big-endian byte order. On disk:
    // - fat headers are usually big-endian (`CA FE BA BE`), little-endian variants also exist;
    // - thin headers are usually little-endian (`CF FA ED FE` / `CE FA ED FE`).
    private static let fatMagic: UInt32 = 0xCAFE_BABE
    private static let fatCigam: UInt32 = 0xBEBA_FECA
    private static let fatMagic64: UInt32 = 0xCAFE_BABF
    private static let fatCigam64: UInt32 = 0xBFBA_FECA
    private static let machMagic: UInt32 = 0xFEED_FACE   // big-endian 32-bit
    private static let machMagic64: UInt32 = 0xFEED_FACF // big-endian 64-bit
    private static let machCigam: UInt32 = 0xCEFA_EDFE   // little-endian 32-bit
    private static let machCigam64: UInt32 = 0xCFFA_EDFE // little-endian 64-bit

    /// Maximum number of fat slices we are willing to read from a header (real universal binaries
    /// contain a handful; a larger count indicates a corrupt or hostile header).
    private static let maxFatSliceCount = 64

    /// Extracts the header size per fat slice: `fat_arch` is 20 bytes, `fat_arch_64` is 32 bytes.
    private static let fatArchSize = 20
    private static let fatArch64Size = 32

    /// Parses the Mach-O / fat header of the file at `url`.
    public static func inspect(fileAt url: URL) throws -> MachOBinaryArchitectureInfo {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // The largest table we accept is 8 + 64 * 32 = 2056 bytes, so 4 KiB covers the header
            // while avoiding reading the whole executable into memory.
            data = try handle.read(upToCount: 4096) ?? Data()
        } catch {
            throw MachOArchitectureError.unreadableFile(error.localizedDescription)
        }
        return try inspect(data: data)
    }

    /// Parses a Mach-O / fat header from raw bytes (used by tests and `inspect(fileAt:)`).
    public static func inspect(data: Data) throws -> MachOBinaryArchitectureInfo {
        guard data.count >= 4 else {
            throw MachOArchitectureError.truncatedHeader
        }
        let magicBE = readUInt32(data, at: 0, littleEndian: false)!

        switch magicBE {
        case fatMagic:
            return try parseFat(data, littleEndian: false, is64: false)
        case fatCigam:
            return try parseFat(data, littleEndian: true, is64: false)
        case fatMagic64:
            return try parseFat(data, littleEndian: false, is64: true)
        case fatCigam64:
            return try parseFat(data, littleEndian: true, is64: true)
        case machMagic, machMagic64:
            // Big-endian thin Mach-O (32-bit and 64-bit share the same cputype offset/width).
            return try parseThin(data, littleEndian: false)
        case machCigam, machCigam64:
            // Little-endian thin Mach-O (32-bit and 64-bit share the same cputype offset/width).
            return try parseThin(data, littleEndian: true)
        default:
            throw MachOArchitectureError.unsupportedFormat
        }
    }

    // MARK: - Thin headers

    private static func parseThin(_ data: Data, littleEndian: Bool) throws -> MachOBinaryArchitectureInfo {
        // mach_header: magic(4) cputype(4) cpusubtype(4) ...; mach_header_64 adds `reserved` at the end.
        guard data.count >= 12 else {
            throw MachOArchitectureError.truncatedHeader
        }
        let cpuType = readUInt32(data, at: 4, littleEndian: littleEndian)!
        let cpuSubtype = readUInt32(data, at: 8, littleEndian: littleEndian)!
        return makeInfo(slices: [(cpuType, cpuSubtype)], isFat: false)
    }

    // MARK: - Fat / Universal headers

    private static func parseFat(
        _ data: Data,
        littleEndian: Bool,
        is64: Bool
    ) throws -> MachOBinaryArchitectureInfo {
        // fat_header: magic(4) nfat_arch(4)
        guard data.count >= 8 else {
            throw MachOArchitectureError.truncatedHeader
        }
        let sliceCountRaw = readUInt32(data, at: 4, littleEndian: littleEndian)!
        let sliceCount = Int(sliceCountRaw)
        guard sliceCount > 0 else {
            throw MachOArchitectureError.invalidFatHeader("未声明任何架构切片")
        }
        guard sliceCount <= maxFatSliceCount else {
            throw MachOArchitectureError.invalidFatHeader("声明的架构切片数量过多（\(sliceCount)）")
        }

        let entrySize = is64 ? fatArch64Size : fatArchSize
        let requiredLength = 8 + sliceCount * entrySize
        guard data.count >= requiredLength else {
            throw MachOArchitectureError.truncatedHeader
        }

        var slices: [(UInt32, UInt32)] = []
        slices.reserveCapacity(sliceCount)
        for index in 0..<sliceCount {
            // Both fat_arch and fat_arch_64 start with cputype(4) + cpusubtype(4).
            let base = 8 + index * entrySize
            let cpuType = readUInt32(data, at: base, littleEndian: littleEndian)!
            let cpuSubtype = readUInt32(data, at: base + 4, littleEndian: littleEndian)!
            slices.append((cpuType, cpuSubtype))
        }
        return makeInfo(slices: slices, isFat: true)
    }

    // MARK: - Helpers

    private static func makeInfo(
        slices: [(cpuType: UInt32, cpuSubtype: UInt32)],
        isFat: Bool
    ) -> MachOBinaryArchitectureInfo {
        var architectures = Set<RuntimeArchitecture>()
        var sliceNames: [String] = []
        sliceNames.reserveCapacity(slices.count)

        for slice in slices {
            switch slice.cpuType {
            case cpuTypeArm64:
                // arm64e is a pointer-authentication variant of arm64 and runs on the same CPUs.
                architectures.insert(.arm64)
            case cpuTypeX86_64:
                architectures.insert(.x86_64)
            default:
                break
            }
            sliceNames.append(cpuName(cpuType: slice.cpuType, cpuSubtype: slice.cpuSubtype))
        }

        return MachOBinaryArchitectureInfo(
            architectures: architectures,
            sliceNames: sliceNames,
            isFat: isFat
        )
    }

    private static func cpuName(cpuType: UInt32, cpuSubtype: UInt32) -> String {
        let subtype = cpuSubtype & 0x00FF_FFFF
        switch cpuType {
        case cpuTypeArm64:
            return subtype == cpuSubtypeArm64e ? "arm64e" : "arm64"
        case cpuTypeX86_64:
            return subtype == cpuSubtypeX86_64h ? "x86_64h" : "x86_64"
        case cpuTypeArm:
            return "arm"
        case cpuTypeX86:
            return "i386"
        case cpuTypeArm64_32:
            return "arm64_32"
        default:
            return String(format: "cpu(0x%08x)", cpuType)
        }
    }

    /// Reads a 32-bit integer at `offset` from `data`, interpreting it in the requested byte order.
    /// Returns `nil` when fewer than 4 bytes are available.
    private static func readUInt32(_ data: Data, at offset: Int, littleEndian: Bool) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let value = data.withUnsafeBytes { buffer -> UInt32 in
            let raw = buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            return littleEndian ? UInt32(littleEndian: raw) : UInt32(bigEndian: raw)
        }
        return value
    }
}
