import Testing
import Foundation
import Compression
import Dispatch
@testable import FolioCore

// MARK: - Suite

@Suite("ZIPArchiveReader Tests")
struct ZIPArchiveReaderTests {

    // MARK: - Temp Directory Helper

    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZIPArchiveReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    /// Async variant for tests that await non-blocking signals instead of blocking a cooperative
    /// thread with a semaphore wait.
    private func withTempDirectoryAsync(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZIPArchiveReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    // MARK: - Concurrency Test Helpers

    /// Thread-safe progress log for callbacks that may run on the extraction thread.
    private final class ArchiveTestBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func mutate<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }

        var current: Value {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Captures the outcome of an extraction running on a background queue.
    private final class ExtractionOutcomeBox: @unchecked Sendable {
        enum Outcome: Equatable {
            case success
            case cancellation
            case failure(String)
        }

        private let lock = NSLock()
        private var value: Outcome?

        func record(_ outcome: Outcome) {
            lock.lock()
            value = outcome
            lock.unlock()
        }

        var current: Outcome? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    // MARK: - Encoding Helpers (fixture bytes encoded with Foundation, decoded by the code under test)

    private func encoded(_ text: String, _ cf: CFStringEncodings) -> Data {
        let encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf.rawValue))
        )
        guard let data = text.data(using: encoding, allowLossyConversion: false) else {
            fatalError("Fixture encoding failed for \(text)")
        }
        return data
    }

    private func gbk(_ text: String) -> Data { encoded(text, .GB_18030_2000) }
    private func big5(_ text: String) -> Data { encoded(text, .big5) }
    private func cp932(_ text: String) -> Data { encoded(text, .dosJapanese) }
    private func cp949(_ text: String) -> Data { encoded(text, .dosKorean) }
    private func cp437(_ text: String) -> Data { encoded(text, .dosLatinUS) }

    // MARK: - Error Matching Helpers

    private func expectZIPError(_ body: () throws -> Void, matches: (ZIPArchiveError) -> Bool) {
        do {
            try body()
            Issue.record("Expected ZIPArchiveError, but the call succeeded")
        } catch let error as ZIPArchiveError {
            #expect(matches(error), "Unexpected ZIPArchiveError: \(error)")
        } catch {
            Issue.record("Expected ZIPArchiveError, got \(error)")
        }
    }

    private func isNotZIP(_ error: ZIPArchiveError) -> Bool {
        if case .notZIPArchive = error { return true }
        return false
    }

    private func isMalformed(_ error: ZIPArchiveError) -> Bool {
        if case .malformedArchive = error { return true }
        return false
    }

    private func isUnsupported(_ error: ZIPArchiveError) -> Bool {
        if case .unsupportedFeature = error { return true }
        return false
    }

    private func isNotFound(_ error: ZIPArchiveError) -> Bool {
        if case .entryNotFound = error { return true }
        return false
    }

    private func isExtractionFailed(_ error: ZIPArchiveError) -> Bool {
        if case .extractionFailed = error { return true }
        return false
    }

    // MARK: - Raw ZIP Builder (no external tools; raw bytes built directly in Swift)

    private struct RawEntry {
        var name: Data
        var data = Data()
        var method: UInt16 = 0
        var flags: UInt16 = 0
        /// Unix mode (file type + permission bits), stored in the upper 16 bits of external attributes.
        var unixMode: UInt16? = nil
        var hostOS: UInt8 = 3
        var dosAttributes: UInt8 = 0
        var modifiedDos: (date: UInt16, time: UInt16)? = nil
        var extendedTimestamp: Int64? = nil
        var unicodePathExtra: String? = nil
        var unicodePathCRCOverride: UInt32? = nil
        var extra: Data = Data()
        var dataDescriptor = false
        var crcOverride: UInt32? = nil
        var uncompressedSizeOverride: Int64? = nil
    }

    private struct BuiltZIP {
        let data: Data
        let localOffsets: [Int]
    }

    private static let defaultDOSDate: UInt16 = (((2024 - 1980) << 9) | (5 << 5) | 6)
    private static let defaultDOSTime: UInt16 = ((7 << 11) | (8 << 5) | (10 / 2))

    private func dos(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> (date: UInt16, time: UInt16) {
        let date = UInt16(((year - 1980) << 9) | (month << 5) | day)
        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        return (date, time)
    }

    /// Raw DEFLATE encoding via Apple's Compression framework (`COMPRESSION_ZLIB` is raw DEFLATE
    /// without a zlib header). One fixture below uses a precomputed Python/zlib blob instead so
    /// the decoder is also validated against an independent encoder.
    private func rawDeflate(_ input: Data) -> Data {
        if input.isEmpty { return Data([0x03, 0x00]) }
        let capacity = max(input.count + 64, 128)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            input.withUnsafeBytes { src in
                compression_encode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        precondition(written > 0, "Test fixture DEFLATE encoding failed")
        return output.prefix(written)
    }

    private func appendU16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendU32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private func appendU64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 0, to: 64, by: 8) {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }

    /// Builds a ZIP archive from scratch: local headers, central directory, optional data
    /// descriptors (flag 0x0008 with zeroed local sizes), optional ZIP64 records/extras, comment.
    private func buildZIP(_ entries: [RawEntry], comment: Data = Data(), zip64: Bool = false) -> BuiltZIP {
        var output = Data()
        var central = Data()
        var localOffsets: [Int] = []
        localOffsets.reserveCapacity(entries.count)

        for entry in entries {
            let name = entry.name
            var flags = entry.flags
            if entry.dataDescriptor { flags |= 0x0008 }
            let crc = entry.crcOverride ?? zipCRC32(entry.data)
            let uncompressed = entry.uncompressedSizeOverride ?? Int64(entry.data.count)
            let compressed: Data
            switch entry.method {
            case 0: compressed = entry.data
            case 8: compressed = rawDeflate(entry.data)
            default: compressed = entry.data
            }
            let dosValue = entry.modifiedDos ?? (Self.defaultDOSDate, Self.defaultDOSTime)
            let localOffset = output.count
            localOffsets.append(localOffset)

            // Local extra: ZIP64 (uncompressed, compressed).
            var localExtra = Data()
            if zip64 {
                appendU16(0x0001, to: &localExtra)
                appendU16(16, to: &localExtra)
                appendU64(UInt64(uncompressed), to: &localExtra)
                appendU64(UInt64(compressed.count), to: &localExtra)
            }

            // ---- Local file header ----
            appendU32(0x0403_4b50, to: &output)
            appendU16(zip64 ? 45 : 20, to: &output)
            appendU16(flags, to: &output)
            appendU16(entry.method, to: &output)
            appendU16(dosValue.time, to: &output)
            appendU16(dosValue.date, to: &output)
            appendU32(entry.dataDescriptor ? 0 : crc, to: &output)
            if zip64 {
                appendU32(0xFFFF_FFFF, to: &output)
                appendU32(0xFFFF_FFFF, to: &output)
            } else if entry.dataDescriptor {
                appendU32(0, to: &output)
                appendU32(0, to: &output)
            } else {
                appendU32(UInt32(compressed.count), to: &output)
                appendU32(UInt32(uncompressed), to: &output)
            }
            appendU16(UInt16(name.count), to: &output)
            appendU16(UInt16(localExtra.count), to: &output)
            output.append(name)
            output.append(localExtra)
            output.append(compressed)
            if entry.dataDescriptor {
                appendU32(0x0807_4b50, to: &output)
                appendU32(crc, to: &output)
                appendU32(UInt32(compressed.count), to: &output)
                appendU32(UInt32(uncompressed), to: &output)
            }

            // ---- Central directory extra: ZIP64, extended timestamp, Unicode Path ----
            var cdExtra = Data()
            if zip64 {
                appendU16(0x0001, to: &cdExtra)
                appendU16(24, to: &cdExtra)
                appendU64(UInt64(uncompressed), to: &cdExtra)
                appendU64(UInt64(compressed.count), to: &cdExtra)
                appendU64(UInt64(localOffset), to: &cdExtra)
            }
            if let timestamp = entry.extendedTimestamp {
                appendU16(0x5455, to: &cdExtra)
                appendU16(5, to: &cdExtra)
                cdExtra.append(0x01)
                appendU32(UInt32(bitPattern: Int32(timestamp)), to: &cdExtra)
            }
            if let unicodeName = entry.unicodePathExtra {
                let unicodeBytes = Data(unicodeName.utf8)
                appendU16(0x7075, to: &cdExtra)
                appendU16(UInt16(5 + unicodeBytes.count), to: &cdExtra)
                cdExtra.append(0x01)
                appendU32(entry.unicodePathCRCOverride ?? zipCRC32(name), to: &cdExtra)
                cdExtra.append(unicodeBytes)
            }
            cdExtra.append(entry.extra)

            let externalAttributes: UInt32 = (UInt32(entry.unixMode ?? 0) << 16) | UInt32(entry.dosAttributes)
            let versionMadeBy: UInt16 = (UInt16(entry.hostOS) << 8) | 0x1E

            // ---- Central directory header ----
            appendU32(0x0201_4b50, to: &central)
            appendU16(versionMadeBy, to: &central)
            appendU16(zip64 ? 45 : 20, to: &central)
            appendU16(flags, to: &central)
            appendU16(entry.method, to: &central)
            appendU16(dosValue.time, to: &central)
            appendU16(dosValue.date, to: &central)
            appendU32(crc, to: &central)
            appendU32(zip64 ? 0xFFFF_FFFF : UInt32(compressed.count), to: &central)
            appendU32(zip64 ? 0xFFFF_FFFF : UInt32(uncompressed), to: &central)
            appendU16(UInt16(name.count), to: &central)
            appendU16(UInt16(cdExtra.count), to: &central)
            appendU16(0, to: &central) // comment length
            appendU16(0, to: &central) // disk number start
            appendU16(0, to: &central) // internal attributes
            appendU32(externalAttributes, to: &central)
            appendU32(zip64 ? 0xFFFF_FFFF : UInt32(localOffset), to: &central)
            central.append(name)
            central.append(cdExtra)
        }

        let cdOffset = output.count
        output.append(central)
        let count = UInt16(entries.count)

        if zip64 {
            let zip64EOCDOffset = output.count
            // ZIP64 end of central directory record (56 bytes).
            appendU32(0x0606_4b50, to: &output)
            appendU64(44, to: &output)
            appendU16(45, to: &output)
            appendU16(45, to: &output)
            appendU32(0, to: &output)
            appendU32(0, to: &output)
            appendU64(UInt64(entries.count), to: &output)
            appendU64(UInt64(entries.count), to: &output)
            appendU64(UInt64(central.count), to: &output)
            appendU64(UInt64(cdOffset), to: &output)
            // ZIP64 end of central directory locator (20 bytes).
            appendU32(0x0706_4b50, to: &output)
            appendU32(0, to: &output)
            appendU64(UInt64(zip64EOCDOffset), to: &output)
            appendU32(1, to: &output)
            // Legacy EOCD with sentinels.
            appendU32(0x0605_4b50, to: &output)
            appendU16(0, to: &output)
            appendU16(0, to: &output)
            appendU16(0xFFFF, to: &output)
            appendU16(0xFFFF, to: &output)
            appendU32(0xFFFF_FFFF, to: &output)
            appendU32(0xFFFF_FFFF, to: &output)
            appendU16(UInt16(comment.count), to: &output)
            output.append(comment)
        } else {
            appendU32(0x0605_4b50, to: &output)
            appendU16(0, to: &output)
            appendU16(0, to: &output)
            appendU16(count, to: &output)
            appendU16(count, to: &output)
            appendU32(UInt32(central.count), to: &output)
            appendU32(UInt32(cdOffset), to: &output)
            appendU16(UInt16(comment.count), to: &output)
            output.append(comment)
        }
        return BuiltZIP(data: output, localOffsets: localOffsets)
    }

    // MARK: - Filesystem Helpers

    @discardableResult
    private func writeZIP(_ built: BuiltZIP, name: String = "fixture.zip", in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try built.data.write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func text(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? "<unreadable>"
    }

    private func permissions(of url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.posixPermissions] as? NSNumber else { return nil }
        return number.intValue
    }

    private func modificationDate(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func isSymlink(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    private func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
    }

    private func symlinkTarget(of url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// Every path (files, directories, symlinks) below `root`, without following symlinks.
    private func allPaths(under root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var paths: [String] = []
        for case let url as URL in enumerator {
            paths.append(url.path)
        }
        return paths
    }

    private func leftoverTempFiles(under root: URL) -> [String] {
        allPaths(under: root).filter { $0.contains(".folio-zip-") }
    }

    /// Hidden sibling staging directories created by `extractAll` (`.UUID.folio-extract`).
    private func stagingDirectories(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".folio-extract") }
            .sorted()
    }

    private func localGregorianComponents(_ date: Date) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    // MARK: - Decoder: GBK / GB18030

    @Test("Decoder: GBK archive names via archive consensus (including 目录 and 路 which are valid UTF-8)")
    func decoderGBKArchiveNames() {
        let names = [
            "目录/",
            "目录/子目录/报告2024.docx",
            "目录/说明.txt",
            "中文 文件.txt",
            "测试[1]*?数据.txt",
            "目录.txt",
            "路.txt",
            "鑫.txt",
            "最终版.txt",
            "混合/",
            "混合/GBK 中文.txt",
        ]
        let candidates = names.map { ZIPNameCandidate(rawName: gbk($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)

        // Invalid-UTF-8 GBK names decode correctly even without archive evidence.
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("中文 文件.txt"), utf8Flag: false) == "中文 文件.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("测试[1]*?数据.txt"), utf8Flag: false) == "测试[1]*?数据.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("最终版.txt"), utf8Flag: false) == "最终版.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("目录/子目录/报告2024.docx"), utf8Flag: false) == "目录/子目录/报告2024.docx")

        // Without archive evidence valid UTF-8 bytes stay UTF-8: GBK 路 (C2 B7) == "·", 目录 == "Ŀ¼".
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("路.txt"), utf8Flag: false) == "·.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("目录.txt"), utf8Flag: false) == "Ŀ¼.txt")

        // With archive evidence (other entries cannot be UTF-8) the GBK reading wins for both.
        let ambiguousWithEvidence = ["中文.txt", "路.txt", "目录.txt", "目录/"]
            .map { ZIPNameCandidate(rawName: gbk($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(ambiguousWithEvidence) == ["中文.txt", "路.txt", "目录.txt", "目录/"])

        // A UTF-8-only archive (macOS zip/ditto style, no bit 11) keeps "·.txt" — there is no legacy evidence.
        let utf8Only = ["·.txt", "中文.txt", "文件.txt"]
            .map { ZIPNameCandidate(rawName: Data($0.utf8), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(utf8Only) == ["·.txt", "中文.txt", "文件.txt"])

        // A lone GBK name whose bytes are valid UTF-8 cannot be disambiguated without evidence.
        #expect(ArchiveFilenameDecoder.decodeZIPNames([ZIPNameCandidate(rawName: gbk("路.txt"), utf8Flag: false)]) == ["·.txt"])
    }

    @Test("Decoder: GB18030 four-byte sequences, euro sign and GBK rare characters")
    func decoderGB18030() {
        let names = ["中文.txt", "𠀀.txt", "镕.txt", "€.txt", "目录/子目录/报告2024.docx"]
        let candidates = names.map { ZIPNameCandidate(rawName: gbk($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)

        // Single-entry detection also works for the 4-byte GB18030 form and the euro sign.
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("𠀀.txt"), utf8Flag: false) == "𠀀.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("€.txt"), utf8Flag: false) == "€.txt")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("镕.txt"), utf8Flag: false) == "镕.txt")
    }

    // MARK: - Decoder: Big5 / Shift-JIS / EUC-KR / CP437

    @Test("Decoder: Big5 archive names (traditional Chinese) and 路 ambiguity")
    func decoderBig5ArchiveNames() {
        let names = [
            "繁體中文.txt", "檔案", "資料夾", "報告", "測試", "路.txt", "照片 2024.jpg",
            "會議", "總結", "計畫", "預算", "財務", "報銷", "憑證", "客戶", "產品",
            "需求", "原始碼", "截圖", "安裝", "設定",
        ]
        let candidates = names.map { ZIPNameCandidate(rawName: big5($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)
        for name in ["繁體中文.txt", "測試", "路.txt", "檔案", "資料夾"] {
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: big5(name), utf8Flag: false) == name)
        }
    }

    @Test("Decoder: Shift-JIS / CP932 archive names (kanji + kana + halfwidth-free fullwidth katakana)")
    func decoderShiftJISArchiveNames() {
        let names = [
            "日本語.txt", "テスト.txt", "ファイル.txt", "写真", "画像", "動画", "音楽", "書類",
            "新規", "フォルダ", "圧縮", "解凍", "ダウンロード", "デスクトップ", "レポート", "データ",
            "バックアップ", "サンプル", "設定", "資料", "議事録", "請求書", "見積書", "履歴書",
            "日報", "週報", "月報", "企画書", "提案書", "説明書", "取扱説明書", "マニュアル",
            "あいうえお", "カタカナ",
        ]
        let candidates = names.map { ZIPNameCandidate(rawName: cp932($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)
        for name in ["日本語.txt", "テスト.txt", "ファイル.txt", "ダウンロード", "あいうえお", "カタカナ"] {
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: cp932(name), utf8Flag: false) == name)
        }
    }

    @Test("Decoder: EUC-KR / CP949 archive names (Hangul)")
    func decoderEUCKRArchiveNames() {
        let names = [
            "한글.txt", "파일", "사진", "문서", "폴더", "음악", "영상", "다운로드", "바탕화면",
            "보고서", "테스트", "데이터", "백업", "압축", "새폴더", "대한민국", "서울", "부산",
            "회의", "계획", "예산", "고객", "제품", "디자인", "소스", "설치", "업데이트",
            "안녕하세요", "사랑",
        ]
        let candidates = names.map { ZIPNameCandidate(rawName: cp949($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)
        for name in ["한글.txt", "부산", "회의", "안녕하세요", "사랑"] {
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: cp949(name), utf8Flag: false) == name)
        }
    }

    @Test("Decoder: CP437 (ZIP spec default) is the last resort for Western names")
    func decoderCP437Names() {
        let names = [
            "café.txt", "résumé.docx", "naïve.txt", "über.txt", "Straße.txt", "ÄÖ.txt",
            "façade.txt", "½ cup.txt", "Æther.txt", "niño.txt", "señor.txt", "piñata.txt",
            "crème brûlée.txt",
        ]
        let candidates = names.map { ZIPNameCandidate(rawName: cp437($0), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == names)
        for name in names {
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: cp437(name), utf8Flag: false) == name)
        }
    }

    // MARK: - Decoder: UTF-8, bit 11, mixed archives, Unicode Path extras

    @Test("Decoder: UTF-8 names with and without bit 11, emoji, NFD, wildcards, leading dash, arrows and 'link to'")
    func decoderUTF8Names() {
        let names = [
            "中文 文件.txt",
            "目录/子目录/报告2024.docx",
            "😀 emoji 🎉.txt",
            "e\u{0301}.txt",
            "a[1]*?b.txt",
            "-leading.txt",
            "name -> target.txt",
            "link to file.txt",
            "·.txt",
            "café.txt",
        ]
        // macOS zip/ditto: UTF-8 bytes with bit 11 clear.
        let noFlag = names.map { ZIPNameCandidate(rawName: Data($0.utf8), utf8Flag: false) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(noFlag) == names)
        // Spec-compliant UTF-8 archives: bit 11 set.
        let flagged = names.map { ZIPNameCandidate(rawName: Data($0.utf8), utf8Flag: true) }
        #expect(ArchiveFilenameDecoder.decodeZIPNames(flagged) == names)

        for name in names {
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: Data(name.utf8), utf8Flag: false) == name)
            #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: Data(name.utf8), utf8Flag: true) == name)
        }

        // NFD is preserved exactly (no Unicode normalization during decoding).
        let nfd = ArchiveFilenameDecoder.decodeZIPName(rawName: Data("e\u{0301}.txt".utf8), utf8Flag: false)
        #expect(nfd == "e\u{0301}.txt")
        #expect(nfd.unicodeScalars.contains { $0.value == 0x0301 })
        #expect(!nfd.unicodeScalars.contains { $0.value == 0x00E9 })
    }

    @Test("Decoder: mixed archive — bit 11 UTF-8 and legacy GBK entries decode per entry; parents agree")
    func decoderMixedArchive() {
        // Order: GBK dir, bit11 UTF-8 child, GBK child, plain UTF-8 non-bit11, GBK text, GBK 路, bit11 路.
        let candidates: [ZIPNameCandidate] = [
            ZIPNameCandidate(rawName: gbk("混合/"), utf8Flag: false),
            ZIPNameCandidate(rawName: Data("混合/UTF8 中文.txt".utf8), utf8Flag: true),
            ZIPNameCandidate(rawName: gbk("混合/GBK 中文.txt"), utf8Flag: false),
            ZIPNameCandidate(rawName: Data("mix/plain.txt".utf8), utf8Flag: false),
            ZIPNameCandidate(rawName: gbk("中文.txt"), utf8Flag: false),
            ZIPNameCandidate(rawName: gbk("路.txt"), utf8Flag: false),
            ZIPNameCandidate(rawName: Data("UTF8 路.txt".utf8), utf8Flag: true),
            ZIPNameCandidate(rawName: Data("UTF8 café.txt".utf8), utf8Flag: false),
        ]
        let expected = [
            "混合/",
            "混合/UTF8 中文.txt",
            "混合/GBK 中文.txt",
            "mix/plain.txt",
            "中文.txt",
            "路.txt",
            "UTF8 路.txt",
            "UTF8 café.txt",
        ]
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == expected)

        // Broken bit 11 (GBK bytes flagged as UTF-8) falls back to legacy decoding per entry.
        let brokenFlag = [
            ZIPNameCandidate(rawName: gbk("中文.txt"), utf8Flag: true),
            ZIPNameCandidate(rawName: gbk("文件.txt"), utf8Flag: true),
        ]
        #expect(ArchiveFilenameDecoder.decodeZIPNames(brokenFlag) == ["中文.txt", "文件.txt"])
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("中文.txt"), utf8Flag: true) == "中文.txt")
    }

    @Test("Decoder: validated Unicode Path extra wins; empty/NUL/broken extras are ignored")
    func decoderUnicodePathExtra() {
        let candidates: [ZIPNameCandidate] = [
            ZIPNameCandidate(rawName: gbk("中文.txt"), utf8Flag: false, unicodePathExtra: "覆盖名称.txt"),
            ZIPNameCandidate(rawName: Data("UTF8 中文.txt".utf8), utf8Flag: true, unicodePathExtra: "覆盖 UTF8.txt"),
            ZIPNameCandidate(rawName: cp437("café.txt"), utf8Flag: false, unicodePathExtra: "咖啡.txt"),
            ZIPNameCandidate(rawName: Data("plain.txt".utf8), utf8Flag: false, unicodePathExtra: ""),
            ZIPNameCandidate(rawName: Data("nul.txt".utf8), utf8Flag: false, unicodePathExtra: "bad\u{0}name.txt"),
        ]
        #expect(ArchiveFilenameDecoder.decodeZIPNames(candidates) == [
            "覆盖名称.txt", "覆盖 UTF8.txt", "咖啡.txt", "plain.txt", "nul.txt",
        ])
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: gbk("中文.txt"), utf8Flag: false, unicodePathExtra: "覆盖名称.txt") == "覆盖名称.txt")
    }

    @Test("Decoder: decodeLegacyName (bsdtar output) and edge inputs")
    func decoderLegacyNameAndEdges() {
        #expect(ArchiveFilenameDecoder.decodeLegacyName(Data("中文 文件.txt".utf8)) == "中文 文件.txt")
        #expect(ArchiveFilenameDecoder.decodeLegacyName(gbk("中文 文件.txt")) == "中文 文件.txt")
        #expect(ArchiveFilenameDecoder.decodeLegacyName(cp437("café.txt")) == "café.txt")
        #expect(ArchiveFilenameDecoder.decodeLegacyName(cp437("naïve.txt")) == "naïve.txt")
        #expect(ArchiveFilenameDecoder.decodeLegacyName(cp437("Straße.txt")) == "Straße.txt")
        // Ambiguous valid-UTF-8 GBK bytes stay UTF-8 without archive evidence.
        #expect(ArchiveFilenameDecoder.decodeLegacyName(gbk("路.txt")) == "·.txt")
        // Octal-escape-looking ASCII is literal text, not an escape sequence to interpret.
        #expect(ArchiveFilenameDecoder.decodeLegacyName(Data("\\344\\270\\255.txt".utf8)) == "\\344\\270\\255.txt")
        // NFD preserved.
        #expect(ArchiveFilenameDecoder.decodeLegacyName(Data("e\u{0301}.txt".utf8)) == "e\u{0301}.txt")

        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: Data(), utf8Flag: false) == "")
        #expect(ArchiveFilenameDecoder.decodeZIPName(rawName: Data(), utf8Flag: true) == "")
        #expect(ArchiveFilenameDecoder.decodeZIPNames([]) == [])
    }

    // MARK: - Reader: detection, central directory, metadata

    @Test("Reader: isZIPArchive detection and non-ZIP / truncated / corrupt-local-header rejection")
    func readerDetectionAndTruncation() throws {
        try withTempDirectory { temp in
            // Plain text is not a ZIP.
            let notZIP = temp.appendingPathComponent("notzip.bin")
            try Data("hello, this is not a zip archive at all".utf8).write(to: notZIP)
            #expect(!ZIPArchiveReader.isZIPArchive(atPath: notZIP.path))
            #expect(!ZIPArchiveReader.isZIPArchive(at: notZIP))
            expectZIPError({ _ = try ZIPArchiveReader(url: notZIP) }, matches: isNotZIP)

            // Missing file is not a ZIP.
            let missing = temp.appendingPathComponent("missing.zip")
            #expect(!ZIPArchiveReader.isZIPArchive(atPath: missing.path))
            expectZIPError({ _ = try ZIPArchiveReader(url: missing) }, matches: isMalformed)

            // Too short to carry any signature.
            let tiny = temp.appendingPathComponent("tiny.bin")
            try Data([0x50, 0x4B]).write(to: tiny)
            #expect(!ZIPArchiveReader.isZIPArchive(atPath: tiny.path))
            expectZIPError({ _ = try ZIPArchiveReader(url: tiny) }, matches: isNotZIP)

            let empty = temp.appendingPathComponent("empty.bin")
            try Data().write(to: empty)
            #expect(!ZIPArchiveReader.isZIPArchive(atPath: empty.path))
            expectZIPError({ _ = try ZIPArchiveReader(url: empty) }, matches: isNotZIP)

            // A valid ZIP truncated by 10 bytes: magic is still present (cheap detection true),
            // but the EOCD is gone, so init must fail as malformed rather than notZIPArchive.
            let built = buildZIP([
                RawEntry(name: Data("a.txt".utf8), data: Data("a".utf8), unixMode: 0o100644),
                RawEntry(name: Data("b.txt".utf8), data: Data("b".utf8), method: 8, unixMode: 0o100644),
            ], comment: Data("trailing comment".utf8))
            let fullURL = try writeZIP(built, name: "full.zip", in: temp)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: fullURL.path))
            let truncatedURL = temp.appendingPathComponent("truncated.zip")
            try Data(built.data.dropLast(10)).write(to: truncatedURL)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: truncatedURL.path))
            expectZIPError({ _ = try ZIPArchiveReader(url: truncatedURL) }, matches: isMalformed)

            // A local header signature followed by junk (no EOCD, > 22 bytes) is malformed.
            let headerOnly = temp.appendingPathComponent("headeronly.zip")
            try Data([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 40)).write(to: headerOnly)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: headerOnly.path))
            expectZIPError({ _ = try ZIPArchiveReader(url: headerOnly) }, matches: isMalformed)

            // Corrupted local header signature of the second entry: the archive magic and the
            // central directory are still intact, so init succeeds but reading that entry fails.
            let headerZIP = buildZIP([
                RawEntry(name: Data("first.txt".utf8), data: Data("first".utf8), unixMode: 0o100644),
                RawEntry(name: Data("hdr.txt".utf8), data: Data("hdr".utf8), unixMode: 0o100644),
            ])
            var corrupt = [UInt8](headerZIP.data)
            corrupt[headerZIP.localOffsets[1]] = 0x00
            let corruptURL = temp.appendingPathComponent("corrupt-local-header.zip")
            try Data(corrupt).write(to: corruptURL)
            let reader = try ZIPArchiveReader(url: corruptURL)
            #expect(reader.entries.map(\.name) == ["first.txt", "hdr.txt"])
            #expect(try reader.readEntry(reader.entries[0]) == Data("first".utf8))
            expectZIPError({ _ = try reader.readEntry(reader.entries[1]) }, matches: isMalformed)
        }
    }

    @Test("Reader: central directory normalization and metadata (Unix modes, symlinks, DOS attrs, timestamps, AppleDouble)")
    func readerEntryMetadata() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("dir/".utf8), unixMode: 0o040750, extendedTimestamp: 1_700_000_000),
                RawEntry(name: Data("dir/script.sh".utf8), data: Data("#!/bin/sh\n".utf8), unixMode: 0o100755, modifiedDos: dos(2024, 3, 15, 10, 30, 0)),
                RawEntry(name: Data("dir/link".utf8), data: Data("script.sh".utf8), unixMode: 0o120777),
                RawEntry(name: Data("win.txt".utf8), data: Data("win".utf8), hostOS: 0, dosAttributes: 0x20, modifiedDos: dos(2023, 12, 31, 23, 59, 58)),
                RawEntry(name: Data("win-dir/".utf8), hostOS: 0, dosAttributes: 0x10),
                RawEntry(name: Data("__MACOSX/._x".utf8), data: Data("apple".utf8), unixMode: 0o100644),
                RawEntry(name: Data("__MACOSX/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("__MACOSX-notes.txt".utf8), data: Data("notes".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            #expect(reader.entries.count == 8)
            let byPath = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.normalizedPath, $0) })

            // Unix directory: trailing slash trimmed in normalizedPath, name preserved, mode 0o750.
            let dir = byPath["dir"]!
            #expect(dir.name == "dir/")
            #expect(dir.normalizedPath == "dir")
            #expect(dir.isDirectory)
            #expect(!dir.isSymlink)
            #expect(dir.posixPermissions == 0o750)
            #expect(dir.modifiedAt == Date(timeIntervalSince1970: 1_700_000_000))
            #expect(dir.compressedSize == 0 && dir.uncompressedSize == 0)
            #expect(dir.compressionMethod == 0)
            #expect(!dir.isEncrypted)
            #expect(!dir.isAppleDouble)

            // Unix regular file: mode 0o755, local header offset matches builder, DOS fallback date.
            let script = byPath["dir/script.sh"]!
            #expect(script.name == "dir/script.sh")
            #expect(!script.isDirectory && !script.isSymlink)
            #expect(script.posixPermissions == 0o755)
            #expect(script.localHeaderOffset == Int64(built.localOffsets[1]))
            #expect(script.uncompressedSize == Int64(Data("#!/bin/sh\n".utf8).count))
            #expect(script.crc32 == zipCRC32(Data("#!/bin/sh\n".utf8)))
            let scriptDate = localGregorianComponents(script.modifiedAt!)
            #expect(scriptDate.year == 2024 && scriptDate.month == 3 && scriptDate.day == 15)
            #expect(scriptDate.hour == 10 && scriptDate.minute == 30 && scriptDate.second == 0)

            // Unix symlink: file type 0o120000, target stored as entry content.
            let link = byPath["dir/link"]!
            #expect(link.isSymlink)
            #expect(!link.isDirectory)
            #expect(link.posixPermissions == 0o777)
            #expect(link.uncompressedSize == Int64(Data("script.sh".utf8).count))

            // DOS-hosted entries: no Unix mode, DOS directory attribute honored, no permissions.
            let win = byPath["win.txt"]!
            #expect(!win.isDirectory && !win.isSymlink)
            #expect(win.posixPermissions == nil)
            let winDate = localGregorianComponents(win.modifiedAt!)
            #expect(winDate.year == 2023 && winDate.month == 12 && winDate.day == 31)
            #expect(winDate.hour == 23 && winDate.minute == 59 && winDate.second == 58)
            let winDir = byPath["win-dir"]!
            #expect(winDir.isDirectory)
            #expect(winDir.posixPermissions == nil)

            // AppleDouble flag: only __MACOSX and its children.
            #expect(byPath["__MACOSX"]!.isAppleDouble)
            #expect(byPath["__MACOSX/._x"]!.isAppleDouble)
            #expect(byPath["__MACOSX-notes.txt"]!.isAppleDouble == false)

            // Extraction applies metadata, skips __MACOSX, creates symlinks and directories.
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(text(out.appendingPathComponent("dir/script.sh")) == "#!/bin/sh\n")
            #expect(permissions(of: out.appendingPathComponent("dir/script.sh")) == 0o755)
            #expect(permissions(of: out.appendingPathComponent("dir")) == 0o750)
            #expect(isDirectory(out.appendingPathComponent("dir")))
            let extractedDirDate = modificationDate(of: out.appendingPathComponent("dir"))!
            #expect(abs(extractedDirDate.timeIntervalSince1970 - 1_700_000_000) < 1.0)
            #expect(isSymlink(out.appendingPathComponent("dir/link")))
            #expect(symlinkTarget(of: out.appendingPathComponent("dir/link")) == "script.sh")
            #expect(isDirectory(out.appendingPathComponent("win-dir")))
            #expect(text(out.appendingPathComponent("win.txt")) == "win")
            #expect(text(out.appendingPathComponent("__MACOSX-notes.txt")) == "notes")
            #expect(!exists(out.appendingPathComponent("__MACOSX")))
            #expect(leftoverTempFiles(under: out).isEmpty)
        }
    }

    @Test("Reader: normalizedPath strips leading './' and '/', trims trailing '/', skips root entries")
    func readerPathNormalization() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("./a.txt".utf8), data: Data("a".utf8), unixMode: 0o100644),
                RawEntry(name: Data("/b.txt".utf8), data: Data("b".utf8), unixMode: 0o100644),
                RawEntry(name: Data("c/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("d//".utf8), unixMode: 0o040755),
                RawEntry(name: Data("./e/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("g/./h.txt".utf8), data: Data("h".utf8), unixMode: 0o100644),
                RawEntry(name: Data("/./f.txt".utf8), data: Data("f".utf8), unixMode: 0o100644),
                // Root entries carry no navigable member and are skipped.
                RawEntry(name: Data("./".utf8), unixMode: 0o040755),
                RawEntry(name: Data("/".utf8), unixMode: 0o040755),
                RawEntry(name: Data(".".utf8), unixMode: 0o040755),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            #expect(reader.entries.map(\.name) == ["./a.txt", "/b.txt", "c/", "d//", "./e/", "g/./h.txt", "/./f.txt"])
            #expect(reader.entries.map(\.normalizedPath) == ["a.txt", "b.txt", "c", "d", "e", "g/./h.txt", "f.txt"])
            #expect(reader.entries.map(\.isDirectory) == [false, false, true, true, true, false, false])
            let byPath = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.normalizedPath, $0) })
            #expect(try reader.readEntry(byPath["a.txt"]!) == Data("a".utf8))
            #expect(try reader.readEntry(byPath["f.txt"]!) == Data("f".utf8))
            #expect(try reader.readEntry(byPath["c"]!) == Data())
        }
    }

    // MARK: - Reader: stored + deflated data

    @Test("Reader: readEntry for stored, deflated, empty, binary and directory entries")
    func readerReadStoreAndDeflate() throws {
        try withTempDirectory { temp in
            let stored = Data("stored text 中文".utf8)
            let deflated = Data((0..<256).map { UInt8($0) }) + Data("deflate 中文 payload ".utf8) + Data(repeating: 0x5A, count: 5_000)
            let binary = Data((0..<256).map { UInt8($0) }) + Data((0..<256).map { UInt8($0) })
            let built = buildZIP([
                RawEntry(name: Data("store.txt".utf8), data: stored, unixMode: 0o100644),
                RawEntry(name: Data("deflate.txt".utf8), data: deflated, method: 8, unixMode: 0o100644),
                RawEntry(name: Data("empty.txt".utf8), data: Data(), unixMode: 0o100644),
                RawEntry(name: Data("empty-deflate.txt".utf8), data: Data(), method: 8, unixMode: 0o100644),
                RawEntry(name: Data("binary.bin".utf8), data: binary, method: 8, unixMode: 0o100644),
                RawEntry(name: Data("dir/".utf8), unixMode: 0o040755),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            let byPath = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.normalizedPath, $0) })

            #expect(byPath["store.txt"]!.compressionMethod == 0)
            #expect(byPath["deflate.txt"]!.compressionMethod == 8)
            #expect(byPath["deflate.txt"]!.compressedSize < byPath["deflate.txt"]!.uncompressedSize)
            #expect(byPath["deflate.txt"]!.uncompressedSize == Int64(deflated.count))
            #expect(byPath["deflate.txt"]!.crc32 == zipCRC32(deflated))

            #expect(try reader.readEntry(byPath["store.txt"]!) == stored)
            #expect(try reader.readEntry(byPath["deflate.txt"]!) == deflated)
            #expect(try reader.readEntry(byPath["empty.txt"]!) == Data())
            #expect(try reader.readEntry(byPath["empty-deflate.txt"]!) == Data())
            #expect(try reader.readEntry(byPath["binary.bin"]!) == binary)
            #expect(try reader.readEntry(byPath["dir"]!) == Data())

            // extractAll produces byte-identical files.
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(try Data(contentsOf: out.appendingPathComponent("deflate.txt")) == deflated)
            #expect(try Data(contentsOf: out.appendingPathComponent("binary.bin")) == binary)
            #expect(try Data(contentsOf: out.appendingPathComponent("store.txt")) == stored)
            #expect(try Data(contentsOf: out.appendingPathComponent("empty-deflate.txt")) == Data())
            #expect(isDirectory(out.appendingPathComponent("dir")))
            #expect(leftoverTempFiles(under: out).isEmpty)
        }
    }

    @Test("Reader: data-descriptor entries (bit 3, zeroed local sizes) use authoritative central-directory sizes")
    func readerDataDescriptorEntries() throws {
        try withTempDirectory { temp in
            let report = Data("报告正文 report body 2024\n".utf8) + Data(repeating: 0x41, count: 2_000)
            let built = buildZIP([
                RawEntry(name: gbk("目录/"), unixMode: 0o040755, dataDescriptor: true),
                RawEntry(name: gbk("目录/报告2024.docx"), data: report, method: 8, unixMode: 0o100644, dataDescriptor: true),
                RawEntry(name: gbk("中文 文件.txt"), data: Data("中文内容".utf8), unixMode: 0o100644, dataDescriptor: true),
                RawEntry(name: gbk("路.txt"), data: Data("road".utf8), method: 0, unixMode: 0o100644, dataDescriptor: true),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            #expect(reader.entries.map(\.name) == ["目录/", "目录/报告2024.docx", "中文 文件.txt", "路.txt"])
            // Sanity: the builder really wrote zeroed local sizes + a trailing data descriptor.
            let firstLocalOffset = built.localOffsets[1]
            let localHeader = [UInt8](built.data[firstLocalOffset..<(firstLocalOffset + 30)])
            #expect(localHeader[6] & 0x08 == 0x08) // bit 3 set
            // Local file header offsets: 14...17 CRC-32, 18...21 compressed size, 22...25 uncompressed size.
            // With general-purpose bit 3 (data descriptor) set, all three fields are zero in the
            // local header and only the central directory (plus the trailing descriptor) is authoritative.
            #expect(localHeader[14] == 0 && localHeader[15] == 0 && localHeader[16] == 0 && localHeader[17] == 0) // local CRC-32 zeroed (14...17)
            #expect(localHeader[18] == 0 && localHeader[19] == 0 && localHeader[20] == 0 && localHeader[21] == 0) // local compressed size zeroed (18...21)
            #expect(localHeader[22] == 0 && localHeader[23] == 0 && localHeader[24] == 0 && localHeader[25] == 0) // local uncompressed size zeroed (22...25)

            let byPath = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.normalizedPath, $0) })
            #expect(try reader.readEntry(byPath["目录/报告2024.docx"]!) == report)
            #expect(try reader.readEntry(byPath["中文 文件.txt"]!) == Data("中文内容".utf8))
            #expect(try reader.readEntry(byPath["路.txt"]!) == Data("road".utf8))

            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(try Data(contentsOf: out.appendingPathComponent("目录/报告2024.docx")) == report)
            #expect(text(out.appendingPathComponent("中文 文件.txt")) == "中文内容")
            #expect(text(out.appendingPathComponent("路.txt")) == "road")
        }
    }

    @Test("Reader: ZIP64 EOCD/locator + 0x0001 extras, with archive comment")
    func readerZIP64() throws {
        try withTempDirectory { temp in
            let big = Data(repeating: 0x41, count: 50_000) + Data((0..<256).map { UInt8($0) })
            let stored = Data((0..<256).map { UInt8($0) }) + Data((0..<256).map { UInt8($0) })
            let built = buildZIP([
                RawEntry(name: Data("中文.txt".utf8), data: Data("zip64 中文内容".utf8), method: 8, unixMode: 0o100644),
                RawEntry(name: Data("big.bin".utf8), data: big, method: 8, unixMode: 0o100644),
                RawEntry(name: Data("stored.bin".utf8), data: stored, unixMode: 0o100644),
            ], comment: Data("zip64 注释 comment".utf8), zip64: true)
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "zip64.zip", in: temp))
            #expect(reader.entries.map(\.name) == ["中文.txt", "big.bin", "stored.bin"])
            #expect(reader.entries.map(\.localHeaderOffset) == built.localOffsets.map { Int64($0) })
            #expect(reader.entries[1].uncompressedSize == Int64(big.count))
            #expect(reader.entries[1].crc32 == zipCRC32(big))
            for (index, expected) in [Data("zip64 中文内容".utf8), big, stored].enumerated() {
                #expect(try reader.readEntry(reader.entries[index]) == expected)
            }
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(try Data(contentsOf: out.appendingPathComponent("big.bin")) == big)
            #expect(try Data(contentsOf: out.appendingPathComponent("stored.bin")) == stored)
            #expect(try Data(contentsOf: out.appendingPathComponent("中文.txt")) == Data("zip64 中文内容".utf8))
        }
    }

    @Test("Reader: archive comment containing a fake EOCD signature does not confuse EOCD scanning")
    func readerCommentWithFakeEOCDSignature() throws {
        try withTempDirectory { temp in
            // "PK\u{05}\u{06}" is the EOCD signature; embed it inside the comment.
            let comment = Data("note: PK\u{05}\u{06} is not the real EOCD, PK\u{05}\u{06} PK\u{05}\u{06}".utf8)
            let built = buildZIP([
                RawEntry(name: Data("a.txt".utf8), data: Data("alpha".utf8), unixMode: 0o100644),
                RawEntry(name: Data("b.txt".utf8), data: Data("bravo bravo bravo".utf8), method: 8, unixMode: 0o100644),
            ], comment: comment)
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            #expect(reader.entries.map(\.name) == ["a.txt", "b.txt"])
            #expect(try reader.readEntry(reader.entries[0]) == Data("alpha".utf8))
            #expect(try reader.readEntry(reader.entries[1]) == Data("bravo bravo bravo".utf8))
        }
    }

    @Test("Reader: empty archives (plain, commented and ZIP64) list no entries and extract cleanly")
    func readerEmptyArchives() throws {
        try withTempDirectory { temp in
            let plain = buildZIP([])
            #expect(plain.data.count == 22)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: try writeZIP(plain, name: "empty.zip", in: temp).path))
            let plainReader = try ZIPArchiveReader(url: temp.appendingPathComponent("empty.zip"))
            #expect(plainReader.entries.isEmpty)
            let out = temp.appendingPathComponent("out")
            try plainReader.extractAll(to: out)
            #expect(isDirectory(out))
            #expect((try FileManager.default.contentsOfDirectory(atPath: out.path)).isEmpty)

            let commented = buildZIP([], comment: Data("empty archive comment".utf8))
            let commentedReader = try ZIPArchiveReader(url: try writeZIP(commented, name: "empty-comment.zip", in: temp))
            #expect(commentedReader.entries.isEmpty)

            let zip64 = buildZIP([], comment: Data("zip64 empty".utf8), zip64: true)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: try writeZIP(zip64, name: "empty-zip64.zip", in: temp).path))
            let zip64Reader = try ZIPArchiveReader(url: temp.appendingPathComponent("empty-zip64.zip"))
            #expect(zip64Reader.entries.isEmpty)
        }
    }

    @Test("Reader: nested paths without explicit directory entries are listed and extracted with intermediate dirs")
    func readerNestedPathsWithoutExplicitDirs() throws {
        try withTempDirectory { temp in
            let deep = Data("deep content".utf8)
            let built = buildZIP([
                RawEntry(name: Data("a/b/c/deep.txt".utf8), data: deep, method: 8, unixMode: 0o100644),
                RawEntry(name: Data("a/b/other.txt".utf8), data: Data("other".utf8), unixMode: 0o100644),
                RawEntry(name: Data("top.txt".utf8), data: Data("top".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, in: temp))
            #expect(reader.entries.map(\.normalizedPath) == ["a/b/c/deep.txt", "a/b/other.txt", "top.txt"])
            #expect(reader.entries.allSatisfy { !$0.isDirectory })
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(isDirectory(out.appendingPathComponent("a/b/c")))
            #expect(try Data(contentsOf: out.appendingPathComponent("a/b/c/deep.txt")) == deep)
            #expect(text(out.appendingPathComponent("a/b/other.txt")) == "other")
            #expect(text(out.appendingPathComponent("top.txt")) == "top")
        }
    }

    // MARK: - Reader: filename decoding end-to-end

    @Test("Reader: GBK archive (store + deflate, no bit 11) lists, reads and extracts Chinese names")
    func readerGBKArchive() throws {
        try withTempDirectory { temp in
            let names = [
                "目录/",
                "目录/子目录/报告2024.docx",
                "目录/说明.txt",
                "中文 文件.txt",
                "测试[1]*?数据.txt",
                "目录.txt",
                "路.txt",
            ]
            let payloads: [String: Data] = [
                "目录/子目录/报告2024.docx": Data("报告正文 2024".utf8),
                "目录/说明.txt": Data("这是说明文件".utf8),
                "中文 文件.txt": Data("中文内容".utf8),
                "测试[1]*?数据.txt": Data("wildcard store bytes".utf8),
                "目录.txt": Data("dir text".utf8),
                "路.txt": Data("road".utf8),
            ]
            var rawEntries: [RawEntry] = []
            for (index, name) in names.enumerated() {
                let isDirectory = name.hasSuffix("/")
                rawEntries.append(RawEntry(
                    name: gbk(name),
                    data: isDirectory ? Data() : (payloads[name] ?? Data()),
                    method: isDirectory ? 0 : (index % 2 == 0 ? 0 : 8),
                    unixMode: isDirectory ? 0o040755 : 0o100644
                ))
            }
            let reader = try ZIPArchiveReader(url: try writeZIP(buildZIP(rawEntries), name: "gbk.zip", in: temp))
            #expect(reader.entries.map(\.name) == names)
            #expect(reader.entries.map(\.normalizedPath) == ["目录", "目录/子目录/报告2024.docx", "目录/说明.txt", "中文 文件.txt", "测试[1]*?数据.txt", "目录.txt", "路.txt"])
            #expect(reader.entries[0].isDirectory)
            for (index, name) in names.enumerated() where !name.hasSuffix("/") {
                #expect(try reader.readEntry(reader.entries[index]) == payloads[name]!)
            }
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            for (name, payload) in payloads {
                #expect(try Data(contentsOf: out.appendingPathComponent(name)) == payload, "content mismatch for \(name)")
            }
            #expect(isDirectory(out.appendingPathComponent("目录/子目录")))
            #expect(leftoverTempFiles(under: out).isEmpty)
        }
    }

    @Test("Reader: mixed archive — GBK dir + bit 11 UTF-8 child + GBK child + non-bit11 UTF-8 agree on parent path")
    func readerMixedArchive() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: gbk("混合/"), unixMode: 0o040755),
                RawEntry(name: Data("混合/UTF8 中文.txt".utf8), data: Data("utf8 内容".utf8), flags: 0x0800, unixMode: 0o100644),
                RawEntry(name: gbk("混合/GBK 中文.txt"), data: Data("gbk 内容".utf8), method: 8, unixMode: 0o100644),
                RawEntry(name: Data("mix/plain.txt".utf8), data: Data("plain".utf8), unixMode: 0o100644),
                RawEntry(name: gbk("中文.txt"), data: Data("gbk".utf8), unixMode: 0o100644),
                RawEntry(name: gbk("路.txt"), data: Data("road".utf8), unixMode: 0o100644),
                RawEntry(name: Data("UTF8 路.txt".utf8), data: Data("utf8 road".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "mixed.zip", in: temp))
            #expect(reader.entries.map(\.name) == [
                "混合/", "混合/UTF8 中文.txt", "混合/GBK 中文.txt", "mix/plain.txt",
                "中文.txt", "路.txt", "UTF8 路.txt",
            ])
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(text(out.appendingPathComponent("混合/UTF8 中文.txt")) == "utf8 内容")
            #expect(text(out.appendingPathComponent("混合/GBK 中文.txt")) == "gbk 内容")
            #expect(text(out.appendingPathComponent("mix/plain.txt")) == "plain")
            #expect(text(out.appendingPathComponent("中文.txt")) == "gbk")
            #expect(text(out.appendingPathComponent("路.txt")) == "road")
            #expect(text(out.appendingPathComponent("UTF8 路.txt")) == "utf8 road")
        }
    }

    @Test("Reader: Info-ZIP Unicode Path (0x7075) with valid CRC overrides raw name; bad CRC is ignored")
    func readerUnicodePathExtra() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                // Raw CP437 "café.txt" overridden by "咖啡.txt".
                RawEntry(name: cp437("café.txt"), data: Data("coffee".utf8), unixMode: 0o100644, unicodePathExtra: "咖啡.txt"),
                RawEntry(name: gbk("中文.txt"), data: Data("gbk".utf8), method: 8, unixMode: 0o100644, unicodePathExtra: "中文.txt"),
                // CRC of raw name does not match the field -> extra must be ignored.
                RawEntry(name: Data("badcrc.txt".utf8), data: Data("bad".utf8), unixMode: 0o100644, unicodePathExtra: "不生效.txt", unicodePathCRCOverride: 0xDEAD_BEEF),
                RawEntry(name: Data("文件.txt".utf8), data: Data("utf8".utf8), unixMode: 0o100644, unicodePathExtra: "新名称.txt"),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "extras.zip", in: temp))
            #expect(reader.entries.map(\.name) == ["咖啡.txt", "中文.txt", "badcrc.txt", "新名称.txt"])
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(text(out.appendingPathComponent("咖啡.txt")) == "coffee")
            #expect(text(out.appendingPathComponent("中文.txt")) == "gbk")
            #expect(text(out.appendingPathComponent("badcrc.txt")) == "bad")
            #expect(text(out.appendingPathComponent("新名称.txt")) == "utf8")
            #expect(!exists(out.appendingPathComponent("café.txt")))
            #expect(!exists(out.appendingPathComponent("不生效.txt")))
        }
    }

    @Test("Reader: Big5, Shift-JIS and EUC-KR archives decode names and extract through the reader")
    func readerLegacyCJKArchives() throws {
        try withTempDirectory { temp in
            // Big5
            let big5Names = ["繁體中文.txt", "資料夾/報告.docx", "測試", "路.txt", "照片 2024.jpg"]
            let big5Payloads: [String: Data] = [
                "繁體中文.txt": Data("繁體內容".utf8),
                "資料夾/報告.docx": Data("報告內容".utf8),
                "測試": Data("test".utf8),
                "路.txt": Data("road".utf8),
                "照片 2024.jpg": Data([0xFF, 0xD8, 0xFF, 0xE0]),
            ]
            let big5Reader = try ZIPArchiveReader(url: try writeZIP(buildZIP(big5Names.map { name in
                let isDir = name.hasSuffix("/")
                return RawEntry(name: big5(name), data: big5Payloads[name] ?? Data(), method: isDir ? 8 : (name == "繁體中文.txt" ? 8 : 0), unixMode: name.hasSuffix(".docx") || name.hasSuffix(".txt") || name.hasSuffix(".jpg") || name == "測試" ? 0o100644 : 0o040755)
            }), name: "big5.zip", in: temp))
            let big5All = ["繁體中文.txt", "資料夾/報告.docx", "測試", "路.txt", "照片 2024.jpg"]
            #expect(big5Reader.entries.map(\.name) == big5All)
            let big5Out = temp.appendingPathComponent("big5-out")
            try big5Reader.extractAll(to: big5Out)
            for (name, payload) in big5Payloads {
                #expect(try Data(contentsOf: big5Out.appendingPathComponent(name)) == payload)
            }

            // Shift-JIS
            let sjisNames = ["日本語.txt", "テスト.txt", "ファイル.txt", "フォルダ/写真.jpg", "ダウンロード"]
            let sjisPayloads: [String: Data] = [
                "日本語.txt": Data("日本語の内容".utf8),
                "テスト.txt": Data("test".utf8),
                "ファイル.txt": Data("file".utf8),
                "フォルダ/写真.jpg": Data([0xFF, 0xD8, 0xFF, 0xE1]),
                "ダウンロード": Data("dl".utf8),
            ]
            let sjisReader = try ZIPArchiveReader(url: try writeZIP(buildZIP(sjisNames.map { name in
                let isDir = name.hasSuffix("/")
                return RawEntry(name: cp932(name), data: sjisPayloads[name] ?? Data(), method: isDir ? 8 : (name == "テスト.txt" ? 8 : 0), unixMode: isDir ? 0o040755 : 0o100644)
            }), name: "sjis.zip", in: temp))
            #expect(sjisReader.entries.map(\.name) == sjisNames)
            let sjisOut = temp.appendingPathComponent("sjis-out")
            try sjisReader.extractAll(to: sjisOut)
            for (name, payload) in sjisPayloads {
                #expect(try Data(contentsOf: sjisOut.appendingPathComponent(name)) == payload)
            }

            // EUC-KR / CP949
            let krNames = ["한글.txt", "사진/문서.docx", "회의", "부산", "안녕하세요"]
            let krPayloads: [String: Data] = [
                "한글.txt": Data("한글 내용".utf8),
                "사진/문서.docx": Data("문서 내용".utf8),
                "회의": Data("meeting".utf8),
                "부산": Data("busan".utf8),
                "안녕하세요": Data("hello".utf8),
            ]
            let krReader = try ZIPArchiveReader(url: try writeZIP(buildZIP(krNames.map { name in
                let isDir = name.hasSuffix("/")
                return RawEntry(name: cp949(name), data: krPayloads[name] ?? Data(), method: isDir ? 8 : (name == "한글.txt" ? 8 : 0), unixMode: isDir ? 0o040755 : 0o100644)
            }), name: "euckr.zip", in: temp))
            #expect(krReader.entries.map(\.name) == krNames)
            let krOut = temp.appendingPathComponent("euckr-out")
            try krReader.extractAll(to: krOut)
            for (name, payload) in krPayloads {
                #expect(try Data(contentsOf: krOut.appendingPathComponent(name)) == payload)
            }
        }
    }

    @Test("Reader: precomputed Python/zlib DEFLATE archive blob (independent raw-DEFLATE compatibility)")
    func readerPrecomputedDeflatedBlob() throws {
        // Built with Python zlib.compressobj(9, DEFLATED, -15) (raw DEFLATE, no zlib header),
        // GBK names without bit 11, store + deflate, and a UTF-8 archive comment.
        let base64 = """
            UEsDBBQAAAAAAAQ5plgAAAAAAAAAAAAAAAAFAAAAxL/CvC9QSwMEFAAAAAgABDmmWD0s198zAAAAgQAAABkAAADEv8K8L9fT
            xL/CvC+xqLjmMjAyNC5kb2N4e9a19OnErmdrFz+b1v5+z6wozwCFp33zny7vVnBxdfNxDHFVeLa1+8X6qY8bmp7RRCkAUEsD
            BBQAAAAIAAQ5pliR3XmvHgAAABsAAAANAAAA1tDOxCDOxLz+LnR4dHuyY+2zae1P21qfrtupkJKalpNYkqrwtK/7+Z6VAFBL
            AwQUAAAAAAAEOaZY1QAhBRQAAAAUAAAAEQAAALLiytRbMV0qP8r9vt0udHh0d2lsZGNhcmQgc3RvcmUgYnl0ZXNQSwMEFAAA
            AAgABDmmWAuDSbIKAAAACAAAAAgAAADEv8K8LnR4dEvJLFIoSa0oAQBQSwECHgMUAAAAAAAEOaZYAAAAAAAAAAAAAAAABQAA
            AAAAAAAAAAAA7UEAAAAAxL/CvC9QSwECHgMUAAAACAAEOaZYPSzX3zMAAACBAAAAGQAAAAAAAAAAAAAApIEjAAAAxL/CvC/X
            08S/wrwvsai45jIwMjQuZG9jeFBLAQIeAxQAAAAIAAQ5pliR3XmvHgAAABsAAAANAAAAAAAAAAAAAACkgY0AAADW0M7EIM7E
            vP4udHh0UEsBAh4DFAAAAAAABDmmWNUAIQUUAAAAFAAAABEAAAAAAAAAAAAAAKSB1gAAALLiytRbMV0qP8r9vt0udHh0UEsB
            Ah4DFAAAAAgABDmmWAuDSbIKAAAACAAAAAgAAAAAAAAAAAAAAKSBGQEAAMS/wrwudHh0UEsFBgAAAAAFAAUAKgEAAEkBAAAZ
            AEdCSyDpooTnlJ/miJDmtYvor5XlvZLmoaM=
            """
        let archiveData = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let reportText = "报告正文：ZIP 原始 DEFLATE 测试。"
        let reportPayload = Data(reportText.utf8) + Data(reportText.utf8) + Data(reportText.utf8)
        let chinesePayload = Data("中文内容 deflate 压缩".utf8)

        try withTempDirectory { temp in
            let url = temp.appendingPathComponent("precomputed-gbk.zip")
            try archiveData.write(to: url)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: url.path))
            let reader = try ZIPArchiveReader(url: url)
            #expect(reader.entries.map(\.name) == ["目录/", "目录/子目录/报告2024.docx", "中文 文件.txt", "测试[1]*?数据.txt", "目录.txt"])
            #expect(reader.entries.map(\.normalizedPath) == ["目录", "目录/子目录/报告2024.docx", "中文 文件.txt", "测试[1]*?数据.txt", "目录.txt"])
            // The report entry is DEFLATE-compressed by Python zlib; it must decode via raw DEFLATE.
            let reportEntry = reader.entries[1]
            #expect(reportEntry.compressionMethod == 8)
            #expect(reportEntry.compressedSize < reportEntry.uncompressedSize)
            #expect(try reader.readEntry(reportEntry) == reportPayload)
            #expect(try reader.readEntry(reader.entries[2]) == chinesePayload)
            #expect(try reader.readEntry(reader.entries[3]) == Data("wildcard store bytes".utf8))
            #expect(try reader.readEntry(reader.entries[4]) == Data("dir text".utf8))

            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(try Data(contentsOf: out.appendingPathComponent("目录/子目录/报告2024.docx")) == reportPayload)
            #expect(try Data(contentsOf: out.appendingPathComponent("中文 文件.txt")) == chinesePayload)
            #expect(text(out.appendingPathComponent("目录.txt")) == "dir text")
        }
    }

    // MARK: - Reader: extraction behavior

    @Test("Reader: extractAll writes special-character names literally, preserves mtime/permissions, symlinks, duplicates; skips AppleDouble")
    func readerExtractAllFidelity() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("目录/".utf8), unixMode: 0o040750, extendedTimestamp: 1_700_000_000),
                RawEntry(name: Data("目录/子目录/报告2024.docx".utf8), data: Data("报告正文".utf8), method: 8, unixMode: 0o100644, extendedTimestamp: 1_700_000_100),
                RawEntry(name: Data("中文 文件.txt".utf8), data: Data("中文内容".utf8), unixMode: 0o100600),
                RawEntry(name: Data("a[1]*?b.txt".utf8), data: Data("wildcard".utf8), unixMode: 0o100644),
                RawEntry(name: Data("-leading.txt".utf8), data: Data("dash".utf8), unixMode: 0o100644),
                RawEntry(name: Data("name -> target.txt".utf8), data: Data("arrow".utf8), unixMode: 0o100644),
                RawEntry(name: Data("link to file.txt".utf8), data: Data("link text".utf8), unixMode: 0o100644),
                RawEntry(name: Data("e\u{0301}.txt".utf8), data: Data("nfd".utf8), unixMode: 0o100644),
                RawEntry(name: Data("😀 emoji 🎉.txt".utf8), data: Data("emoji".utf8), unixMode: 0o100644),
                RawEntry(name: Data("script.sh".utf8), data: Data("#!/bin/sh\n".utf8), unixMode: 0o100755),
                RawEntry(name: Data("symlink-中文".utf8), data: Data("中文 文件.txt".utf8), unixMode: 0o120777),
                RawEntry(name: Data("dup.txt".utf8), data: Data("first".utf8), unixMode: 0o100644),
                RawEntry(name: Data("dup.txt".utf8), data: Data("second".utf8), method: 8, unixMode: 0o100600),
                RawEntry(name: Data("__MACOSX/._x".utf8), data: Data("apple".utf8), unixMode: 0o100644),
                RawEntry(name: Data("__MACOSX/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("./dot/./x.txt".utf8), data: Data("dot".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "fidelity.zip", in: temp))
            #expect(reader.entries.count == 16)
            #expect(reader.entries.map(\.entryIndex) == Array(0..<16))
            #expect(reader.entries.filter { $0.normalizedPath == "dup.txt" }.count == 2)
            #expect(reader.entries.filter { $0.normalizedPath == "dup.txt" }.map(\.entryIndex) == [11, 12])
            #expect(reader.entries.filter(\.isAppleDouble).count == 2)

            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)

            // Literal special-character names (no glob expansion, no option interpretation, no normalization).
            #expect(text(out.appendingPathComponent("a[1]*?b.txt")) == "wildcard")
            #expect(text(out.appendingPathComponent("-leading.txt")) == "dash")
            #expect(text(out.appendingPathComponent("name -> target.txt")) == "arrow")
            #expect(text(out.appendingPathComponent("link to file.txt")) == "link text")
            #expect(text(out.appendingPathComponent("e\u{0301}.txt")) == "nfd")
            #expect(text(out.appendingPathComponent("😀 emoji 🎉.txt")) == "emoji")
            #expect(text(out.appendingPathComponent("中文 文件.txt")) == "中文内容")
            #expect(text(out.appendingPathComponent("目录/子目录/报告2024.docx")) == "报告正文")
            #expect(text(out.appendingPathComponent("dot/x.txt")) == "dot")
            #expect(text(out.appendingPathComponent("symlink-中文")) == "中文内容")

            // Symlink created as symlink with the stored target (relative, inside destination).
            #expect(isSymlink(out.appendingPathComponent("symlink-中文")))
            #expect(symlinkTarget(of: out.appendingPathComponent("symlink-中文")) == "中文 文件.txt")

            // Duplicate names are BOTH preserved: the first keeps `dup.txt`, the later collision
            // gets a ` (2)` suffix and keeps its own contents and mode.
            #expect(text(out.appendingPathComponent("dup.txt")) == "first")
            #expect(permissions(of: out.appendingPathComponent("dup.txt")) == 0o644)
            #expect(text(out.appendingPathComponent("dup (2).txt")) == "second")
            #expect(permissions(of: out.appendingPathComponent("dup (2).txt")) == 0o600)

            // Permissions and mtime.
            #expect(permissions(of: out.appendingPathComponent("script.sh")) == 0o755)
            #expect(permissions(of: out.appendingPathComponent("中文 文件.txt")) == 0o600)
            #expect(permissions(of: out.appendingPathComponent("目录")) == 0o750)
            #expect(abs(modificationDate(of: out.appendingPathComponent("目录"))!.timeIntervalSince1970 - 1_700_000_000) < 1.0)
            #expect(abs(modificationDate(of: out.appendingPathComponent("目录/子目录/报告2024.docx"))!.timeIntervalSince1970 - 1_700_000_100) < 1.0)

            // AppleDouble entries are not extracted.
            #expect(!exists(out.appendingPathComponent("__MACOSX")))
            #expect(leftoverTempFiles(under: out).isEmpty)
        }
    }

    @Test("Reader: extractEntry is atomic, replaces existing files, handles symlinks/dirs and reports missing entries")
    func readerExtractEntry() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("file.txt".utf8), data: Data("hello".utf8), unixMode: 0o100640, extendedTimestamp: 1_700_000_000),
                RawEntry(name: Data("link".utf8), data: Data("file.txt".utf8), unixMode: 0o120777),
                RawEntry(name: Data("dir/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("other.txt".utf8), data: Data("other".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "one.zip", in: temp))
            let out = temp.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            // Existing destination is replaced atomically; no temp files survive.
            let dest = out.appendingPathComponent("file.txt")
            try Data("OLD CONTENT".utf8).write(to: dest)
            try reader.extractEntry(reader.entries[0], to: dest)
            #expect(text(dest) == "hello")
            #expect(permissions(of: dest) == 0o640)
            #expect(abs(modificationDate(of: dest)!.timeIntervalSince1970 - 1_700_000_000) < 1.0)
            #expect(leftoverTempFiles(under: out).isEmpty)

            // Symlink entry -> symlink at destination.
            let linkDest = out.appendingPathComponent("link")
            try reader.extractEntry(reader.entries[1], to: linkDest)
            #expect(isSymlink(linkDest))
            #expect(symlinkTarget(of: linkDest) == "file.txt")

            // Directory entry -> directory at destination.
            let dirDest = out.appendingPathComponent("created-dir")
            try reader.extractEntry(reader.entries[2], to: dirDest)
            #expect(isDirectory(dirDest))

            // Missing parent directory is an extraction failure.
            let missingParent = out.appendingPathComponent("missing").appendingPathComponent("x.txt")
            expectZIPError({ try reader.extractEntry(reader.entries[0], to: missingParent) }, matches: isExtractionFailed)

            // Entries from another archive are rejected with entryNotFound.
            let foreignReader = try ZIPArchiveReader(url: try writeZIP(buildZIP([RawEntry(name: Data("foreign.txt".utf8), data: Data("f".utf8), unixMode: 0o100644)]), name: "foreign.zip", in: temp))
            let foreignEntry = foreignReader.entries[0]
            expectZIPError({ _ = try reader.readEntry(foreignEntry) }, matches: isNotFound)
            expectZIPError({ try reader.extractEntry(foreignEntry, to: out.appendingPathComponent("foreign.txt")) }, matches: isNotFound)
            #expect(!exists(out.appendingPathComponent("foreign.txt")))
        }
    }

    @Test("Reader: encrypted / strong-encrypted / unsupported-method entries are rejected in preflight before anything is written")
    func readerPreflightBeforeWriting() throws {
        try withTempDirectory { temp in
            // ---- Encrypted (bit 0) alongside a valid entry ----
            let encrypted = buildZIP([
                RawEntry(name: Data("plain.txt".utf8), data: Data("plain".utf8), unixMode: 0o100644),
                RawEntry(name: Data("secret.txt".utf8), data: Data("secret".utf8), flags: 0x0001, unixMode: 0o100644),
            ])
            let encryptedReader = try ZIPArchiveReader(url: try writeZIP(encrypted, name: "encrypted.zip", in: temp))
            #expect(encryptedReader.entries[0].isEncrypted == false)
            #expect(encryptedReader.entries[1].isEncrypted == true)
            #expect(try encryptedReader.readEntry(encryptedReader.entries[0]) == Data("plain".utf8))

            let dest = temp.appendingPathComponent("encrypted-out")
            expectZIPError({ try encryptedReader.extractAll(to: dest) }, matches: isUnsupported)
            #expect(!exists(dest), "extractAll must not create the destination before preflight succeeds")

            let existing = temp.appendingPathComponent("encrypted-existing")
            try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: existing.appendingPathComponent("keep.txt"))
            expectZIPError({ try encryptedReader.extractAll(to: existing) }, matches: isUnsupported)
            #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path) == ["keep.txt"])

            expectZIPError({ _ = try encryptedReader.readEntry(encryptedReader.entries[1]) }, matches: isUnsupported)
            let one = temp.appendingPathComponent("secret-extracted.txt")
            expectZIPError({ try encryptedReader.extractEntry(encryptedReader.entries[1], to: one) }, matches: isUnsupported)
            #expect(!exists(one))

            // ---- Strong encryption flag (bit 6) ----
            let strong = buildZIP([
                RawEntry(name: Data("strong.txt".utf8), data: Data("x".utf8), flags: 0x0040, unixMode: 0o100644),
            ])
            let strongReader = try ZIPArchiveReader(url: try writeZIP(strong, name: "strong.zip", in: temp))
            #expect(strongReader.entries[0].isEncrypted == true)
            let strongDest = temp.appendingPathComponent("strong-out")
            expectZIPError({ try strongReader.extractAll(to: strongDest) }, matches: isUnsupported)
            #expect(!exists(strongDest))
            expectZIPError({ _ = try strongReader.readEntry(strongReader.entries[0]) }, matches: isUnsupported)

            // ---- Unsupported compression method (12 = bzip2) ----
            let method = buildZIP([
                RawEntry(name: Data("ok.txt".utf8), data: Data("ok".utf8), unixMode: 0o100644),
                RawEntry(name: Data("bzip.bin".utf8), data: Data("whatever".utf8), method: 12, unixMode: 0o100644),
            ])
            let methodReader = try ZIPArchiveReader(url: try writeZIP(method, name: "method.zip", in: temp))
            #expect(methodReader.entries[1].compressionMethod == 12)
            #expect(methodReader.entries[1].isEncrypted == false)
            let methodDest = temp.appendingPathComponent("method-out")
            expectZIPError({ try methodReader.extractAll(to: methodDest) }, matches: isUnsupported)
            #expect(!exists(methodDest), "unsupported methods must be rejected before writing any entry")
            expectZIPError({ _ = try methodReader.readEntry(methodReader.entries[1]) }, matches: isUnsupported)

            // ---- WinZip AES marker (method 99): treated as encrypted/unsupported ----
            let aes = buildZIP([
                RawEntry(name: Data("aes.bin".utf8), data: Data("x".utf8), method: 99, unixMode: 0o100644),
            ])
            let aesReader = try ZIPArchiveReader(url: try writeZIP(aes, name: "aes.zip", in: temp))
            #expect(aesReader.entries[0].isEncrypted == true)
            expectZIPError({ _ = try aesReader.readEntry(aesReader.entries[0]) }, matches: isUnsupported)
        }
    }

    @Test("Reader: CRC mismatch, declared-size mismatch and corrupted DEFLATE are extraction failures with cleanup")
    func readerValidatesCRCAndData() throws {
        try withTempDirectory { temp in
            // ---- CRC mismatch (stored) ----
            let badCRC = buildZIP([
                RawEntry(name: Data("bad.txt".utf8), data: Data("hello".utf8), unixMode: 0o100644, crcOverride: 0x1234_5678),
            ])
            let badCRCReader = try ZIPArchiveReader(url: try writeZIP(badCRC, name: "badcrc.zip", in: temp))
            #expect(badCRCReader.entries[0].crc32 == 0x1234_5678)
            expectZIPError({ _ = try badCRCReader.readEntry(badCRCReader.entries[0]) }, matches: isExtractionFailed)
            let badCRCOut = temp.appendingPathComponent("badcrc-out")
            expectZIPError({ try badCRCReader.extractAll(to: badCRCOut) }, matches: isExtractionFailed)
            #expect(!exists(badCRCOut.appendingPathComponent("bad.txt")))
            #expect(leftoverTempFiles(under: badCRCOut).isEmpty)
            let badCRCOne = temp.appendingPathComponent("bad-one.txt")
            expectZIPError({ try badCRCReader.extractEntry(badCRCReader.entries[0], to: badCRCOne) }, matches: isExtractionFailed)
            #expect(!exists(badCRCOne))

            // ---- Stored entry whose declared size disagrees with its data ----
            let sizeMismatch = buildZIP([
                RawEntry(name: Data("short.txt".utf8), data: Data("hello".utf8), unixMode: 0o100644, uncompressedSizeOverride: 3),
            ])
            let sizeMismatchReader = try ZIPArchiveReader(url: try writeZIP(sizeMismatch, name: "sizemismatch.zip", in: temp))
            expectZIPError({ _ = try sizeMismatchReader.readEntry(sizeMismatchReader.entries[0]) }, matches: isExtractionFailed)

            // ---- Deflate entry whose declared uncompressed size is larger than the stream output ----
            let shortDeflate = buildZIP([
                RawEntry(name: Data("bigger.txt".utf8), data: Data(repeating: 0x41, count: 4_096), method: 8, unixMode: 0o100644, uncompressedSizeOverride: 5_000),
            ])
            let shortDeflateReader = try ZIPArchiveReader(url: try writeZIP(shortDeflate, name: "shortdeflate.zip", in: temp))
            expectZIPError({ _ = try shortDeflateReader.readEntry(shortDeflateReader.entries[0]) }, matches: isExtractionFailed)

            // ---- Corrupted DEFLATE bytes ----
            let goodDeflate = buildZIP([
                RawEntry(name: Data("bad.bin".utf8), data: Data(repeating: 0x41, count: 4_096), method: 8, unixMode: 0o100644),
            ])
            var corruptBytes = [UInt8](goodDeflate.data)
            let dataStart = 30 + Data("bad.bin".utf8).count
            corruptBytes[dataStart + 2] ^= 0xFF
            corruptBytes[dataStart + 3] ^= 0xFF
            let corruptURL = temp.appendingPathComponent("bad-deflate.zip")
            try Data(corruptBytes).write(to: corruptURL)
            let corruptReader = try ZIPArchiveReader(url: corruptURL)
            expectZIPError({ _ = try corruptReader.readEntry(corruptReader.entries[0]) }, matches: isExtractionFailed)
            let corruptOut = temp.appendingPathComponent("bad-deflate-out")
            expectZIPError({ try corruptReader.extractAll(to: corruptOut) }, matches: isExtractionFailed)
            #expect(!exists(corruptOut.appendingPathComponent("bad.bin")))
            #expect(leftoverTempFiles(under: corruptOut).isEmpty)
        }
    }

    @Test("Reader: zip-slip names, absolute/drive paths and escaping symlinks are skipped; safe entries still extract")
    func readerZipSlipSafety() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("../evil.txt".utf8), data: Data("evil1".utf8), unixMode: 0o100644),
                RawEntry(name: Data("/abs.txt".utf8), data: Data("evil2".utf8), unixMode: 0o100644),
                RawEntry(name: Data("..\\win.txt".utf8), data: Data("evil3".utf8), unixMode: 0o100644),
                RawEntry(name: Data("C:/drive.txt".utf8), data: Data("evil4".utf8), unixMode: 0o100644),
                RawEntry(name: Data("sub/../../up.txt".utf8), data: Data("evil5".utf8), unixMode: 0o100644),
                RawEntry(name: Data("safe.txt".utf8), data: Data("safe".utf8), unixMode: 0o100644),
                RawEntry(name: Data("sub/inner.txt".utf8), data: Data("inner".utf8), method: 8, unixMode: 0o100644),
                RawEntry(name: Data("..hidden.txt".utf8), data: Data("dotdot-name".utf8), unixMode: 0o100644),
                RawEntry(name: Data("link_out".utf8), data: Data("../outside".utf8), unixMode: 0o120777),
                RawEntry(name: Data("link_in".utf8), data: Data("sub/inner.txt".utf8), unixMode: 0o120777),
                RawEntry(name: Data("link_dir".utf8), data: Data("sub".utf8), unixMode: 0o120777),
                RawEntry(name: Data("link_dir/through.txt".utf8), data: Data("through".utf8), unixMode: 0o100644),
                RawEntry(name: Data("dir/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("dir/escape".utf8), data: Data("../..".utf8), unixMode: 0o120777),
                RawEntry(name: Data("dir/escape/pwned.txt".utf8), data: Data("pwned".utf8), unixMode: 0o100644),
                RawEntry(name: Data("safe_dir/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("safe_dir/file.txt".utf8), data: Data("in dir".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "slip.zip", in: temp))
            // Unsafe entries remain visible in the listing (the provider's path index filters them).
            #expect(reader.entries.map(\.name).contains("../evil.txt"))
            #expect(reader.entries.map(\.name).contains("/abs.txt"))

            let out = temp.appendingPathComponent("dest")
            try reader.extractAll(to: out)

            // Safe entries extracted.
            #expect(text(out.appendingPathComponent("safe.txt")) == "safe")
            #expect(text(out.appendingPathComponent("sub/inner.txt")) == "inner")
            #expect(text(out.appendingPathComponent("safe_dir/file.txt")) == "in dir")
            #expect(text(out.appendingPathComponent("..hidden.txt")) == "dotdot-name") // ".." only as a full component is unsafe
            #expect(symlinkTarget(of: out.appendingPathComponent("link_in")) == "sub/inner.txt")
            #expect(isSymlink(out.appendingPathComponent("link_dir")))

            // Traversal entries were not written anywhere.
            #expect(!exists(out.appendingPathComponent("evil.txt")))
            #expect(!exists(out.appendingPathComponent("abs.txt")))
            #expect(!exists(out.appendingPathComponent("win.txt")))
            #expect(!exists(out.appendingPathComponent("drive.txt")))
            #expect(!exists(out.appendingPathComponent("up.txt")))
            #expect(!exists(temp.appendingPathComponent("evil.txt")))
            #expect(!exists(temp.appendingPathComponent("abs.txt")))
            #expect(!exists(temp.appendingPathComponent("win.txt")))
            #expect(!exists(temp.appendingPathComponent("drive.txt")))
            #expect(!exists(temp.appendingPathComponent("up.txt")))
            #expect(!exists(temp.deletingLastPathComponent().appendingPathComponent("evil.txt")))

            // Escaping symlink was skipped, and nothing was written through the safe symlink.
            #expect(!exists(out.appendingPathComponent("link_out")))
            #expect(!exists(out.appendingPathComponent("outside")))
            #expect(!exists(out.appendingPathComponent("sub/through.txt")))
            #expect(!exists(out.appendingPathComponent("link_dir/through.txt")))

            // The escaping link inside "dir/" was skipped; the following entry created a real
            // directory inside the destination instead of traversing the symlink.
            #expect(!exists(temp.appendingPathComponent("pwned.txt")))
            #expect(!exists(out.appendingPathComponent("pwned.txt")))
            #expect(isDirectory(out.appendingPathComponent("dir/escape")))
            #expect(text(out.appendingPathComponent("dir/escape/pwned.txt")) == "pwned")
            #expect(leftoverTempFiles(under: out).isEmpty)
        }
    }

    // MARK: - Reader: round-2 safety, duplicate, progress and cancellation behavior

    @Test("Reader: encodingOverride forces raw central-directory names through the selected codec")
    func readerEncodingOverride() throws {
        try withTempDirectory { temp in
            // GBK bytes for 路.txt (C2 B7 ...) and 目录/ (C4 BF C2 BC ...) are also valid UTF-8,
            // and with no non-UTF-8 evidence the automatic decoder keeps the UTF-8 reading.
            let built = buildZIP([
                RawEntry(name: gbk("路.txt"), data: Data("road".utf8), unixMode: 0o100644),
                RawEntry(name: gbk("目录/"), unixMode: 0o040755),
                RawEntry(name: gbk("目录/note.txt"), data: Data("note".utf8), unixMode: 0o100644),
            ])
            let url = try writeZIP(built, name: "override.zip", in: temp)

            let autoReader = try ZIPArchiveReader(url: url)
            #expect(autoReader.entries.map(\.name) == ["·.txt", "Ŀ¼/", "Ŀ¼/note.txt"])

            let gbkReader = try ZIPArchiveReader(url: url, encodingOverride: .gb18030)
            #expect(gbkReader.entries.map(\.name) == ["路.txt", "目录/", "目录/note.txt"])
            #expect(gbkReader.entries.map(\.entryIndex) == [0, 1, 2])
            #expect(try gbkReader.readEntry(gbkReader.entries[0]) == Data("road".utf8))

            let out = temp.appendingPathComponent("out")
            try gbkReader.extractAll(to: out)
            #expect(text(out.appendingPathComponent("路.txt")) == "road")
            #expect(text(out.appendingPathComponent("目录/note.txt")) == "note")
        }
    }

    @Test("Reader: entryIndex is the central-directory position; skipped root entries do not renumber; duplicates stay distinct")
    func readerEntryIndexIdentity() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("./".utf8), unixMode: 0o040755), // root entry, skipped from `entries`
                RawEntry(name: Data("dup.txt".utf8), data: Data("same".utf8), unixMode: 0o100644),
                RawEntry(name: Data("dup.txt".utf8), data: Data("same".utf8), unixMode: 0o100644),
                RawEntry(name: Data("other.txt".utf8), data: Data("other".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "identity.zip", in: temp))
            #expect(reader.entries.map(\.name) == ["dup.txt", "dup.txt", "other.txt"])
            // Entry identity is the raw central-directory index: 0 was the skipped root entry.
            #expect(reader.entries.map(\.entryIndex) == [1, 2, 3])

            let first = reader.entries[0]
            let second = reader.entries[1]
            #expect(first.entryIndex != second.entryIndex)
            #expect(Set(reader.entries).count == 3)
            #expect(Set(reader.entries).contains(first) && Set(reader.entries).contains(second))
            #expect(try reader.readEntry(first) == Data("same".utf8))
            #expect(try reader.readEntry(second) == Data("same".utf8))

            // Entry identity includes entryIndex: an entry from another archive (even one with the
            // same name and index) is rejected as not belonging to this reader.
            let otherReader = try ZIPArchiveReader(url: try writeZIP(buildZIP([
                RawEntry(name: Data("dup.txt".utf8), data: Data("same".utf8), unixMode: 0o100644),
            ]), name: "other-identity.zip", in: temp))
            expectZIPError({ _ = try reader.readEntry(otherReader.entries[0]) }, matches: isNotFound)
        }
    }

    @Test("Reader: colliding member names all extract with stable disambiguation without stealing reserved names")
    func readerDuplicateEntriesPreserved() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("dup.txt".utf8), data: Data("first".utf8), unixMode: 0o100644),
                RawEntry(name: Data("dup.txt".utf8), data: Data("second".utf8), method: 8, unixMode: 0o100600),
                RawEntry(name: Data("dup (2).txt".utf8), data: Data("reserved".utf8), unixMode: 0o100644),
                RawEntry(name: Data("nested/report.txt".utf8), data: Data("old".utf8), unixMode: 0o100644),
                RawEntry(name: Data("nested/report.txt".utf8), data: Data("new".utf8), method: 8, unixMode: 0o100644),
                RawEntry(name: Data("same.txt".utf8), data: Data("same".utf8), unixMode: 0o100644),
                RawEntry(name: Data("same.txt".utf8), data: Data("same".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "duplicates.zip", in: temp))
            // Raw listing keeps every member and its raw duplicate names/paths.
            #expect(reader.entries.map(\.name) == [
                "dup.txt", "dup.txt", "dup (2).txt",
                "nested/report.txt", "nested/report.txt",
                "same.txt", "same.txt",
            ])
            #expect(reader.entries.map(\.entryIndex) == Array(0..<7))
            #expect(reader.entries.filter { $0.normalizedPath == "dup.txt" }.count == 2)
            #expect(reader.entries.filter { $0.normalizedPath == "nested/report.txt" }.count == 2)
            #expect(reader.entries.filter { $0.normalizedPath == "same.txt" }.count == 2)
            #expect(Set(reader.entries).count == 7)

            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)

            // First `dup.txt` keeps the raw name; the collision skips the reserved real `dup (2).txt`.
            #expect(text(out.appendingPathComponent("dup.txt")) == "first")
            #expect(permissions(of: out.appendingPathComponent("dup.txt")) == 0o644)
            #expect(text(out.appendingPathComponent("dup (2).txt")) == "reserved")
            #expect(text(out.appendingPathComponent("dup (3).txt")) == "second")
            #expect(permissions(of: out.appendingPathComponent("dup (3).txt")) == 0o600)

            // Nested duplicates disambiguate inside their parent directory.
            #expect(text(out.appendingPathComponent("nested/report.txt")) == "old")
            #expect(text(out.appendingPathComponent("nested/report (2).txt")) == "new")

            // Byte-identical duplicates (distinct only by entryIndex/local offset) are both preserved.
            #expect(text(out.appendingPathComponent("same.txt")) == "same")
            #expect(text(out.appendingPathComponent("same (2).txt")) == "same")

            #expect(leftoverTempFiles(under: out).isEmpty)
            #expect(stagingDirectories(in: temp).isEmpty)
        }
    }

    @Test("Reader: extractAll refuses existing non-empty/file destinations and commits atomically from sibling staging")
    func readerExtractAllStagingSafety() throws {
        try withTempDirectory { temp in
            let built = buildZIP([
                RawEntry(name: Data("a.txt".utf8), data: Data("alpha".utf8), unixMode: 0o100644),
                RawEntry(name: Data("nested/b.txt".utf8), data: Data("bravo".utf8), method: 8, unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "staging.zip", in: temp))

            // 1. Existing non-empty directory: refused, left untouched, no staging created.
            let nonEmpty = temp.appendingPathComponent("non-empty")
            try FileManager.default.createDirectory(at: nonEmpty, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: nonEmpty.appendingPathComponent("keep.txt"))
            expectZIPError({ try reader.extractAll(to: nonEmpty) }, matches: isExtractionFailed)
            #expect(try FileManager.default.contentsOfDirectory(atPath: nonEmpty.path) == ["keep.txt"])
            #expect(text(nonEmpty.appendingPathComponent("keep.txt")) == "keep")
            #expect(!exists(nonEmpty.appendingPathComponent("a.txt")))
            #expect(stagingDirectories(in: temp).isEmpty)

            // 2. Existing file at the destination: refused, left untouched.
            let asFile = temp.appendingPathComponent("as-file")
            try Data("original".utf8).write(to: asFile)
            expectZIPError({ try reader.extractAll(to: asFile) }, matches: isExtractionFailed)
            #expect(text(asFile) == "original")
            #expect(stagingDirectories(in: temp).isEmpty)

            // 3. Existing empty directory: replaced only after staging succeeds.
            let empty = temp.appendingPathComponent("empty-out")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            try reader.extractAll(to: empty)
            #expect(text(empty.appendingPathComponent("a.txt")) == "alpha")
            #expect(text(empty.appendingPathComponent("nested/b.txt")) == "bravo")
            #expect(stagingDirectories(in: temp).isEmpty)

            // 4. Mid-extraction failure: destination absent, staging removed (no partial output).
            let failing = buildZIP([
                RawEntry(name: Data("good.txt".utf8), data: Data("good".utf8), unixMode: 0o100644),
                RawEntry(name: Data("bad.txt".utf8), data: Data("bad".utf8), unixMode: 0o100644, crcOverride: 0xDEAD_BEEF),
            ])
            let failingReader = try ZIPArchiveReader(url: try writeZIP(failing, name: "failing.zip", in: temp))
            let failedOut = temp.appendingPathComponent("failed-out")
            expectZIPError({ try failingReader.extractAll(to: failedOut) }, matches: isExtractionFailed)
            #expect(!exists(failedOut))
            #expect(stagingDirectories(in: temp).isEmpty)

            // 5. Failure with an existing empty destination leaves that directory untouched.
            let emptyExisting = temp.appendingPathComponent("empty-existing")
            try FileManager.default.createDirectory(at: emptyExisting, withIntermediateDirectories: true)
            expectZIPError({ try failingReader.extractAll(to: emptyExisting) }, matches: isExtractionFailed)
            #expect(isDirectory(emptyExisting))
            #expect((try FileManager.default.contentsOfDirectory(atPath: emptyExisting.path)).isEmpty)
            #expect(stagingDirectories(in: temp).isEmpty)

            // 6. Commit race: destination appears while staging is written -> exclusive commit fails,
            //    staging is removed, and the racing destination is not overwritten.
            let racedOut = temp.appendingPathComponent("raced-out")
            expectZIPError({
                try reader.extractAll(to: racedOut) { progress in
                    if progress.completedEntries == 1, !FileManager.default.fileExists(atPath: racedOut.path) {
                        try? FileManager.default.createDirectory(at: racedOut, withIntermediateDirectories: false)
                        try? Data("raced".utf8).write(to: racedOut.appendingPathComponent("raced.txt"))
                    }
                }
            }, matches: isExtractionFailed)
            #expect(text(racedOut.appendingPathComponent("raced.txt")) == "raced")
            #expect(!exists(racedOut.appendingPathComponent("a.txt")))
            #expect(stagingDirectories(in: temp).isEmpty)
        }
    }

    @Test("Reader: real directory/file creation failures throw extractionFailed naming the entry and clean up staging")
    func readerExtractionIOFailure() throws {
        try withTempDirectory { temp in
            let overlongDirectory = String(repeating: "a", count: 300)
            let badDirectoryEntry = "\(overlongDirectory)/file.txt"
            let longFileName = String(repeating: "b", count: 300) + ".txt"

            // A directory component that cannot be created (ENAMETOOLONG) must not be treated as a
            // skip: it throws extractionFailed naming the failing entry.
            let dirFailure = buildZIP([
                RawEntry(name: Data("ok.txt".utf8), data: Data("ok".utf8), unixMode: 0o100644),
                RawEntry(name: Data(badDirectoryEntry.utf8), data: Data("deep".utf8), unixMode: 0o100644),
            ])
            let dirReader = try ZIPArchiveReader(url: try writeZIP(dirFailure, name: "dir-failure.zip", in: temp))
            let dirOut = temp.appendingPathComponent("dir-failure-out")
            do {
                try dirReader.extractAll(to: dirOut)
                Issue.record("Expected extractionFailed for an overlong directory component")
            } catch let error as ZIPArchiveError {
                guard case .extractionFailed(let reason) = error else {
                    Issue.record("Expected extractionFailed, got \(error)")
                    return
                }
                #expect(reason.contains("无法创建目录"))
                #expect(reason.contains(overlongDirectory))
                #expect(reason.contains(badDirectoryEntry))
            } catch {
                Issue.record("Expected ZIPArchiveError, got \(error)")
            }
            #expect(!exists(dirOut), "a mid-extraction I/O failure must not leave a partial destination")
            #expect(stagingDirectories(in: temp).isEmpty)

            // A final file rename that fails (ENAMETOOLONG) must also name the failing entry.
            let fileFailure = buildZIP([
                RawEntry(name: Data(longFileName.utf8), data: Data("long".utf8), unixMode: 0o100644),
            ])
            let fileReader = try ZIPArchiveReader(url: try writeZIP(fileFailure, name: "file-failure.zip", in: temp))
            let fileOut = temp.appendingPathComponent("file-failure-out")
            do {
                try fileReader.extractAll(to: fileOut)
                Issue.record("Expected extractionFailed for an overlong file name")
            } catch let error as ZIPArchiveError {
                guard case .extractionFailed(let reason) = error else {
                    Issue.record("Expected extractionFailed, got \(error)")
                    return
                }
                #expect(reason.contains(longFileName))
            } catch {
                Issue.record("Expected ZIPArchiveError, got \(error)")
            }
            #expect(!exists(fileOut))
            #expect(stagingDirectories(in: temp).isEmpty)
        }
    }

    @Test("Reader: extractAll reports progress at start and after each planned entry with cumulative bytes")
    func readerExtractAllProgress() throws {
        try withTempDirectory { temp in
            let aData = Data("alpha".utf8)
            let bData = Data(repeating: 0x42, count: 1_024)
            let linkTarget = Data("a.txt".utf8)
            let built = buildZIP([
                RawEntry(name: Data("dir/".utf8), unixMode: 0o040755),
                RawEntry(name: Data("a.txt".utf8), data: aData, unixMode: 0o100644),
                RawEntry(name: Data("dir/b.txt".utf8), data: bData, method: 8, unixMode: 0o100644),
                RawEntry(name: Data("link".utf8), data: linkTarget, unixMode: 0o120777),
                RawEntry(name: Data("__MACOSX/._x".utf8), data: Data("apple".utf8), unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "progress.zip", in: temp))
            let log = ArchiveTestBox<[ArchiveOperationProgress]>([])
            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out) { progress in
                log.mutate { $0.append(progress) }
            }

            let events = log.current
            let totalBytes = Int64(aData.count + bData.count + linkTarget.count)
            // Start event + one event per planned member (AppleDouble entry is not planned).
            #expect(events.count == 5)
            #expect(events.first == ArchiveOperationProgress(
                completedEntries: 0,
                totalEntries: 4,
                completedBytes: 0,
                totalBytes: totalBytes,
                currentEntryName: nil
            ))
            #expect(events.map(\.completedEntries) == [0, 1, 2, 3, 4])
            #expect(events.map(\.currentEntryName) == [nil, "dir/", "a.txt", "dir/b.txt", "link"])
            #expect(events.map(\.completedBytes) == [0, 0, 5, 5 + Int64(bData.count), totalBytes])
            #expect(events.allSatisfy { $0.totalEntries == 4 && $0.totalBytes == totalBytes })
            #expect(events.last == ArchiveOperationProgress(
                completedEntries: 4,
                totalEntries: 4,
                completedBytes: totalBytes,
                totalBytes: totalBytes,
                currentEntryName: "link"
            ))
            #expect(isSymlink(out.appendingPathComponent("link")))
        }
    }

    @Test("Reader: large stored and DEFLATE entries spanning multiple stream chunks decode and extract intact")
    func readerLargeStreamingEntries() throws {
        try withTempDirectory { temp in
            // Both payloads exceed the 256 KiB internal read/inflate chunk size several times over.
            let storedPayload = Data(repeating: 0x33, count: 600_000)
            let deflatePayload = Data(repeating: 0x5A, count: 700_000)
                + Data((0..<1_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
            let built = buildZIP([
                RawEntry(name: Data("large-stored.bin".utf8), data: storedPayload, unixMode: 0o100644),
                RawEntry(name: Data("large-deflate.bin".utf8), data: deflatePayload, method: 8, unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "large-streaming.zip", in: temp))
            #expect(reader.entries[1].uncompressedSize == Int64(deflatePayload.count))
            #expect(try reader.readEntry(reader.entries[0]) == storedPayload)
            #expect(try reader.readEntry(reader.entries[1]) == deflatePayload)

            let out = temp.appendingPathComponent("out")
            try reader.extractAll(to: out)
            #expect(try Data(contentsOf: out.appendingPathComponent("large-stored.bin")) == storedPayload)
            #expect(try Data(contentsOf: out.appendingPathComponent("large-deflate.bin")) == deflatePayload)
            #expect(stagingDirectories(in: temp).isEmpty)
        }
    }

    @Test("Reader: pause blocks extraction in staging and resume completes; control cancel throws CancellationError with cleanup")
    func readerPauseResumeAndCancel() async throws {
        try await withTempDirectoryAsync { temp in
            let entries = (1...5).map { index in
                RawEntry(
                    name: Data("f\(index).txt".utf8),
                    data: Data("payload-\(index)".utf8),
                    unixMode: 0o100644
                )
            }
            let reader = try ZIPArchiveReader(url: try writeZIP(buildZIP(entries), name: "pause.zip", in: temp))

            // ---- Pause inside the progress callback, then resume ----
            let control = ArchiveOperationControl()
            // Non-blocking async signals: callbacks/queues raise them synchronously and the async
            // test awaits them without blocking a cooperative thread.
            let paused = AsyncTestSignal()
            let finished = AsyncTestSignal()
            let outcome = ExtractionOutcomeBox()
            let out = temp.appendingPathComponent("paused-out")
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try reader.extractAll(to: out, control: control) { progress in
                        if progress.completedEntries == 2 {
                            control.pause()
                            paused.signal()
                        }
                    }
                    outcome.record(.success)
                } catch is CancellationError {
                    outcome.record(.cancellation)
                } catch {
                    outcome.record(.failure(error.localizedDescription))
                }
                finished.signal()
            }

            #expect(await paused.waitForSignal(timeout: 10), "extraction must reach the pause point")
            // While paused after two members: extraction is blocked, the destination does not
            // exist yet, and partial output lives only inside the hidden sibling staging directory.
            #expect(await finished.waitForSignal(timeout: 0.3) == false, "paused extraction must not finish before resume")
            #expect(!exists(out))
            let staging = stagingDirectories(in: temp)
            #expect(staging.count == 1)
            let stagingPath = temp.appendingPathComponent(staging[0])
            #expect(isDirectory(stagingPath))
            #expect(exists(stagingPath.appendingPathComponent("f1.txt")))
            #expect(exists(stagingPath.appendingPathComponent("f2.txt")))
            #expect(!exists(stagingPath.appendingPathComponent("f3.txt")))

            control.resume()
            #expect(await finished.waitForSignal(timeout: 20), "resumed extraction must finish")
            #expect(outcome.current == ExtractionOutcomeBox.Outcome.success)
            #expect(stagingDirectories(in: temp).isEmpty)
            #expect(!exists(stagingPath))
            for index in 1...5 {
                #expect(text(out.appendingPathComponent("f\(index).txt")) == "payload-\(index)")
            }

            // ---- Cancel inside the progress callback ----
            let cancelControl = ArchiveOperationControl()
            let cancelFinished = AsyncTestSignal()
            let cancelOutcome = ExtractionOutcomeBox()
            let cancelOut = temp.appendingPathComponent("cancelled-out")
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try reader.extractAll(to: cancelOut, control: cancelControl) { progress in
                        if progress.completedEntries == 2 {
                            cancelControl.cancel()
                        }
                    }
                    cancelOutcome.record(.success)
                } catch is CancellationError {
                    cancelOutcome.record(.cancellation)
                } catch {
                    cancelOutcome.record(.failure(error.localizedDescription))
                }
                cancelFinished.signal()
            }
            #expect(await cancelFinished.waitForSignal(timeout: 20), "cancelled extraction must finish")
            #expect(cancelOutcome.current == ExtractionOutcomeBox.Outcome.cancellation)
            #expect(!exists(cancelOut))
            #expect(stagingDirectories(in: temp).isEmpty)
        }
    }

    @Test("Reader: readEntry/extractEntry honor control pause and cancellation at entry boundaries")
    func readerReadAndExtractEntryControl() async throws {
        try await withTempDirectoryAsync { temp in
            let payload = Data(repeating: 0x5A, count: 512 * 1024)
            let built = buildZIP([
                RawEntry(name: Data("big.bin".utf8), data: payload, method: 8, unixMode: 0o100644),
            ])
            let reader = try ZIPArchiveReader(url: try writeZIP(built, name: "entry-control.zip", in: temp))

            // Paused before the call: readEntry blocks at the entry boundary until resumed.
            let control = ArchiveOperationControl()
            control.pause()
            let finished = AsyncTestSignal()
            let outcome = ExtractionOutcomeBox()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try reader.readEntry(reader.entries[0], control: control)
                    outcome.record(data == payload ? .success : .failure("payload mismatch"))
                } catch is CancellationError {
                    outcome.record(.cancellation)
                } catch {
                    outcome.record(.failure(error.localizedDescription))
                }
                finished.signal()
            }
            #expect(await finished.waitForSignal(timeout: 0.3) == false, "paused readEntry must not finish before resume")
            control.resume()
            #expect(await finished.waitForSignal(timeout: 20), "resumed readEntry must finish")
            #expect(outcome.current == ExtractionOutcomeBox.Outcome.success)

            // Cancelled before the call: extractEntry propagates CancellationError and writes nothing.
            let cancelled = ArchiveOperationControl()
            cancelled.cancel()
            let out = temp.appendingPathComponent("cancelled-entry")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let dest = out.appendingPathComponent("big.bin")
            do {
                try reader.extractEntry(reader.entries[0], to: dest, control: cancelled)
                Issue.record("Expected CancellationError from a cancelled extractEntry")
            } catch is CancellationError {
                // Expected.
            } catch {
                Issue.record("Expected CancellationError, got \(error)")
            }
            #expect(!exists(dest))
            #expect(leftoverTempFiles(under: out).isEmpty)

            // Cancelled before the call: readEntry propagates CancellationError (not a ZIP error).
            do {
                _ = try reader.readEntry(reader.entries[0], control: cancelled)
                Issue.record("Expected CancellationError from a cancelled readEntry")
            } catch is CancellationError {
                // Expected.
            } catch {
                Issue.record("Expected CancellationError, got \(error)")
            }
        }
    }

    @Test("Reader: Task cancellation while paused throws CancellationError and removes staging")
    func readerTaskCancellation() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZIPArchiveReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let entries = (1...5).map { index in
            RawEntry(
                name: Data("f\(index).txt".utf8),
                data: Data("payload-\(index)".utf8),
                unixMode: 0o100644
            )
        }
        let reader = try ZIPArchiveReader(url: try writeZIP(buildZIP(entries), name: "task-cancel.zip", in: base))
        let control = ArchiveOperationControl()
        let paused = AsyncTestSignal()
        let finished = AsyncTestSignal()
        let outcome = ExtractionOutcomeBox()
        let out = base.appendingPathComponent("task-cancelled-out")

        let task = Task.detached {
            do {
                try reader.extractAll(to: out, control: control) { progress in
                    if progress.completedEntries == 2 {
                        control.pause()
                        paused.signal()
                    }
                }
                outcome.record(.success)
            } catch is CancellationError {
                outcome.record(.cancellation)
            } catch {
                outcome.record(.failure(error.localizedDescription))
            }
            finished.signal()
        }

        #expect(await paused.waitForSignal(timeout: 10), "detached extraction must reach the pause point")
        #expect(!exists(out))
        #expect(stagingDirectories(in: base).count == 1)

        task.cancel()
        #expect(await finished.waitForSignal(timeout: 20), "cancelled detached extraction must finish")
        // Expected: Task cancellation is observed while paused and propagates unchanged.
        #expect(outcome.current == ExtractionOutcomeBox.Outcome.cancellation)
        #expect(!exists(out))
        #expect(stagingDirectories(in: base).isEmpty)
    }

    // MARK: - Reader: error descriptions

    @Test("Reader: ZIPArchiveError provides localized descriptions for every case")
    func readerErrorDescriptions() {
        let errors: [ZIPArchiveError] = [
            .notZIPArchive,
            .malformedArchive("bad"),
            .unsupportedFeature("encrypted"),
            .entryNotFound("x"),
            .extractionFailed("crc"),
        ]
        for error in errors {
            let description = error.errorDescription
            #expect(description != nil && !description!.isEmpty, "missing errorDescription for \(error)")
        }
    }
}
