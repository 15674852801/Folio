import AppKit
import CryptoKit
import Foundation
import Observation

// MARK: - SemanticVersion

/// Strict Semantic Versioning 2.0.0 representation supporting `v` prefixes, 2- or 3-segment versions,
/// prerelease tags (`-beta.1`, `-rc.2`), and build metadata (`+...`).
public struct SemanticVersion: Comparable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        if let pre = prerelease?.trimmingCharacters(in: .whitespacesAndNewlines), !pre.isEmpty {
            self.prerelease = pre
        } else {
            self.prerelease = nil
        }
    }

    /// Parses strings such as `"v1.0.0"`, `"1.0.1"`, `"v1.2.0-beta.1"`, `"1.2"`, `"1.2.3+build.4"`.
    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip optional build metadata (+...)
        if let plusIndex = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIndex])
        }
        guard !trimmed.isEmpty else { return nil }

        let coreString: String
        let prereleaseString: String?
        if let dashIndex = trimmed.firstIndex(of: "-") {
            coreString = String(trimmed[..<dashIndex])
            let pre = String(trimmed[trimmed.index(after: dashIndex)...])
            guard !pre.isEmpty else { return nil }
            let preParts = pre.split(separator: ".", omittingEmptySubsequences: false)
            guard !preParts.isEmpty, preParts.allSatisfy({ !$0.isEmpty }) else { return nil }
            prereleaseString = pre
        } else {
            coreString = trimmed
            prereleaseString = nil
        }

        let parts = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty,
                  part.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
                  let value = Int(part),
                  value >= 0 else {
                return nil
            }
            nums.append(value)
        }

        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums.count == 3 ? nums[2] : 0
        self.prerelease = prereleaseString
    }

    public var isPrerelease: Bool {
        prerelease != nil
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (.some, nil):
            // Prerelease always has lower precedence than the matching stable version (1.0.0-beta.1 < 1.0.0)
            return true
        case (nil, .some):
            return false
        case let (.some(lhsPre), .some(rhsPre)):
            return comparePrerelease(lhsPre, rhsPre) < 0
        }
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let lhsParts = lhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let rhsParts = rhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let count = min(lhsParts.count, rhsParts.count)

        for i in 0..<count {
            let a = lhsParts[i]
            let b = rhsParts[i]
            if a == b { continue }

            let aInt = Int(a)
            let bInt = Int(b)

            switch (aInt, bInt) {
            case let (.some(ai), .some(bi)):
                return ai < bi ? -1 : 1
            case (.some, nil):
                // SemVer 2.0.0: numeric identifiers have lower precedence than non-numeric identifiers
                return -1
            case (nil, .some):
                return 1
            case (nil, nil):
                return a < b ? -1 : 1
            }
        }

        if lhsParts.count != rhsParts.count {
            return lhsParts.count < rhsParts.count ? -1 : 1
        }
        return 0
    }
}

// MARK: - GitHub Release Models

/// Represents a downloadable file attached to a GitHub Release.
public struct GitHubReleaseAsset: Identifiable, Codable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let size: Int64
    public let contentType: String
    public let browserDownloadURL: URL

    public init(
        id: Int,
        name: String,
        size: Int64,
        contentType: String = "application/octet-stream",
        browserDownloadURL: URL
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.contentType = contentType
        self.browserDownloadURL = browserDownloadURL
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case size
        case contentType = "content_type"
        case browserDownloadURL = "browser_download_url"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(Int.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.size = try container.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        self.contentType = try container.decodeIfPresent(String.self, forKey: .contentType) ?? "application/octet-stream"
        self.browserDownloadURL = try container.decode(URL.self, forKey: .browserDownloadURL)
    }
}

/// Errors thrown while decoding or processing GitHub Releases.
public enum GitHubUpdateError: LocalizedError, Sendable {
    case invalidReleaseData(String)
    case httpError(statusCode: Int, message: String)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)
    case invalidApplicationBundle(String)
    case incompatibleExecutableArchitecture(executable: String, detected: String, expected: String)
    case installScriptFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidReleaseData(let reason):
            return "无法解析 GitHub 版本数据：\(reason)"
        case .httpError(_, let message):
            return message
        case .checksumMismatch:
            return "安装包 SHA-256 校验失败，文件可能已损坏或被篡改，已中止安装。"
        case .extractionFailed(let detail):
            return "解压更新包失败：\(detail)"
        case .invalidApplicationBundle(let detail):
            return "更新包校验未通过：\(detail)"
        case .incompatibleExecutableArchitecture(let executable, let detected, let expected):
            return "更新包可执行文件架构校验失败：\(executable)（检测到：\(detected)；当前设备需要：\(expected) 架构），已中止替换，旧版本保持不变。"
        case .installScriptFailed(let detail):
            return "启动原地替换脚本失败：\(detail)"
        }
    }
}

private struct RawGitHubReleaseDTO: Decodable {
    let id: Int
    let tagName: String
    let name: String?
    let body: String?
    let draft: Bool?
    let prerelease: Bool?
    let publishedAt: String?
    let htmlURL: URL
    let assets: [GitHubReleaseAsset]?

    private enum CodingKeys: String, CodingKey {
        case id
        case tagName = "tag_name"
        case name
        case body
        case draft
        case prerelease
        case publishedAt = "published_at"
        case htmlURL = "html_url"
        case assets
    }
}

/// Architecture marker parsed from a release asset filename.
///
/// - `arm64` / `aarch64` => arm64-only
/// - `x86_64` / `x86-64` / `amd64` / `x64` / `intel` => x86_64-only
/// - `universal` (or both an arm64 and an x86_64 marker) => universal (compatible with both)
public enum UpdateAssetArchitecture: String, Sendable, Equatable {
    case arm64
    case x86_64
    case universal
}

/// Parsed metadata for a GitHub Release with architecture-aware update asset selection.
public struct GitHubReleaseInfo: Identifiable, Hashable, Sendable {
    public let id: Int
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let releaseNotes: String
    public let publishedAt: Date?
    public let htmlURL: URL
    public let isPrerelease: Bool
    public let assets: [GitHubReleaseAsset]

    public init(
        id: Int,
        tagName: String,
        version: SemanticVersion,
        title: String,
        releaseNotes: String,
        publishedAt: Date?,
        htmlURL: URL,
        isPrerelease: Bool,
        assets: [GitHubReleaseAsset]
    ) {
        self.id = id
        self.tagName = tagName
        self.version = version
        self.title = title
        self.releaseNotes = releaseNotes
        self.publishedAt = publishedAt
        self.htmlURL = htmlURL
        self.isPrerelease = isPrerelease
        self.assets = assets
    }

    public static var currentArchitecture: String {
        RuntimeArchitecture.current.rawValue
    }

