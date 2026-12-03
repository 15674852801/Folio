import Foundation

/// Central Virtual File System router dispatching operations by `FileURI.scheme`.
public final class VFSRouter: @unchecked Sendable {
    public static let shared = VFSRouter(registerDefaults: true)

    private let lock = NSLock()
    private var providers: [FileScheme: any FileSystemProvider] = [:]

    public init(registerDefaults: Bool = true) {
        if registerDefaults {
            let local = LocalFileProvider()
            let archive = ArchiveFileProvider()
            let store = RemoteBookmarkStore.shared
            register(local)
            register(archive)
            register(RemoteFileProvider(scheme: .sftp, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .webdav, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .s3, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .smb, bookmarkStore: store))
        }
    }

    public func register(_ provider: any FileSystemProvider) {
        lock.withLock {
            providers[provider.scheme] = provider
        }
    }

    public func provider(for scheme: FileScheme) throws -> any FileSystemProvider {
        guard let provider = lock.withLock({ providers[scheme] }) else {
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
        return provider
    }

    public func provider(for uri: FileURI) throws -> any FileSystemProvider {
        try provider(for: uri.scheme)
    }

    public func capabilities(for uri: FileURI) -> ProviderCapabilities {
        (try? provider(for: uri).capabilities) ?? []
    }

    // MARK: - Unified Forwarding API

    public func listDirectory(at uri: FileURI, options: ListOptions = .default) -> AsyncThrowingStream<[FileItem], Error> {
        do {
            let p = try provider(for: uri)
            return p.listDirectory(at: uri, options: options)
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }
    }

    public func listAllItems(at uri: FileURI, options: ListOptions = .default) async throws -> [FileItem] {
        var collected: [FileItem] = []
        for try await batch in listDirectory(at: uri, options: options) {
            collected.append(contentsOf: batch)
        }
        return options.sort(collected)
    }

    public func metadata(for uri: FileURI) async throws -> FileItem {
        try await provider(for: uri).metadata(for: uri)
    }

    public func exists(at uri: FileURI) async -> Bool {
        guard let p = try? provider(for: uri) else { return false }
        return await p.exists(at: uri)
    }

    public func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        guard let p = try? provider(for: uri) else {
            return AsyncStream { $0.finish() }
        }
        return p.watchDirectory(at: uri)
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        try await provider(for: uri).openReadStream(at: uri)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64? = nil) async throws -> any FileWriteStream {
        try await provider(for: uri).openWriteStream(at: uri, expectedSize: expectedSize)
    }

    public func createDirectory(at uri: FileURI) async throws {
        try await provider(for: uri).createDirectory(at: uri)
    }

    public func createFile(at uri: FileURI, contents: Data = Data()) async throws {
        try await provider(for: uri).createFile(at: uri, contents: contents)
    }

    public func move(from source: FileURI, to destination: FileURI) async throws {
        if source.scheme == destination.scheme {
            try await provider(for: source).move(from: source, to: destination)
        } else {
            try await copy(from: source, to: destination)
            try await deletePermanently(itemAt: source)
        }
    }

    public func copy(from source: FileURI, to destination: FileURI) async throws {
        if source.scheme == destination.scheme {
            try await provider(for: source).copy(from: source, to: destination)
            return
        }
        let srcMeta = try await metadata(for: source)
        if srcMeta.isDirectory {
            try await createDirectory(at: destination)
            let children = try await listAllItems(at: source, options: ListOptions(includeHidden: true))
            for child in children {
                let childDest = destination.appendingPathComponent(child.name, isDirectory: child.isDirectory)
                try await copy(from: child.uri, to: childDest)
            }
        } else {
            let reader = try await openReadStream(at: source)
            let writer = try await openWriteStream(at: destination, expectedSize: reader.totalBytes ?? srcMeta.size)
            do {
                while true {
                    try Task.checkCancellation()
                    let chunk = try await reader.read(maxLength: 256 * 1024)
                    if chunk.isEmpty { break }
                    try await writer.write(chunk)
                }
                try await writer.close()
                try await reader.close()
            } catch {
                try? await reader.close()
                throw error
            }
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        try await provider(for: uri).trash(itemAt: uri)
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        try await provider(for: uri).deletePermanently(itemAt: uri)
    }

    public func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await provider(for: uri).materializeToLocalTemp(uri: uri)
    }

    /// Tears down network sessions, unmounts SMB shares, and clears temp caches for a remote bookmark.
    public func disconnectRemote(bookmark: RemoteBookmark) async {
        if let remoteProvider = (try? provider(for: bookmark.protocolType.fileScheme)) as? RemoteFileProvider {
            await remoteProvider.disconnect(bookmark: bookmark)
        }
    }

    /// Returns true if both URIs are local files residing on the same macOS volume (supports O(1) atomic rename).
    /// Falls back to POSIX `st_dev` comparison when `volumeIdentifierKey` is unavailable (e.g. FUSE / WebDAV mounts).
    public func isSameVolume(source: FileURI, destination: FileURI) -> Bool {
        guard let srcURL = source.localFileURL, let dstURL = destination.localFileURL else {
            return false
        }
        let dstParent = dstURL.deletingLastPathComponent()
        if let srcVol = try? srcURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject,
           let dstVol = try? dstParent.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject {
            return srcVol.isEqual(dstVol)
        }
        var srcStat = stat()
        var dstStat = stat()
        if Darwin.lstat(srcURL.path, &srcStat) == 0 &&
           Darwin.lstat(dstParent.resolvingSymlinksInPath().path, &dstStat) == 0 {
            return srcStat.st_dev == dstStat.st_dev
        }
        return false
    }
}
