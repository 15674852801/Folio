import Foundation
import AppKit
@preconcurrency import QuickLookThumbnailing
import FolioCore
import FolioDesignSystem

/// Cancellable handle returned by `ThumbnailCache` so scrolled-out cells immediately abort thumbnail work.
@MainActor
public final class ThumbnailRequestToken {
    private var request: QLThumbnailGenerator.Request?
    public private(set) var isCancelled = false

    internal init(request: QLThumbnailGenerator.Request? = nil) {
        self.request = request
    }

    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        if let req = request {
            QLThumbnailGenerator.shared.cancel(req)
            request = nil
        }
    }
}

/// Result delivered by `ThumbnailCache`.
public struct ThumbnailResult: Sendable {
    public let cgImage: CGImage?
    public let isRichThumbnail: Bool
}

/// High-performance memory-bounded `QLThumbnailGenerator` cache with instant cancellation on cell reuse.
@MainActor
public final class ThumbnailCache {
    public static let shared = ThumbnailCache()

    private final class CachedEntry: NSObject {
        let image: NSImage
        let isRichThumbnail: Bool

        init(image: NSImage, isRichThumbnail: Bool) {
            self.image = image
            self.isRichThumbnail = isRichThumbnail
        }
    }

    private let cache: NSCache<NSString, CachedEntry> = {
        let c = NSCache<NSString, CachedEntry>()
        c.totalCostLimit = 150 * 1024 * 1024 // 150 MB memory budget
        c.countLimit = 1200
        return c
    }()

    private init() {}

    /// Clears all cached thumbnails (for example after bulk external file modifications).
    public func clear() {
        cache.removeAllObjects()
    }

    /// Synchronously returns a cached thumbnail if present.
    public func cachedThumbnail(for item: FileItem, pixelSize: CGFloat) -> (image: NSImage, isRich: Bool)? {
        let key = cacheKeyString(for: item, pixelSize: quantize(pixelSize)) as NSString
        if let entry = cache.object(forKey: key) {
            return (entry.image, entry.isRichThumbnail)
        }
        return nil
    }

    /// Requests a crisp async thumbnail via `QLThumbnailGenerator` for local files,
    /// falling back gracefully to workspace / SF icons for folders and virtual VFS items.
    @discardableResult
    public func requestThumbnail(
        for item: FileItem,
        pointSize: CGFloat,
        scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0,
        completion: @escaping @MainActor (NSImage, Bool) -> Void
    ) -> ThumbnailRequestToken {
        let bucketSize = quantize(pointSize)
        let keyString = cacheKeyString(for: item, pixelSize: bucketSize)

        if let hit = cache.object(forKey: keyString as NSString) {
            completion(hit.image, hit.isRichThumbnail)
            return ThumbnailRequestToken()
        }

        // Folders, volumes, and virtual archive/remote items use instant crisp icons.
        guard !item.isDirectory,
              let localURL = item.uri.localFileURL,
              FileManager.default.fileExists(atPath: localURL.path) else {
            let icon = FolioIcons.nsIcon(for: item, size: bucketSize)
            completion(icon, false)
            return ThumbnailRequestToken()
        }

        let targetSize = CGSize(width: bucketSize, height: bucketSize)
        let request = QLThumbnailGenerator.Request(
            fileAt: localURL,
            size: targetSize,
            scale: max(1.0, scale),
            representationTypes: .thumbnail
        )
        request.iconMode = false

        let token = ThumbnailRequestToken(request: request)
        let cost = Int(bucketSize * bucketSize * scale * scale * 4)

        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self, weak token] representation, _ in
            let cgImg = representation?.cgImage
            let repType = representation?.type
            let isRich = (repType == .thumbnail || repType == .lowQualityThumbnail)

            Task { @MainActor [weak self, weak token] in
                guard let token, !token.isCancelled else { return }
                let nsKey = keyString as NSString
                if let cgImg {
                    let logicalSize = NSSize(
                        width: CGFloat(cgImg.width) / max(1.0, scale),
                        height: CGFloat(cgImg.height) / max(1.0, scale)
                    )
                    let img = NSImage(cgImage: cgImg, size: logicalSize)
                    self?.cache.setObject(CachedEntry(image: img, isRichThumbnail: isRich), forKey: nsKey, cost: cost)
                    completion(img, isRich)
                } else {
                    let fallback = FolioIcons.nsIcon(for: item, size: bucketSize)
                    self?.cache.setObject(CachedEntry(image: fallback, isRichThumbnail: false), forKey: nsKey, cost: cost / 4)
                    completion(fallback, false)
                }
            }
        }

        return token
    }

    private func quantize(_ size: CGFloat) -> CGFloat {
        // Quantize to 16pt buckets so dragging the live zoom slider gets high cache hit rates.
        let clamped = min(max(size, 32), 256)
        return (clamped / 16.0).rounded(.up) * 16.0
    }

    private func cacheKeyString(for item: FileItem, pixelSize: CGFloat) -> String {
        let mtime = Int64(item.modifiedAt?.timeIntervalSince1970 ?? 0)
        return "\(item.uri.rawValue)#\(Int(pixelSize))#\(mtime)"
    }
}