    /// Decodes a single GitHub Release JSON object.
    public static func decodeRelease(from data: Data) throws -> GitHubReleaseInfo {
        let dto: RawGitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(RawGitHubReleaseDTO.self, from: data)
        } catch {
            throw GitHubUpdateError.invalidReleaseData(error.localizedDescription)
        }
        guard let info = makeReleaseInfo(from: dto) else {
            throw GitHubUpdateError.invalidReleaseData("无效的版本号标签：\(dto.tagName)")
        }
        return info
    }

    /// Decodes a JSON array of GitHub Releases, filtering out drafts and non-semver tags.
    public static func decodeReleases(from data: Data) throws -> [GitHubReleaseInfo] {
        let dtos: [RawGitHubReleaseDTO]
        do {
            dtos = try JSONDecoder().decode([RawGitHubReleaseDTO].self, from: data)
        } catch {
            throw GitHubUpdateError.invalidReleaseData(error.localizedDescription)
        }
        return dtos.compactMap { dto -> GitHubReleaseInfo? in
            if dto.draft == true { return nil }
            return makeReleaseInfo(from: dto)
        }
    }

    private static func makeReleaseInfo(from dto: RawGitHubReleaseDTO) -> GitHubReleaseInfo? {
        guard let parsedVersion = SemanticVersion(parsing: dto.tagName) else {
            return nil
        }
        let cleanedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (cleanedTitle?.isEmpty == false) ? cleanedTitle! : dto.tagName
        let notes = dto.body ?? ""
        let publishedDate = dto.publishedAt.flatMap { parseISO8601Date($0) }
        let prerelease = (dto.prerelease ?? false) || parsedVersion.isPrerelease

        return GitHubReleaseInfo(
            id: dto.id,
            tagName: dto.tagName,
            version: parsedVersion,
            title: title,
            releaseNotes: notes,
            publishedAt: publishedDate,
            htmlURL: dto.htmlURL,
            isPrerelease: prerelease,
            assets: dto.assets ?? []
        )
    }

    private static func parseISO8601Date(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: string) {
            return d
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    /// Parses the architecture marker embedded in a release asset filename (case-insensitive).
    /// Returns `nil` for architecture-neutral ("generic") assets.
    ///
    /// Markers: `arm64` / `aarch64` => `.arm64`; `x86_64` / `x86-64` / `amd64` / `x64` / `intel`
    /// => `.x86_64`; `universal` (or both ARM and Intel markers) => `.universal`.
    /// `x64` / `intel` only match as standalone tokens so e.g. `x86_64` is never misread and
    /// unrelated words are not treated as architecture markers.
    public static func assetArchitectureTag(for filename: String) -> UpdateAssetArchitecture? {
        let lower = filename.lowercased()
        let hasUniversal = lower.contains("universal")
        let hasArm64 = lower.contains("arm64") || lower.contains("aarch64")
        let hasX86_64 = lower.contains("x86_64")
            || lower.contains("x86-64")
            || lower.contains("amd64")
            || containsStandaloneMarker(lower, marker: "x64")
            || containsStandaloneMarker(lower, marker: "intel")

        if hasUniversal { return .universal }
        if hasArm64 && hasX86_64 { return .universal }
        if hasArm64 { return .arm64 }
        if hasX86_64 { return .x86_64 }
        return nil
    }

    /// Selects the highest-priority downloadable macOS package for automatic installation.
    ///
    /// Policy (strict architecture safety):
    /// - Assets explicitly tagged with an architecture are the only candidates when the release
    ///   contains any architecture-tagged asset (generic assets are never used as a fallback then).
    /// - Among tagged assets compatible with the host CPU, rank:
    ///   arch-specific `.zip` > universal `.zip` > arch-specific `.dmg` > universal `.dmg`.
    /// - If the release has architecture-tagged assets but none are compatible with the host CPU,
    ///   returns `nil` so the updater surfaces the explicit "no compatible package" error instead
    ///   of installing a wrong-architecture build.
    /// - Only when the release has NO architecture-tagged assets at all, fall back to
    ///   generic `.zip` > generic `.dmg`.
    public func selectPreferredUpdateAsset(
        architecture: String = Self.currentArchitecture
    ) -> GitHubReleaseAsset? {
        let candidates = installableAssets
        let zips = candidates.filter { $0.name.lowercased().hasSuffix(".zip") }
        let dmgs = candidates.filter { $0.name.lowercased().hasSuffix(".dmg") }

        let tagged: [(asset: GitHubReleaseAsset, tag: UpdateAssetArchitecture)] = candidates.compactMap { asset in
            guard let tag = Self.assetArchitectureTag(for: asset.name) else { return nil }
            return (asset, tag)
        }

        // No architecture-tagged assets at all: generic fallback (ZIP > DMG).
        if tagged.isEmpty {
            return zips.first ?? dmgs.first
        }

        let host = RuntimeArchitecture(identifier: architecture)
        let compatible = tagged.filter { Self.isCompatible(tag: $0.tag, host: host) }
        guard !compatible.isEmpty else { return nil }

        let hostMarker: UpdateAssetArchitecture? = host.map { $0 == .arm64 ? .arm64 : .x86_64 }
        let compatibleZips = compatible.filter { $0.asset.name.lowercased().hasSuffix(".zip") }
        let compatibleDMGs = compatible.filter { $0.asset.name.lowercased().hasSuffix(".dmg") }

        if let hostMarker, let match = compatibleZips.first(where: { $0.tag == hostMarker }) {
            return match.asset
        }
        if let match = compatibleZips.first(where: { $0.tag == .universal }) {
            return match.asset
        }
        if let hostMarker, let match = compatibleDMGs.first(where: { $0.tag == hostMarker }) {
            return match.asset
        }
        if let match = compatibleDMGs.first(where: { $0.tag == .universal }) {
            return match.asset
        }
        return nil
    }

    /// Matches a checksum manifest asset (`SHA256SUMS.txt`, `checksums.txt`, or `*sha256*.txt`).
    public var checksumAsset: GitHubReleaseAsset? {
        assets.first { asset in
            let lower = asset.name.lowercased()
            if lower == "sha256sums.txt" || lower == "checksums.txt" {
                return true
            }
            return lower.contains("sha256") && lower.hasSuffix(".txt")
        }
    }

    /// Preferred `.dmg` disk image asset for manual download / backup.
    ///
    /// Excludes wrong-architecture DMGs and ranks arch-specific > universal; a generic DMG is only
    /// used when the release has no architecture-tagged DMG at all.
    public var preferredDMGAsset: GitHubReleaseAsset? {
        let dmgs = installableAssets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let tagged: [(asset: GitHubReleaseAsset, tag: UpdateAssetArchitecture)] = dmgs.compactMap { asset in
            guard let tag = Self.assetArchitectureTag(for: asset.name) else { return nil }
            return (asset, tag)
        }
        guard !tagged.isEmpty else {
            return dmgs.first
        }

        let host = RuntimeArchitecture.current
        let hostMarker: UpdateAssetArchitecture = host == .arm64 ? .arm64 : .x86_64
        let compatible = tagged.filter { Self.isCompatible(tag: $0.tag, host: host) }
        if let match = compatible.first(where: { $0.tag == hostMarker }) {
            return match.asset
        }
        return compatible.first(where: { $0.tag == .universal })?.asset
    }

    private var installableAssets: [GitHubReleaseAsset] {
        let excludedSuffixes = [".txt", ".sha256", ".sig", ".blockmap"]
        return assets.filter { asset in
            let lower = asset.name.lowercased()
            return !excludedSuffixes.contains(where: { lower.hasSuffix($0) })
        }
    }

    private static func isCompatible(
        tag: UpdateAssetArchitecture,
        host: RuntimeArchitecture?
    ) -> Bool {
        switch tag {
        case .universal:
            return true
        case .arm64:
            return host == .arm64
        case .x86_64:
            return host == .x86_64
        }
    }

    /// Returns true when `marker` appears in `lower` as a standalone token (not embedded inside a
    /// longer alphanumeric token). Used for short markers such as `x64` and `intel` that could
    /// otherwise match substrings of unrelated words or composites (e.g. `x86_64`).
    private static func containsStandaloneMarker(_ lower: String, marker: String) -> Bool {
        var searchStart = lower.startIndex
        while let range = lower.range(of: marker, range: searchStart..<lower.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > lower.startIndex else { return true }
                let previous = lower[lower.index(before: range.lowerBound)]
                return !previous.isLetter && !previous.isNumber
            }()
            let afterOK: Bool = {
                guard range.upperBound < lower.endIndex else { return true }
                let next = lower[range.upperBound]
                return !next.isLetter && !next.isNumber
            }()
            if beforeOK && afterOK {
                return true
            }
            searchStart = lower.index(after: range.lowerBound)
        }
        return false
    }
}

// MARK: - UpdateChecksumVerifier

/// Streaming SHA-256 verification utilities backed by Apple's native `CryptoKit`.
public enum UpdateChecksumVerifier {
    /// Parses standard `shasum -a 256` / `sha256sum` manifest content (`<64hex>  <filename>`)
    /// into a `[filename: lowercaseHex]` map. Supports single/multiple spaces, `*` binary markers,
    /// and leading `./` path prefixes.
    public static func parseSHA256Sums(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        let hexSet = CharacterSet(charactersIn: "0123456789abcdefABCDEF")

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }

