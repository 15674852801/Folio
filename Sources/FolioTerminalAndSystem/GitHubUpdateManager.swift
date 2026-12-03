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
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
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

    /// Selects the highest-priority downloadable macOS package for automatic installation:
    /// 1. `.zip` matching `architecture` (`arm64` / `x86_64`)
    /// 2. `.zip` containing `universal`
    /// 3. Any `.zip`
    /// 4. `.dmg` matching `architecture`
    /// 5. `.dmg` containing `universal`
    /// 6. Any `.dmg`
    public func selectPreferredUpdateAsset(
        architecture: String = Self.currentArchitecture
    ) -> GitHubReleaseAsset? {
        let candidates = installableAssets
        let zips = candidates.filter { $0.name.lowercased().hasSuffix(".zip") }
        let dmgs = candidates.filter { $0.name.lowercased().hasSuffix(".dmg") }

        let targetArch = architecture.lowercased()

        if let match = zips.first(where: { Self.matchesArchitecture($0.name, architecture: targetArch) }) {
            return match
        }
        if let match = zips.first(where: { $0.name.lowercased().contains("universal") }) {
            return match
        }
        if let match = zips.first {
            return match
        }
        if let match = dmgs.first(where: { Self.matchesArchitecture($0.name, architecture: targetArch) }) {
            return match
        }
        if let match = dmgs.first(where: { $0.name.lowercased().contains("universal") }) {
            return match
        }
        return dmgs.first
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
    public var preferredDMGAsset: GitHubReleaseAsset? {
        let dmgs = installableAssets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let arch = Self.currentArchitecture.lowercased()
        if let match = dmgs.first(where: { Self.matchesArchitecture($0.name, architecture: arch) }) {
            return match
        }
        if let match = dmgs.first(where: { $0.name.lowercased().contains("universal") }) {
            return match
        }
        return dmgs.first
    }

    private var installableAssets: [GitHubReleaseAsset] {
        let excludedSuffixes = [".txt", ".sha256", ".sig", ".blockmap"]
        return assets.filter { asset in
            let lower = asset.name.lowercased()
            return !excludedSuffixes.contains(where: { lower.hasSuffix($0) })
        }
    }

    private static func matchesArchitecture(_ filename: String, architecture: String) -> Bool {
        let lower = filename.lowercased()
        if lower.contains(architecture) {
            return true
        }
        if architecture == "arm64" {
            return lower.contains("aarch64")
        }
        if architecture == "x86_64" {
            return lower.contains("x86-64") || lower.contains("amd64") || lower.contains("x64")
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

// MARK: - Non-Isolated Streaming Download Coordinator

private final class ActiveDownloadController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
    private static let expectedBundleIdentifier = SystemIntegrationManager.folioBundleIdentifier
    private static let automaticCheckInterval: TimeInterval = 24 * 60 * 60

    public let repositorySlug: String
    public let releasesPageURL: URL
    public let currentVersionString: String
    public let currentVersion: SemanticVersion
    public let currentBuildNumber: String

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
    private var activeDownloadController: ActiveDownloadController?
    private var isDownloadCancelled = false

    public init(
        bundle: Bundle = .main,
        userDefaults: UserDefaults = .standard,
        urlSession: URLSession? = nil
    ) {
        self.bundle = bundle
        self.defaults = userDefaults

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
    /// is published, extracts & validates `Folio.app`, and performs an atomic in-place swap & relaunch.
    public func downloadAndInstallUpdate(_ release: GitHubReleaseInfo) async {
        guard !state.isBusy else { return }

        guard let asset = release.selectPreferredUpdateAsset() else {
            state = .failed(
                message: "该版本未提供兼容当前架构（\(GitHubReleaseInfo.currentArchitecture)）的安装包，请前往 Releases 页面手动下载。",
                canOpenReleasePage: true
            )
            return
        }

        isDownloadCancelled = false
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioUpdate-\(UUID().uuidString)", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            state = .failed(message: "无法创建临时更新目录：\(error.localizedDescription)", canOpenReleasePage: true)
            return
        }

        let downloadedFileURL = stagingDir.appendingPathComponent(asset.name)
        var preserveStagingDirectory = false
        defer {
            activeDownloadController = nil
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

        let controller = ActiveDownloadController(
            destinationURL: downloadedFileURL,
            expectedSize: asset.size,
            onProgress: { [weak self] progress, received, total, rate in
                Task { @MainActor [weak self] in
                    guard let self, !self.isDownloadCancelled else { return }
                    self.state = .downloading(
                        release: release,
                        progress: progress,
                        receivedBytes: received,
                        totalBytes: total,
                        bytesPerSecond: rate
                    )
                }
            }
        )
        activeDownloadController = controller

        do {
            _ = try await controller.download(from: asset.browserDownloadURL, userAgent: userAgentHeader)
        } catch {
            if isDownloadCancelled || (error as? URLError)?.code == .cancelled {
                state = .updateAvailable(release)
                return
            }
            state = .failed(message: localizedNetworkError(error), canOpenReleasePage: true)
            return
        }

        activeDownloadController = nil
        if isDownloadCancelled {
            state = .updateAvailable(release)
            return
        }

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
                state = .failed(message: localizedNetworkError(error), canOpenReleasePage: true)
                return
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
            state = .failed(message: error.localizedDescription, canOpenReleasePage: true)
            return
        }

        // 4. Install in-place (or reveal extracted .app in development/non-bundle runs)
        state = .installing(release: release)

        let currentBundleURL = bundle.bundleURL
        let runningFromAppBundle = currentBundleURL.pathExtension.lowercased() == "app"
            && FileManager.default.fileExists(
                atPath: currentBundleURL.appendingPathComponent("Contents/Info.plist").path
            )

        guard runningFromAppBundle else {
            preserveStagingDirectory = true
            NSWorkspace.shared.activateFileViewerSelecting([extractedAppURL])
            state = .failed(
                message: "当前处于开发调试模式（非 .app 应用包），已将校验通过的 \(extractedAppURL.lastPathComponent) 解压并为您定位，请手动运行或替换正式应用。",
                canOpenReleasePage: false
            )
            return
        }

        do {
            try launchDetachedReplacementScript(
                targetAppURL: currentBundleURL,
                newAppURL: extractedAppURL,
                stagingDir: stagingDir
            )
            preserveStagingDirectory = true
        } catch {
            state = .failed(message: error.localizedDescription, canOpenReleasePage: true)
            return
        }

        // Record pre-update version & Full Disk Access state so the relaunched version
        // can proactively guide the user if macOS invalidates ad-hoc TCC permissions.
        let hadFullDiskAccess = SystemIntegrationManager.shared.refreshFullDiskAccessStatus().isGranted
            || defaults.bool(forKey: "folio.fda.wasPreviouslyGranted")
        SystemIntegrationManager.recordPendingInAppUpdate(
            fromVersion: currentVersionString,
            targetVersion: release.version.description,
            hadFullDiskAccess: hadFullDiskAccess,
            in: defaults
        )

        // Give the detached bash helper a brief moment to initialize, then cleanly dismiss
        // any attached modal sheets (UpdateSheet) and terminate Folio so the updater swaps cleanly.
        try? await Task.sleep(for: .milliseconds(120))
        SystemIntegrationManager.terminateApplicationForRelaunch(userDefaults: defaults)
    }

    public func cancelDownload() {
        isDownloadCancelled = true
        activeDownloadController?.cancel()
        activeDownloadController = nil
        if case .downloading(let release, _, _, _, _) = state {
            state = .updateAvailable(release)
        }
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

    private func extractAndValidateApp(
        archiveURL: URL,
        assetName: String,
        stagingDir: URL
    ) async throws -> URL {
        let expectedBundleID = Self.expectedBundleIdentifier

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

            return appURL
        }.value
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

    internal static func buildReplacementScript(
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
        PARENT_DIR="$(dirname "$TARGET_APP")"
        BACKUP_APP="${TARGET_APP}.folio-backup-$$"
        BACKUP_CONTENTS="${TARGET_APP}.folio-contents-backup-$$"
        LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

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

        # 2. Atomic in-place replacement with automatic backup & rollback.
        #    When replacing an existing .app bundle, swap only `Contents/` inside the existing
        #    `.app` wrapper so its APFS inode stays unchanged and macOS Dock's pinned tile keeps
        #    matching `/Applications/Folio.app` instead of spawning a second tile in recent-apps.
        replace_direct() {
          if [ -d "$TARGET_APP/Contents" ] && [ -d "$NEW_APP/Contents" ]; then
            mv "$TARGET_APP/Contents" "$BACKUP_CONTENTS" || return 1
            if ! mv "$NEW_APP/Contents" "$TARGET_APP/Contents"; then
              if [ -e "$BACKUP_CONTENTS" ]; then
                mv "$BACKUP_CONTENTS" "$TARGET_APP/Contents" 2>/dev/null || true
              fi
              return 1
            fi
            rm -rf "$BACKUP_CONTENTS" 2>/dev/null || true
          else
            if [ -e "$TARGET_APP" ]; then
              mv "$TARGET_APP" "$BACKUP_APP" || return 1
            fi
            if ! mv "$NEW_APP" "$TARGET_APP"; then
              if [ -e "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
              fi
              return 1
            fi
            rm -rf "$BACKUP_APP" 2>/dev/null || true
          fi
          /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
          return 0
        }

        if [ -w "$PARENT_DIR" ] && { [ ! -e "$TARGET_APP" ] || { [ -w "$TARGET_APP" ] && { [ ! -e "$TARGET_APP/Contents" ] || [ -w "$TARGET_APP/Contents" ]; }; }; }; then
          replace_direct
          STATUS=$?
        else
          # Elevate via native macOS administrator authorization dialog when replacing protected directories (e.g. /Applications)
          /usr/bin/osascript - "$TARGET_APP" "$NEW_APP" "$BACKUP_APP" "$BACKUP_CONTENTS" <<'APPLESCRIPT'
        on run argv
          set targetApp to quoted form of item 1 of argv
          set newApp to quoted form of item 2 of argv
          set backupApp to quoted form of item 3 of argv
          set backupContents to quoted form of item 4 of argv
          set targetContents to quoted form of ((item 1 of argv) & "/Contents")
          set newContents to quoted form of ((item 2 of argv) & "/Contents")
          set cmd to "if [ -d " & targetContents & " ] && [ -d " & newContents & " ]; then /bin/mv " & targetContents & " " & backupContents & " && if ! /bin/mv " & newContents & " " & targetContents & "; then [ -e " & backupContents & " ] && /bin/mv " & backupContents & " " & targetContents & "; exit 1; fi && /bin/rm -rf " & backupContents & "; else if [ -e " & targetApp & " ]; then /bin/mv " & targetApp & " " & backupApp & "; fi && if ! /bin/mv " & newApp & " " & targetApp & "; then [ -e " & backupApp & " ] && /bin/mv " & backupApp & " " & targetApp & "; exit 1; fi && /bin/rm -rf " & backupApp & "; fi && (/usr/bin/touch " & targetApp & " || true) && (/usr/bin/xattr -dr com.apple.quarantine " & targetApp & " || true)"
          do shell script cmd with administrator privileges
        end run
        APPLESCRIPT
          STATUS=$?
        fi

        # 3. Refresh LaunchServices metadata, relaunch Folio as a single instance, and clean staging
        if [ "$STATUS" -eq 0 ]; then
          if [ -x "$LSREGISTER" ]; then
            "$LSREGISTER" -f "$TARGET_APP" >/dev/null 2>&1 || true
          fi
          sleep 0.3
          /usr/bin/open "$TARGET_APP"
        fi
        rm -rf "$STAGING_DIR" 2>/dev/null || true
        exit "$STATUS"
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