            // Split first whitespace-delimited token (the 64-char hex digest) from the filename
            guard let firstSpace = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let digestToken = String(line[..<firstSpace])
            guard digestToken.count == 64,
                  digestToken.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
                continue
            }

            var filename = String(line[firstSpace...]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") {
                filename.removeFirst()
                filename = filename.trimmingCharacters(in: .whitespaces)
            }
            while filename.hasPrefix("./") {
                filename.removeFirst(2)
            }
            guard !filename.isEmpty else { continue }

            let lowerHex = digestToken.lowercased()
            result[filename] = lowerHex
        }

        return result
    }

    /// Computes a file's SHA-256 checksum by streaming 64 KB chunks through `CryptoKit.SHA256`.
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 64 * 1024

        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - UpdateState

/// Lifecycle states exposed by `GitHubUpdateManager` for Settings and update sheets.
public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(current: SemanticVersion, latest: GitHubReleaseInfo?, checkedAt: Date)
    case updateAvailable(GitHubReleaseInfo)
    case downloading(
        release: GitHubReleaseInfo,
        progress: Double,
        receivedBytes: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double
    )
    case verifying(release: GitHubReleaseInfo)
    case extracting(release: GitHubReleaseInfo)
    case installing(release: GitHubReleaseInfo)
    case failed(message: String, canOpenReleasePage: Bool)

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .extracting, .installing:
            return true
        case .idle, .upToDate, .updateAvailable, .failed:
            return false
        }
    }
}

/// Outcome of an in-app install attempt (`GitHubUpdateManager.downloadAndInstallUpdate`).
public enum UpdateInstallOutcome: Equatable, Sendable {
    /// The detached replacement script was launched and the app is terminating/relaunching.
    case launched
    /// The pre-install gate held because transfer activity appeared after the download/validation
    /// finished: nothing was replaced or terminated, staging was cleaned, and `state` is back to
    /// `.updateAvailable(release)`.
    case deferredForTransfers
    /// The attempt was cancelled (user cancelled the download or a newer download superseded it).
    case cancelled
    /// The attempt failed before launch; `state` carries the user-facing failure message.
    case failed(String)
}

// MARK: - Non-Isolated Streaming Download Coordinator

/// Description of a single in-flight download, supplied to the injectable controller factory.
struct UpdateDownloadRequest: Sendable {
    let downloadID: UUID
    let url: URL
    let destinationURL: URL
    let expectedSize: Int64
    let userAgent: String
}

/// Abstraction over the streaming download used by `GitHubUpdateManager`.
///
/// Production always uses `ActiveDownloadController` (native `URLSession` download task with
/// progress reporting). Tests can inject a deterministic fake via
/// `GitHubUpdateManager.downloadControllerFactory` to drive cancellation/completion orderings.
protocol UpdateDownloadControlling: AnyObject, Sendable {
    func download(from url: URL, userAgent: String) async throws -> URL
    func cancel()
}

typealias UpdateDownloadControllerFactory = (
    UpdateDownloadRequest,
    @escaping @Sendable (Double, Int64, Int64, Double) -> Void
) -> any UpdateDownloadControlling

private final class ActiveDownloadController: NSObject, URLSessionDownloadDelegate, UpdateDownloadControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let destinationURL: URL
    private let expectedSize: Int64
    private let onProgress: @Sendable (Double, Int64, Int64, Double) -> Void

    private var lastSampleDate = Date()
    private var lastSampleBytes: Int64 = 0
    private var smoothedBytesPerSecond: Double = 0
    private var lastReportedDate = Date.distantPast
    private var finished = false

    init(
        destinationURL: URL,
        expectedSize: Int64,
        onProgress: @escaping @Sendable (Double, Int64, Int64, Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedSize = expectedSize
        self.onProgress = onProgress
        super.init()
    }

    func download(from url: URL, userAgent: String) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 1800
            config.httpAdditionalHeaders = ["User-Agent": userAgent]

            let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            let downloadTask = urlSession.downloadTask(with: url)

            lock.lock()
            self.continuation = cont
            self.session = urlSession
            self.task = downloadTask
            self.lastSampleDate = Date()
            self.lastSampleBytes = 0
            lock.unlock()

            downloadTask.resume()
        }
    }

    func cancel() {
        lock.lock()
        let activeTask = task
        let activeSession = session
        lock.unlock()
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }

    private func complete(with result: Result<URL, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        let activeSession = session
        continuation = nil
        task = nil
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        switch result {
        case .success(let url):
            cont?.resume(returning: url)
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        let effectiveTotal = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedSize

        lock.lock()
        let dt = now.timeIntervalSince(lastSampleDate)
        if dt >= 0.25 {
            let deltaBytes = max(0, totalBytesWritten - lastSampleBytes)
            let instantRate = Double(deltaBytes) / dt
            smoothedBytesPerSecond = smoothedBytesPerSecond == 0
                ? instantRate
                : (smoothedBytesPerSecond * 0.65 + instantRate * 0.35)
            lastSampleDate = now
            lastSampleBytes = totalBytesWritten
        }
        let shouldReport = now.timeIntervalSince(lastReportedDate) >= 0.08
            || (effectiveTotal > 0 && totalBytesWritten >= effectiveTotal)
        let rate = smoothedBytesPerSecond
        if shouldReport {
            lastReportedDate = now
        }
        lock.unlock()

        guard shouldReport else { return }
        let progress: Double
        if effectiveTotal > 0 {
            progress = min(1.0, max(0.0, Double(totalBytesWritten) / Double(effectiveTotal)))
        } else {
            progress = 0
        }
        onProgress(progress, totalBytesWritten, effectiveTotal, rate)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            complete(with: .failure(
                GitHubUpdateError.httpError(
                    statusCode: httpResponse.statusCode,
                    message: "下载更新包失败（HTTP \(httpResponse.statusCode)），请稍后重试或前往 Releases 页面手动下载。"
                )
            ))
            return
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            complete(with: .success(destinationURL))
        } catch {
            complete(with: .failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            complete(with: .failure(error))
        }
    }
}

// MARK: - Subprocess Helper

private struct SubprocessResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

private func runSubprocess(executablePath: String, arguments: [String]) -> SubprocessResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executablePath)
    process.arguments = arguments

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return SubprocessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
    }

    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    return SubprocessResult(
        exitCode: process.terminationStatus,
        stdout: String(data: outData, encoding: .utf8) ?? "",
        stderr: String(data: errData, encoding: .utf8) ?? ""
    )
}

private func shellQuote(_ raw: String) -> String {
    "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - GitHubUpdateManager

/// Native, zero-dependency GitHub Releases updater with SemVer comparison, streaming download
/// progress, SHA-256 verification, `.zip`/`.dmg` extraction, bundle identity check, and atomic
/// in-place replacement with rollback and automatic relaunch.
@MainActor
@Observable
public final class GitHubUpdateManager {
    public static let shared = GitHubUpdateManager()

    private enum DefaultsKey {
        static let autoCheckEnabled = "folio.updater.autoCheckEnabled"
        static let includePrereleases = "folio.updater.includePrereleases"
        static let lastCheckedAt = "folio.updater.lastCheckedAt"
        static let skippedVersionTag = "folio.updater.skippedVersionTag"
    }

    private static let defaultRepositorySlug = "15674852801/Folio"
    private static let automaticCheckInterval: TimeInterval = 24 * 60 * 60

    public let repositorySlug: String
    public let releasesPageURL: URL
    public let currentVersionString: String
    public let currentVersion: SemanticVersion
    public let currentBuildNumber: String
    /// Bundle identifier expected inside a downloaded update bundle. Resolved from the injected
    /// running `bundle` (`Bundle.main.bundleIdentifier` for the real app), falling back to
    /// `SystemIntegrationManager.folioBundleIdentifier` for test/CLI/non-`.app` runs. Custom
    /// `FOLIO_BUNDLE_ID` builds therefore only accept updates built with the same identifier.
    public let expectedBundleIdentifier: String

    public var state: UpdateState = .idle
    public var availableUpdate: GitHubReleaseInfo?
    public var latestFetchedRelease: GitHubReleaseInfo?
    public var releaseHistory: [GitHubReleaseInfo] = []

    public var autoCheckEnabled: Bool {
        didSet {
            defaults.set(autoCheckEnabled, forKey: DefaultsKey.autoCheckEnabled)
        }
    }

    public var includePrereleases: Bool {
        didSet {
            defaults.set(includePrereleases, forKey: DefaultsKey.includePrereleases)
        }
    }

    public var lastCheckedAt: Date? {
        didSet {
            if let lastCheckedAt {
                defaults.set(lastCheckedAt.timeIntervalSince1970, forKey: DefaultsKey.lastCheckedAt)
            } else {
                defaults.removeObject(forKey: DefaultsKey.lastCheckedAt)
            }
        }
    }

    public var skippedVersionTag: String? {
        didSet {
            if let skippedVersionTag, !skippedVersionTag.isEmpty {
                defaults.set(skippedVersionTag, forKey: DefaultsKey.skippedVersionTag)
            } else {
                defaults.removeObject(forKey: DefaultsKey.skippedVersionTag)
            }
        }
    }

    /// True when a newer release has been discovered and has not been explicitly skipped by the user.
    public var hasUnreadAvailableUpdate: Bool {
        guard let update = availableUpdate else { return false }
        return skippedVersionTag != update.tagName
    }

    /// Reads bundled `CHANGELOG.md` from `Bundle.main` if present, otherwise returns concise built-in v1.0.0 notes.
    public var bundledChangelogMarkdown: String {
        if let url = bundle.url(forResource: "CHANGELOG", withExtension: "md"),
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return Self.fallbackBundledChangelog
    }

    private let bundle: Bundle
    private let defaults: UserDefaults
    private let apiSession: URLSession

    /// Test seam: injects a deterministic download controller. Production leaves this `nil` and
    /// uses `ActiveDownloadController` backed by `URLSession`.
    @ObservationIgnored
    var downloadControllerFactory: UpdateDownloadControllerFactory?

    /// Unique id of the download generation that currently owns the download slot. Late progress
    /// callbacks, error handlers and cleanup from a cancelled/superseded generation compare against
    /// this id and become no-ops, so an immediate retry is never clobbered by the old task.
    @ObservationIgnored
    internal private(set) var activeDownloadIdentifier: UUID?

    /// Controller of the download currently owning the download slot (internal for lifecycle/race tests).
    @ObservationIgnored
    internal private(set) var activeDownloadController: (any UpdateDownloadControlling)?

    /// Test seam: overrides launching the detached replacement script. Production leaves this
    /// `nil` and writes + launches the real `folio-apply-update.sh` via
    /// `launchDetachedReplacementScript(targetAppURL:newAppURL:stagingDir:)`.
    @ObservationIgnored
    internal var replacementLaunchHandler: (@MainActor (_ targetAppURL: URL, _ newAppURL: URL, _ stagingDir: URL) throws -> Void)?

    /// Test seam: overrides recording the pre-update version / Full Disk Access handoff marker
    /// just before termination. Production leaves this `nil` and uses
    /// `SystemIntegrationManager.shared` + `recordPendingInAppUpdate`.
    @ObservationIgnored
    internal var pendingUpdateRecorder: (@MainActor (_ fromVersion: String, _ targetVersion: String) -> Void)?

    /// Test seam: overrides the final "terminate the app for relaunch" step. Production leaves
    /// this `nil` and calls `SystemIntegrationManager.terminateApplicationForRelaunch`; tests
    /// inject a closure so they can assert termination happened without killing the test runner.
    @ObservationIgnored
    internal var terminationHandler: (@MainActor () -> Void)?

    /// Test seam: overrides the root directory under which per-update staging directories
    /// (`FolioUpdate-<UUID>`) are created. Production leaves this `nil` and uses
    /// `FileManager.default.temporaryDirectory`; tests point it at a temp root to assert that
    /// deferred/failed attempts clean up their staging directory deterministically.
    @ObservationIgnored
    internal var stagingRootDirectoryOverride: URL?

    public init(
        bundle: Bundle = .main,
        userDefaults: UserDefaults = .standard,
        urlSession: URLSession? = nil
    ) {
        self.bundle = bundle
        self.defaults = userDefaults
        self.expectedBundleIdentifier = SystemIntegrationManager.resolvedBundleIdentifier(for: bundle)

        let info = bundle.infoDictionary
        let configuredRepo = (info?["FolioGitHubRepository"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = (configuredRepo?.isEmpty == false) ? configuredRepo! : Self.defaultRepositorySlug
        self.repositorySlug = repo
        self.releasesPageURL = URL(string: "https://github.com/\(repo)/releases")
            ?? URL(string: "https://github.com/\(Self.defaultRepositorySlug)/releases")!

        let shortVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let versionStr = (shortVersion?.isEmpty == false) ? shortVersion! : "1.0.0"
        self.currentVersionString = versionStr
        self.currentVersion = SemanticVersion(parsing: versionStr) ?? SemanticVersion(major: 1, minor: 0, patch: 0)

        let buildStr = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentBuildNumber = (buildStr?.isEmpty == false) ? buildStr! : "1"

        if userDefaults.object(forKey: DefaultsKey.autoCheckEnabled) != nil {
            self.autoCheckEnabled = userDefaults.bool(forKey: DefaultsKey.autoCheckEnabled)
        } else {
            self.autoCheckEnabled = true
        }

        self.includePrereleases = userDefaults.bool(forKey: DefaultsKey.includePrereleases)

        if userDefaults.object(forKey: DefaultsKey.lastCheckedAt) != nil {
            let ts = userDefaults.double(forKey: DefaultsKey.lastCheckedAt)
            self.lastCheckedAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        } else {
            self.lastCheckedAt = nil
        }

        let skipped = userDefaults.string(forKey: DefaultsKey.skippedVersionTag)
        self.skippedVersionTag = (skipped?.isEmpty == false) ? skipped : nil

        if let urlSession {
            self.apiSession = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.apiSession = URLSession(configuration: config)
        }
    }

    // MARK: - Checking Updates

    /// Checks GitHub Releases for a newer version of Folio.
    /// Background (`userInitiated == false`) checks respect `autoCheckEnabled` and a 24-hour throttle.
    public func checkForUpdates(userInitiated: Bool) async {
        guard !state.isBusy else { return }

        if !userInitiated {
            guard autoCheckEnabled else { return }
            if let last = lastCheckedAt,
               Date().timeIntervalSince(last) < Self.automaticCheckInterval {
                return
            }
        }

        state = .checking

        do {
            let (candidate, history) = try await fetchLatestAndHistory()
            let now = Date()
            lastCheckedAt = now
            releaseHistory = history
            latestFetchedRelease = candidate

            if let candidate, candidate.version > currentVersion {
                availableUpdate = candidate
                if userInitiated || skippedVersionTag != candidate.tagName {
                    state = .updateAvailable(candidate)
                } else {
                    state = .upToDate(current: currentVersion, latest: candidate, checkedAt: now)
                }
            } else {
                availableUpdate = nil
                state = .upToDate(current: currentVersion, latest: candidate, checkedAt: now)
            }
        } catch {
            if userInitiated {
                state = .failed(message: localizedNetworkError(error), canOpenReleasePage: true)
            } else {
                state = .idle
            }
        }
    }

    public func skipVersion(_ release: GitHubReleaseInfo) {
        skippedVersionTag = release.tagName
        if case .updateAvailable(let current) = state, current.tagName == release.tagName {
            state = .idle
        }
    }

    public func clearSkippedVersion() {
        skippedVersionTag = nil
    }

    public func openReleasesPage(for release: GitHubReleaseInfo? = nil) {
        NSWorkspace.shared.open(release?.htmlURL ?? releasesPageURL)
    }

    // MARK: - Download, Verify & Atomic In-Place Install

    /// Downloads the preferred release package, verifies its SHA-256 checksum if `SHA256SUMS.txt`
    /// is published, extracts & validates `Folio.app`, consults the optional `preInstallGate`
    /// immediately before installation, and performs an atomic in-place swap & relaunch.
    ///
    /// - Parameter preInstallGate: Consulted after download, SHA-256 verification and extraction /
    ///   validation, and before launching the replacement script, recording the pending-update
    ///   handoff marker or terminating the app. It is the final safety check against transfers that
    ///   were started while the download was in flight (e.g. after the update sheet was closed):
    ///   return `true` to continue, or `false` to defer. When the gate defers, nothing is replaced
    ///   or terminated, staging is cleaned up, state returns to `.updateAvailable(release)` and
    ///   the outcome is `.deferredForTransfers`.
    /// - Returns: What happened. `.launched` means the replacement script was started and the app
    ///   is terminating; `.deferredForTransfers` means the gate held; `.cancelled` / `.failed`
    ///   mean the attempt ended before launch.
    @discardableResult
    public func downloadAndInstallUpdate(
        _ release: GitHubReleaseInfo,
        preInstallGate: (@MainActor () async -> Bool)? = nil
    ) async -> UpdateInstallOutcome {
        guard !state.isBusy else {
            return .failed("当前已有更新任务正在进行，未重复启动安装。")
        }

        guard let asset = release.selectPreferredUpdateAsset() else {
            let message = "该版本未提供兼容当前架构（\(GitHubReleaseInfo.currentArchitecture)）的安装包，请前往 Releases 页面手动下载。"
            state = .failed(message: message, canOpenReleasePage: true)
            return .failed(message)
        }

        // Every download attempt owns a unique generation id. All async callbacks/cleanup from an
        // older (cancelled) download compare against `activeDownloadIdentifier` and become no-ops,
        // so an immediate retry can never have its state or controller clobbered by the old task.
        let downloadID = UUID()
        let stagingRoot = stagingRootDirectoryOverride ?? FileManager.default.temporaryDirectory
        let stagingDir = stagingRoot
            .appendingPathComponent("FolioUpdate-\(UUID().uuidString)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            let message = "无法创建临时更新目录：\(error.localizedDescription)"
            state = .failed(message: message, canOpenReleasePage: true)
            return .failed(message)
        }

        let downloadedFileURL = stagingDir.appendingPathComponent(asset.name)
        var preserveStagingDirectory = false
        defer {
            // Only the generation that still owns the download slot may clear shared state; a
            // cancelled generation must never clear a newer download's controller.
            if activeDownloadIdentifier == downloadID {
                activeDownloadIdentifier = nil
                activeDownloadController = nil
            }
            if !preserveStagingDirectory {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        // 1. Streaming download with progress & transfer speed
        state = .downloading(
            release: release,
            progress: 0,
            receivedBytes: 0,
            totalBytes: asset.size,
            bytesPerSecond: 0
        )

        let onProgress: @Sendable (Double, Int64, Int64, Double) -> Void = { [weak self] progress, received, total, rate in
            Task { @MainActor [weak self] in
                // Stale progress from a cancelled/superseded generation must never touch state.
                guard let self, self.activeDownloadIdentifier == downloadID else { return }
                guard case .downloading(let activeRelease, _, _, _, _) = self.state,
                      activeRelease.id == release.id else { return }
                self.state = .downloading(
                    release: release,
                    progress: progress,
                    receivedBytes: received,
                    totalBytes: total,
                    bytesPerSecond: rate
                )
            }
        }

        let request = UpdateDownloadRequest(
            downloadID: downloadID,
            url: asset.browserDownloadURL,
            destinationURL: downloadedFileURL,
            expectedSize: asset.size,
            userAgent: userAgentHeader
        )

        let controller: any UpdateDownloadControlling
        if let downloadControllerFactory {
            controller = downloadControllerFactory(request, onProgress)
        } else {
            controller = ActiveDownloadController(
                destinationURL: downloadedFileURL,
                expectedSize: asset.size,
                onProgress: onProgress
            )
        }
        activeDownloadIdentifier = downloadID
        activeDownloadController = controller

        do {
            _ = try await controller.download(from: asset.browserDownloadURL, userAgent: userAgentHeader)
        } catch {
            // A cancelled/superseded generation must never overwrite the newer download's state.
            guard activeDownloadIdentifier == downloadID else { return .cancelled }
            activeDownloadIdentifier = nil
            activeDownloadController = nil
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                state = .updateAvailable(release)
                return .cancelled
            } else {
                let message = localizedNetworkError(error)
                state = .failed(message: message, canOpenReleasePage: true)
                return .failed(message)
            }
        }

        // Cancel requested while the final bytes were being delivered: `cancelDownload()` already
        // restored `.updateAvailable`, and a retry may already own the active download slot.
        guard activeDownloadIdentifier == downloadID else { return .cancelled }

        // The transfer finished for the active generation; release the controller but keep the
        // generation id so late callbacks from older generations stay filtered out.
        activeDownloadController = nil

        // 2. Strict SHA-256 verification when checksum manifest is provided
        if let checksumAsset = release.checksumAsset {
            state = .verifying(release: release)
            do {
                try await verifyDownloadedAsset(
                    downloadedFileURL,
                    assetName: asset.name,
                    checksumAsset: checksumAsset
                )
            } catch {
                let message = localizedNetworkError(error)
                state = .failed(message: message, canOpenReleasePage: true)
                return .failed(message)
            }
        }

        // 3. Extract .zip / .dmg and validate extracted .app bundle
        state = .extracting(release: release)
        let extractedAppURL: URL
        do {
            extractedAppURL = try await extractAndValidateApp(
                archiveURL: downloadedFileURL,
                assetName: asset.name,
                stagingDir: stagingDir
            )
        } catch {
            let message = error.localizedDescription
            state = .failed(message: message, canOpenReleasePage: true)
            return .failed(message)
        }

        // 4. Final pre-install gate (R2-14): transfer activity may have appeared while the download,
        //    verification and extraction were running (for example the update sheet was closed and
        //    the user started a copy). Never launch the replacement script or terminate while
        //    transfers are active; defer and let the coordinator re-prompt the user.
        if let preInstallGate {
            let allowed = await preInstallGate()
            guard allowed else {
                state = .updateAvailable(release)
                return .deferredForTransfers
            }
        }

        // 5. Install in-place (or reveal extracted .app in development/non-bundle runs)
        state = .installing(release: release)

        let currentBundleURL = bundle.bundleURL
        let runningFromAppBundle = currentBundleURL.pathExtension.lowercased() == "app"
            && FileManager.default.fileExists(
                atPath: currentBundleURL.appendingPathComponent("Contents/Info.plist").path
            )

        guard runningFromAppBundle else {
            preserveStagingDirectory = true
            NSWorkspace.shared.activateFileViewerSelecting([extractedAppURL])
            let message = "当前处于开发调试模式（非 .app 应用包），已将校验通过的 \(extractedAppURL.lastPathComponent) 解压并为您定位，请手动运行或替换正式应用。"
            state = .failed(message: message, canOpenReleasePage: false)
            return .failed(message)
        }

        do {
            if let replacementLaunchHandler {
                try replacementLaunchHandler(currentBundleURL, extractedAppURL, stagingDir)
            } else {
                try launchDetachedReplacementScript(
                    targetAppURL: currentBundleURL,
                    newAppURL: extractedAppURL,
                    stagingDir: stagingDir
                )
            }
            preserveStagingDirectory = true
        } catch {
            let message = error.localizedDescription
            state = .failed(message: message, canOpenReleasePage: true)
            return .failed(message)
        }

        // Record pre-update version & Full Disk Access state so the relaunched version
        // can proactively guide the user if macOS invalidates ad-hoc TCC permissions.
        if let pendingUpdateRecorder {
            pendingUpdateRecorder(currentVersionString, release.version.description)
        } else {
            let hadFullDiskAccess = SystemIntegrationManager.shared.refreshFullDiskAccessStatus().isGranted
                || defaults.bool(forKey: "folio.fda.wasPreviouslyGranted")
            SystemIntegrationManager.recordPendingInAppUpdate(
                fromVersion: currentVersionString,
                targetVersion: release.version.description,
                hadFullDiskAccess: hadFullDiskAccess,
                in: defaults
            )
        }

        // Give the detached bash helper a brief moment to initialize, then cleanly dismiss
        // any attached modal sheets (UpdateSheet) and terminate Folio so the updater swaps cleanly.
        try? await Task.sleep(for: .milliseconds(120))
        if let terminationHandler {
            terminationHandler()
        } else {
            SystemIntegrationManager.terminateApplicationForRelaunch(userDefaults: defaults)
        }
        return .launched
    }

    public func cancelDownload() {
        guard case .downloading(let release, _, _, _, _) = state else { return }
        // Detach the cancelled generation before cancelling so its late error/cleanup callbacks
        // are ignored and an immediate retry can claim the download slot.
        activeDownloadIdentifier = nil
        activeDownloadController?.cancel()
        activeDownloadController = nil
        state = .updateAvailable(release)
    }

    // MARK: - GitHub API Requests

    private var userAgentHeader: String {
        "Folio/\(currentVersionString) (macOS; \(GitHubReleaseInfo.currentArchitecture))"
    }

    private func makeGitHubRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgentHeader, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        return request
    }

    private func fetchLatestAndHistory() async throws -> (GitHubReleaseInfo?, [GitHubReleaseInfo]) {
        let base = "https://api.github.com/repos/\(repositorySlug)"
        guard let listURL = URL(string: "\(base)/releases?per_page=10"),
              let latestURL = URL(string: "\(base)/releases/latest") else {
            throw GitHubUpdateError.invalidReleaseData("无效的仓库配置：\(repositorySlug)")
        }

        if includePrereleases {
            let releases = try await fetchReleaseList(url: listURL)
            let best = releases.max(by: { $0.version < $1.version })
            return (best, releases)
        }

        // Stable channel: query `/releases/latest` first; gracefully fall back to `/releases?per_page=10` on 404.
        let latestRequest = makeGitHubRequest(url: latestURL)
        let (data, response) = try await apiSession.data(for: latestRequest)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubUpdateError.invalidReleaseData("服务器返回了非 HTTP 响应")
        }

        if http.statusCode == 200 {
            let latest = try GitHubReleaseInfo.decodeRelease(from: data)
            let history = (try? await fetchReleaseList(url: listURL)) ?? [latest]
            return (latest, history)
        }

        if http.statusCode == 404 {
            let releases = try await fetchReleaseList(url: listURL)
            let stableReleases = releases.filter { !$0.isPrerelease }
            let best = stableReleases.max(by: { $0.version < $1.version })
            return (best, releases)
        }

        throw makeHTTPError(response: http)
    }

    private func fetchReleaseList(url: URL) async throws -> [GitHubReleaseInfo] {
        let request = makeGitHubRequest(url: url)
        let (data, response) = try await apiSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubUpdateError.invalidReleaseData("服务器返回了非 HTTP 响应")
        }
        if http.statusCode == 404 {
            return []
        }
        guard http.statusCode == 200 else {
            throw makeHTTPError(response: http)
        }
        return try GitHubReleaseInfo.decodeReleases(from: data)
    }

    private func makeHTTPError(response: HTTPURLResponse) -> GitHubUpdateError {
        let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")
        if response.statusCode == 403 && remaining == "0" || response.statusCode == 429 {
            return .httpError(
                statusCode: response.statusCode,
                message: "GitHub API 访问次数已达上限（限流），请稍后重试或直接前往 Releases 页面查看。"
            )
        }
        if response.statusCode == 403 {
            return .httpError(
                statusCode: response.statusCode,
                message: "GitHub API 拒绝访问（HTTP 403，可能触发限流），请稍后重试或前往 Releases 页面下载。"
            )
        }
        return .httpError(
            statusCode: response.statusCode,
            message: "GitHub 服务返回异常状态（HTTP \(response.statusCode)），请稍后重试。"
        )
    }

    private func localizedNetworkError(_ error: Error) -> String {
        if let updateError = error as? GitHubUpdateError {
            return updateError.localizedDescription
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "当前网络未连接，无法检查或下载更新。"
            case .timedOut:
                return "连接 GitHub 超时，请检查网络环境或前往 Releases 页面手动下载。"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "无法连接到 GitHub 服务器，请检查网络或代理设置。"
            case .secureConnectionFailed, .serverCertificateUntrusted:
                return "与 GitHub 的安全连接校验失败，请检查系统时间或网络代理。"
            default:
                return "网络请求失败：\(urlError.localizedDescription)"
            }
        }
        return error.localizedDescription
    }

    // MARK: - Verification, Extraction & Atomic Swap Script

    private func verifyDownloadedAsset(
        _ fileURL: URL,
        assetName: String,
        checksumAsset: GitHubReleaseAsset
    ) async throws {
        var req = URLRequest(url: checksumAsset.browserDownloadURL)
        req.setValue(userAgentHeader, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20

        let (manifestData, response) = try await apiSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubUpdateError.httpError(
                statusCode: http.statusCode,
                message: "无法获取校验文件 \(checksumAsset.name)（HTTP \(http.statusCode)），已中止安装以确保安全。"
            )
        }
        guard let manifestText = String(data: manifestData, encoding: .utf8) else {
            throw GitHubUpdateError.invalidReleaseData("校验文件 \(checksumAsset.name) 编码无效")
        }

        let sums = UpdateChecksumVerifier.parseSHA256Sums(manifestText)
        let expectedHash = sums[assetName]
            ?? sums.first(where: { ($0.key as NSString).lastPathComponent.lowercased() == assetName.lowercased() })?.value

        guard let expectedHash else {
            return
        }

        let actualHash = try await Task.detached(priority: .userInitiated) {
            try UpdateChecksumVerifier.sha256Hex(of: fileURL)
        }.value

        guard actualHash.lowercased() == expectedHash.lowercased() else {
            throw GitHubUpdateError.checksumMismatch(expected: expectedHash, actual: actualHash)
        }
    }

    /// Extracts the downloaded archive into `stagingDir`, locates the `.app`, verifies its bundle
    /// identifier matches the expected running identifier, and validates that its main executable
    /// contains a Mach-O slice for `expectedArchitecture` before returning the app URL.
    ///
    /// Internal (not private) so lifecycle tests can exercise the extraction + validation pipeline
    /// directly with synthetic bundles and both expected architectures.
    internal func extractAndValidateApp(
        archiveURL: URL,
        assetName: String,
        stagingDir: URL,
        expectedArchitecture: RuntimeArchitecture = .current
    ) async throws -> URL {
        let expectedBundleID = expectedBundleIdentifier

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            let lower = assetName.lowercased()
            if lower.hasSuffix(".zip") {
                let res = runSubprocess(
                    executablePath: "/usr/bin/ditto",
                    arguments: ["-xk", archiveURL.path, extractDir.path]
                )
                guard res.exitCode == 0 else {
                    throw GitHubUpdateError.extractionFailed(res.stderr.isEmpty ? "ditto 解压失败" : res.stderr)
                }
            } else if lower.hasSuffix(".dmg") {
                let mountDir = stagingDir.appendingPathComponent("mount", isDirectory: true)
                try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)

                let attachRes = runSubprocess(
                    executablePath: "/usr/bin/hdiutil",
                    arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, archiveURL.path]
                )
                guard attachRes.exitCode == 0 else {
                    throw GitHubUpdateError.extractionFailed(attachRes.stderr.isEmpty ? "无法挂载 DMG 镜像" : attachRes.stderr)
                }
                defer {
                    _ = runSubprocess(
                        executablePath: "/usr/bin/hdiutil",
                        arguments: ["detach", mountDir.path, "-force"]
                    )
                }

                guard let mountedApp = Self.locateAppBundle(in: mountDir) else {
                    throw GitHubUpdateError.invalidApplicationBundle("DMG 镜像中未找到 .app 应用包")
                }

                let copiedApp = extractDir.appendingPathComponent(mountedApp.lastPathComponent, isDirectory: true)
                let copyRes = runSubprocess(
                    executablePath: "/usr/bin/ditto",
                    arguments: [mountedApp.path, copiedApp.path]
                )
                guard copyRes.exitCode == 0 else {
                    throw GitHubUpdateError.extractionFailed(copyRes.stderr.isEmpty ? "复制 DMG 应用失败" : copyRes.stderr)
                }
            } else {
                throw GitHubUpdateError.extractionFailed("不支持的安装包格式：\(assetName)")
            }

            guard let appURL = Self.locateAppBundle(in: extractDir) else {
                throw GitHubUpdateError.invalidApplicationBundle("更新包中未找到 Folio.app")
            }

            let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
            guard let plistData = try? Data(contentsOf: infoPlistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
                throw GitHubUpdateError.invalidApplicationBundle("无法读取新版 Info.plist")
            }

            let bundleID = plist["CFBundleIdentifier"] as? String
            guard bundleID == expectedBundleID else {
                throw GitHubUpdateError.invalidApplicationBundle(
                    "应用标识符不匹配（期望 \(expectedBundleID)，实际 \(bundleID ?? "无")）"
                )
            }

            guard let executableName = plist["CFBundleExecutable"] as? String,
                  !executableName.isEmpty else {
                throw GitHubUpdateError.invalidApplicationBundle("新版 Info.plist 缺少 CFBundleExecutable")
            }

            let execPath = appURL.appendingPathComponent("Contents/MacOS/\(executableName)").path
            guard fm.isExecutableFile(atPath: execPath) else {
                throw GitHubUpdateError.invalidApplicationBundle("新版应用缺少可执行文件 \(executableName)")
            }

            // Native Mach-O header check: never replace a healthy install with an executable built
            // for the wrong CPU architecture (e.g. an Intel Mac picking an arm64 zip).
            try Self.validateExecutableArchitecture(
                executableURL: URL(fileURLWithPath: execPath),
                expectedArchitecture: expectedArchitecture
            )

            return appURL
        }.value
    }

    /// Validates that the Mach-O executable at `executableURL` contains a slice for
    /// `expectedArchitecture` (defaults to the current runtime architecture).
    ///
    /// Throws `GitHubUpdateError.incompatibleExecutableArchitecture` when the file is not a valid
    /// Mach-O/Fat binary or only contains other architectures.
    nonisolated internal static func validateExecutableArchitecture(
        executableURL: URL,
        expectedArchitecture: RuntimeArchitecture = .current
    ) throws {
        let executableName = executableURL.lastPathComponent
        let info: MachOBinaryArchitectureInfo
        do {
            info = try MachOArchitectureInspector.inspect(fileAt: executableURL)
        } catch {
            throw GitHubUpdateError.incompatibleExecutableArchitecture(
                executable: executableName,
                detected: "无法解析 Mach-O 头（\(error.localizedDescription)）",
                expected: expectedArchitecture.rawValue
            )
        }

        guard info.supports(expectedArchitecture) else {
            throw GitHubUpdateError.incompatibleExecutableArchitecture(
                executable: executableName,
                detected: info.detectedDescription,
                expected: expectedArchitecture.rawValue
            )
        }
    }

    nonisolated private static func locateAppBundle(in rootDirectory: URL) -> URL? {
        let fm = FileManager.default
        guard let topEntries = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        if let exact = topEntries.first(where: { $0.lastPathComponent == "Folio.app" }) {
            return exact
        }
        if let anyApp = topEntries.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return anyApp
        }

        // Check one subdirectory level deep (common when zip wraps a release folder)
        for dir in topEntries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if let nested = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) {
                if let exact = nested.first(where: { $0.lastPathComponent == "Folio.app" }) {
                    return exact
                }
                if let anyApp = nested.first(where: { $0.pathExtension.lowercased() == "app" }) {
                    return anyApp
                }
            }
        }
        return nil
    }

    nonisolated internal static func buildReplacementScript(
        targetPID: Int32,
        targetAppPath: String,
        newAppPath: String,
        stagingDirPath: String
    ) -> String {
        """
        #!/bin/bash
        set -u

        TARGET_PID=\(targetPID)
        TARGET_APP=\(shellQuote(targetAppPath))
        NEW_APP=\(shellQuote(newAppPath))
        STAGING_DIR=\(shellQuote(stagingDirPath))
        SELF="$0"
        PARENT_DIR="$(dirname "$TARGET_APP")"
        # The staging directory name is unique per update run (FolioUpdate-<UUID>) and identical in
        # the parent and the elevated helper, so backup paths stay stable across both invocations.
        RUN_ID="$(basename "$STAGING_DIR")"
        BACKUP_APP="${TARGET_APP}.folio-backup-${RUN_ID}"
        BACKUP_CONTENTS="${TARGET_APP}.folio-contents-backup-${RUN_ID}"
        DISCARD_APP="${TARGET_APP}.folio-failed-backup-${RUN_ID}"
        DISCARD_CONTENTS="${TARGET_APP}.folio-failed-contents-${RUN_ID}"

        # Tool paths are environment-overridable so tests can run this real script quickly with
        # mock launch / health / registration commands and without opening GUI apps.
        LSREGISTER="${FOLIO_UPDATE_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
        OPEN_BIN="${FOLIO_UPDATE_OPEN_BIN:-/usr/bin/open}"
        # Liveness uses `ps -axo pid=,command=` plus a literal prefix match on the executable path
        # (never a regex, so `( ) + . [ ]` and spaces in the app path are safe). macOS ships `ps`
        # at /bin/ps; prefer /usr/bin/ps when a system provides it there.
        if [ -n "${FOLIO_UPDATE_PS_BIN:-}" ]; then
          PS_BIN="$FOLIO_UPDATE_PS_BIN"
        elif [ -x /usr/bin/ps ]; then
          PS_BIN="/usr/bin/ps"
        else
          PS_BIN="/bin/ps"
        fi
        OSASCRIPT_BIN="${FOLIO_UPDATE_OSASCRIPT_BIN:-/usr/bin/osascript}"
        HEALTH_SECONDS="${FOLIO_UPDATE_HEALTH_SECONDS:-3}"
        LAUNCH_DELAY_SECONDS="${FOLIO_UPDATE_LAUNCH_DELAY_SECONDS:-0.3}"
        FORCE_ELEVATION="${FOLIO_UPDATE_FORCE_ELEVATION:-0}"

        # --- Filesystem-only operations shared by the direct path and the elevated helper. ---
        # When replacing an existing .app bundle, swap only `Contents/` inside the existing
        # `.app` wrapper so its APFS inode stays unchanged and macOS Dock's pinned tile keeps
        # matching `/Applications/Folio.app` instead of spawning a second tile in recent-apps.
        # The previous bundle is retained as a backup until the new version is confirmed healthy.
        replace_direct() {
          if [ -d "$TARGET_APP/Contents" ] && [ -d "$NEW_APP/Contents" ]; then
            mv "$TARGET_APP/Contents" "$BACKUP_CONTENTS" || return 1
            if [ "${FOLIO_UPDATE_SIMULATE_SWAP_FAILURE:-}" = "second-move" ]; then
              # Test seam: emulate the second atomic move failing after the backup moved aside.
              if [ -e "$BACKUP_CONTENTS" ]; then
                mv "$BACKUP_CONTENTS" "$TARGET_APP/Contents" 2>/dev/null || true
              fi
              return 1
            fi
            if ! mv "$NEW_APP/Contents" "$TARGET_APP/Contents"; then
              if [ -e "$BACKUP_CONTENTS" ]; then
                mv "$BACKUP_CONTENTS" "$TARGET_APP/Contents" 2>/dev/null || true
              fi
              return 1
            fi
          else
            if [ -e "$TARGET_APP" ]; then
              mv "$TARGET_APP" "$BACKUP_APP" || return 1
            fi
            if [ "${FOLIO_UPDATE_SIMULATE_SWAP_FAILURE:-}" = "second-move" ]; then
              if [ -e "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
              fi
              return 1
            fi
            if ! mv "$NEW_APP" "$TARGET_APP"; then
              if [ -e "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
              fi
              return 1
            fi
          fi
          /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
          return 0
        }

        # Atomically restores the retained backup. On any restoration failure the freshly installed
        # contents are put back so the target bundle is never left without a Contents/ directory.
        rollback_direct() {
          if [ -e "$BACKUP_CONTENTS" ]; then
            if [ -e "$TARGET_APP/Contents" ]; then
              mv "$TARGET_APP/Contents" "$DISCARD_CONTENTS" || return 1
            fi
            if ! mv "$BACKUP_CONTENTS" "$TARGET_APP/Contents"; then
              if [ -e "$DISCARD_CONTENTS" ]; then
                mv "$DISCARD_CONTENTS" "$TARGET_APP/Contents" 2>/dev/null || true
              fi
              return 1
            fi
            rm -rf "$DISCARD_CONTENTS" 2>/dev/null || true
            /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
            return 0
          fi
          if [ -e "$BACKUP_APP" ]; then
            if [ -e "$TARGET_APP" ]; then
              mv "$TARGET_APP" "$DISCARD_APP" || return 1
            fi
            if ! mv "$BACKUP_APP" "$TARGET_APP"; then
              if [ -e "$DISCARD_APP" ]; then
                mv "$DISCARD_APP" "$TARGET_APP" 2>/dev/null || true
              fi
              return 1
            fi
            rm -rf "$DISCARD_APP" 2>/dev/null || true
            /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
            return 0
          fi
          return 1
        }

        cleanup_backup_direct() {
          rm -rf "$BACKUP_CONTENTS" "$BACKUP_APP" 2>/dev/null || true
          return 0
        }

        # Elevation helpers re-invoke this same script as root for exactly one filesystem-only
        # operation. This keeps the atomic swap / rollback logic in a single tested place.
        if [ "${1:-}" = "--privileged-op" ]; then
          case "${2:-}" in
            swap) replace_direct ;;
            rollback) rollback_direct ;;
            cleanup) cleanup_backup_direct ;;
            *) exit 1 ;;
          esac
          exit $?
        fi

        can_write_direct() {
          if [ "$FORCE_ELEVATION" = "1" ]; then
            return 1
          fi
          [ -w "$PARENT_DIR" ] || return 1
          [ ! -e "$TARGET_APP" ] && return 0
          [ -w "$TARGET_APP" ] || return 1
          [ ! -e "$TARGET_APP/Contents" ] || [ -w "$TARGET_APP/Contents" ]
        }

        run_privileged() {
          local op="$1"
          if can_write_direct; then
            case "$op" in
              swap) replace_direct ;;
              rollback) rollback_direct ;;
              cleanup) cleanup_backup_direct ;;
              *) return 1 ;;
            esac
            return $?
          fi
          # Native macOS administrator authorization dialog when replacing protected directories.
          "$OSASCRIPT_BIN" - "$SELF" "$op" <<'APPLESCRIPT'
        on run argv
          set scriptPath to item 1 of argv
          set op to item 2 of argv
          set cmd to "/bin/bash " & quoted form of scriptPath & " --privileged-op " & quoted form of op
          do shell script cmd with administrator privileges
        end run
        APPLESCRIPT
        }

        # 1. Wait for current Folio process to exit cleanly (up to 8s), then escalate to SIGTERM/SIGKILL
        #    so an old instance with an open modal sheet can never linger or leave duplicate Dock icons.
        wait_for_exit() {
          local loops="$1"
          for _ in $(seq 1 "$loops"); do
            if ! kill -0 "$TARGET_PID" 2>/dev/null; then
              return 0
            fi
            sleep 0.2
          done
          return 1
        }

        if ! wait_for_exit 40; then
          kill -TERM "$TARGET_PID" 2>/dev/null || true
          if ! wait_for_exit 15; then
            kill -KILL "$TARGET_PID" 2>/dev/null || true
            wait_for_exit 10 || true
          fi
        fi

        refresh_launch_services() {
          if [ -x "$LSREGISTER" ]; then
            "$LSREGISTER" -f "$TARGET_APP" >/dev/null 2>&1 || true
          fi
        }

        # 2. Atomic in-place replacement, retaining the previous bundle as a rollback backup.
        if ! run_privileged swap; then
          # Swap failure (second move, permission/elevation failure, …): restore the previous bundle
          # if a backup was left behind (replace_direct already rolls back its own second-move
          # failure; this covers interrupted elevated swaps), refresh LaunchServices and relaunch
          # the old app so the user is never left without a running Folio.
          if [ -e "$BACKUP_CONTENTS" ] || [ -e "$BACKUP_APP" ]; then
            run_privileged rollback || true
          fi
          refresh_launch_services
          "$OPEN_BIN" "$TARGET_APP" >/dev/null 2>&1 || true
          rm -rf "$STAGING_DIR" 2>/dev/null || true
          exit 1
        fi

        refresh_launch_services
        sleep "$LAUNCH_DELAY_SECONDS" 2>/dev/null || true

        # Literal process liveness check (no regex): `ps -axo pid=,command=` prints
        # "  <pid> <command>"; strip the PID and match the command with a quoted literal prefix.
        # `case` patterns treat the quoted prefix as literal characters, so `( ) + . [ ]` and
        # spaces in `$TARGET_APP` cannot be interpreted as pattern syntax.
        process_is_alive() {
          local line pid command
          while read -r pid line; do
            [ -z "${line:-}" ] && continue
            command="$line"
            case "$command" in
              "$TARGET_APP/Contents/MacOS/"*) return 0 ;;
            esac
          done < <("$PS_BIN" -axo pid=,command= 2>/dev/null)
          return 1
        }

        # 3. Launch the new version and confirm it is actually alive after a short settle window:
        #    `open` must exit 0 AND a process whose command line literally starts with the replaced
        #    app's `Contents/MacOS/` path must still be running. An app that crashes immediately is
        #    not healthy.
        launch_and_confirm_health() {
          if ! "$OPEN_BIN" "$TARGET_APP"; then
            return 1
          fi
          sleep "$HEALTH_SECONDS" 2>/dev/null || true
          process_is_alive
        }

        if launch_and_confirm_health; then
          # New version confirmed healthy: only now discard the old backup and staging directory.
          run_privileged cleanup || true
          rm -rf "$STAGING_DIR" 2>/dev/null || true
          exit 0
        fi

        # 4. New version failed to launch or crashed immediately: atomically restore the previous
        #    bundle and relaunch it. Exit 2 = rolled back; exit 3 = rollback could not be performed.
        if run_privileged rollback; then
          refresh_launch_services
          "$OPEN_BIN" "$TARGET_APP" >/dev/null 2>&1 || true
          rm -rf "$STAGING_DIR" 2>/dev/null || true
          exit 2
        fi

        rm -rf "$STAGING_DIR" 2>/dev/null || true
        exit 3
        """
    }

    private func launchDetachedReplacementScript(
        targetAppURL: URL,
        newAppURL: URL,
        stagingDir: URL
    ) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = stagingDir.appendingPathComponent("folio-apply-update.sh")

        let script = Self.buildReplacementScript(
            targetPID: pid,
            targetAppPath: targetAppURL.path,
            newAppPath: newAppURL.path,
            stagingDirPath: stagingDir.path
        )

        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            throw GitHubUpdateError.installScriptFailed(error.localizedDescription)
        }

        // Launch fully detached so terminating Folio never interrupts the updater script.
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "/usr/bin/nohup /bin/bash \"$1\" >/dev/null 2>&1 </dev/null &", "_", scriptURL.path]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice

        do {
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else {
                throw GitHubUpdateError.installScriptFailed("启动守护替换进程返回状态 \(launcher.terminationStatus)")
            }
        } catch {
            throw GitHubUpdateError.installScriptFailed(error.localizedDescription)
        }
    }

    // MARK: - Built-in Fallback Changelog

    private static let fallbackBundledChangelog = """
    # Folio v1.0.0 更新日志

    ## 核心亮点
    - **原生现代精修界面**：支持浅色 / 深色模式、标准 / 紧凑双密度，流畅呈现列表、图标网格与分栏三视图。
    - **Windows 风格多级树状列表与侧边栏目录树**：内置 1px 层级引导线、文件夹置顶与分组头。
    - **单 / 左右双栏与多标签工作区**：一键切换双栏（`⌘\\`）、路径面包屑与 `⌘L` 可编辑路径栏。
    - **高效文件操作闭环**：真正 `⌘X` 幽灵剪切、独立传输队列与冲突对比、可视化批量重命名及完整撤销栈。
    - **统一 VFS 虚拟文件系统**：支持 ZIP / TAR / 7z 压缩包直读及 SFTP / WebDAV / S3 / SMB 远程连接。
    - **内嵌双向同步 PTY 终端**：基于原生 `forkpty` 与 OSC 7，实现目录双向自动联动。
    - **内置 GitHub 自动更新与系统接管**：支持 `NSFileViewer` 一键切换、全局热键与安全原地升级重启。
    """
}
