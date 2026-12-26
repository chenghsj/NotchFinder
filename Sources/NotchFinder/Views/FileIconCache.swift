import AVFoundation
import AppKit
import CoreImage
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import os

private struct SendableThumbnailRequest: @unchecked Sendable {
    let value: QLThumbnailGenerator.Request
}

private struct SendableThumbnailRepresentation: @unchecked Sendable {
    let value: QLThumbnailRepresentation
}

private struct ThumbnailWaitState: @unchecked Sendable {
    var finished = false
    var result: SendableThumbnailRepresentation?
    var continuation: CheckedContinuation<SendableThumbnailRepresentation?, Never>?
}

@MainActor
enum FileIconCache {
    private final class PathEntry {
        let color: FinderTagColor?
        let image: NSImage

        init(color: FinderTagColor?, image: NSImage) {
            self.color = color
            self.image = image
        }
    }

    /// Rendered bitmaps, which are slow to produce and hold their full size in memory.
    private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 512
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// System icons advertise every size up to 1024 pixels but only render the ones drawn. Counting
    /// their largest size as memory would leave room for three icons and push out every thumbnail.
    private static let systemIcons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 512
        return cache
    }()

    private static let latestByPath: NSCache<NSString, PathEntry> = {
        let cache = NSCache<NSString, PathEntry>()
        cache.countLimit = 512
        return cache
    }()

    private static let fallbackTintedFolders: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 16
        return cache
    }()

    private static let ciContext = CIContext()
    private static let mediaThumbnailSide: CGFloat = 128
    private static let quickLookTimeout: Duration = .seconds(2)

    private static func imageCost(_ image: NSImage) -> Int {
        let maxRepBytes = image.representations.map { max(0, $0.pixelsWide) * max(0, $0.pixelsHigh) * 4 }.max() ?? 0
        if maxRepBytes > 0 { return maxRepBytes }
        let fallback = Int(ceil(max(1, image.size.width) * max(1, image.size.height))) * 4
        return max(1, fallback)
    }

    // A failed thumbnail falls back to a system icon, so the image decides where it belongs.
    private static func store(_ image: NSImage, forKey key: NSString) {
        if image.representations.count > 1 {
            systemIcons.setObject(image, forKey: key)
        } else {
            thumbnails.setObject(image, forKey: key, cost: imageCost(image))
        }
    }

    private static func cachedImage(forKey key: NSString) -> NSImage? {
        thumbnails.object(forKey: key) ?? systemIcons.object(forKey: key)
    }

    private static func storeLoadedImage(_ image: NSImage, for entry: FileEntry, key: NSString, folderColor: FinderTagColor?) {
        guard !Task.isCancelled else { return }
        store(image, forKey: key)
        latestByPath.setObject(PathEntry(color: folderColor, image: image), forKey: entry.url.path as NSString)
    }

    static func cacheKey(for entry: FileEntry) -> NSString {
        let modified = entry.modified.timeIntervalSinceReferenceDate.bitPattern
        let folderColor = entry.folderTagColor?.rawValue ?? 0
        return "\(entry.url.path)\0\(entry.isFolder ? 1 : 0)\0\(entry.isSymbolicLink ? 1 : 0)\0\(entry.fileSize)\0\(modified)\0\(folderColor)" as NSString
    }

    static func cachedImage(for entry: FileEntry) -> NSImage? {
        cachedImage(forKey: cacheKey(for: entry))
    }

    static func image(for entry: FileEntry, iconProvider: (String) -> NSImage = NSWorkspace.shared.icon(forFile:)) -> NSImage {
        let key = cacheKey(for: entry)
        if let existing = cachedImage(forKey: key) { return existing }
        let base = iconProvider(entry.url.path)
        let resolved = if let color = entry.folderTagColor {
            tintedFolderIcon(base, color: color)
        } else {
            base
        }
        store(resolved, forKey: key)
        latestByPath.setObject(PathEntry(color: entry.folderTagColor, image: resolved), forKey: entry.url.path as NSString)
        return resolved
    }

    static func synchronousIcon(for entry: FileEntry) -> NSImage {
        if let cached = cachedImage(for: entry) { return cached }
        let base = NSWorkspace.shared.icon(forFile: entry.url.path)
        guard let color = entry.folderTagColor else { return base }
        if color == .blue { return base }
        if let generic = fallbackTintedFolders.object(forKey: NSNumber(value: color.rawValue)) {
            return generic
        }
        let tinted = tintedFolderIcon(NSWorkspace.shared.icon(for: .folder), color: color)
        fallbackTintedFolders.setObject(tinted, forKey: NSNumber(value: color.rawValue))
        return tinted
    }

    static func synchronousIcon(for url: URL, color: FinderTagColor? = nil,
                                fallbackColors: [String: FinderTagColor] = [:]) -> NSImage {
        let resolvedColor = color ?? FinderTags.folderColor(for: url, fallbackColors: fallbackColors)
        let pathKey = url.path as NSString
        if let existing = latestByPath.object(forKey: pathKey), existing.color == resolvedColor {
            return existing.image
        }
        let base = NSWorkspace.shared.icon(forFile: url.path)
        guard let resolvedColor else { return base }
        return tintedFolderIcon(base, color: resolvedColor)
    }

    static func loadIcon(for entry: FileEntry, scale: CGFloat) async -> NSImage {
        let key = cacheKey(for: entry)
        if let existing = cachedImage(forKey: key) { return existing }
        if let tagColor = entry.folderTagColor {
            let loaded = await loadColoredFolderIcon(at: entry.url, color: tagColor, scale: scale)
            storeLoadedImage(loaded, for: entry, key: key, folderColor: tagColor)
            return loaded
        }
        if let mediaKind = entry.mediaThumbnailKind {
            let loaded = await loadMediaThumbnail(at: entry.url, kind: mediaKind, scale: scale)
            storeLoadedImage(loaded, for: entry, key: key, folderColor: nil)
            return loaded
        }
        return image(for: entry)
    }

    static func loadIcon(forURL url: URL, fallbackColors: [String: FinderTagColor] = [:], scale: CGFloat) async -> NSImage {
        let (isFolder, color) = await Task.detached(priority: .userInitiated) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let folder = values?.isDirectory == true && values?.isPackage != true
            return (folder, folder ? FinderTags.folderColor(for: url, fallbackColors: fallbackColors) : nil)
        }.value
        if let tagColor = color {
            let loaded = await loadColoredFolderIcon(at: url, color: tagColor, scale: scale)
            if !Task.isCancelled {
                latestByPath.setObject(PathEntry(color: tagColor, image: loaded), forKey: url.path as NSString)
            }
            return loaded
        }
        if !isFolder, let mediaKind = FileEntry.mediaThumbnailKind(for: url, isFolder: false) {
            let loaded = await loadMediaThumbnail(at: url, kind: mediaKind, scale: scale)
            if !Task.isCancelled {
                latestByPath.setObject(PathEntry(color: nil, image: loaded), forKey: url.path as NSString)
            }
            return loaded
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        latestByPath.setObject(PathEntry(color: nil, image: icon), forKey: url.path as NSString)
        return icon
    }

    private nonisolated static func startQuickLookRequest(
        _ request: SendableThumbnailRequest,
        completion: @escaping @Sendable (SendableThumbnailRepresentation?) -> Void
    ) {
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request.value) { representation, _ in
            completion(representation.map(SendableThumbnailRepresentation.init))
        }
    }

    private static func generateQuickLookRepresentation(
        for request: QLThumbnailGenerator.Request,
        timeout: Duration = quickLookTimeout
    ) async -> QLThumbnailRepresentation? {
        guard !Task.isCancelled else { return nil }
        let boxed = SendableThumbnailRequest(value: request)
        let state = OSAllocatedUnfairLock(initialState: ThumbnailWaitState())
        let resolve: @Sendable (SendableThumbnailRepresentation?) -> Void = { value in
            let continuation: CheckedContinuation<SendableThumbnailRepresentation?, Never>? = state.withLock { current in
                guard !current.finished else { return nil }
                current.finished = true
                current.result = value
                let pending = current.continuation
                current.continuation = nil
                return pending
            }
            continuation?.resume(returning: value)
        }

        startQuickLookRequest(boxed, completion: resolve)
        let timeoutTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            QLThumbnailGenerator.shared.cancel(boxed.value)
            resolve(nil)
        }
        defer { timeoutTask.cancel() }

        let boxedResult: SendableThumbnailRepresentation? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (Bool, SendableThumbnailRepresentation?) = state.withLock { current in
                    if current.finished { return (true, current.result) }
                    current.continuation = continuation
                    return (false, nil)
                }
                if immediate.0 {
                    continuation.resume(returning: immediate.1)
                }
            }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(boxed.value)
            resolve(nil)
        }
        guard !Task.isCancelled else { return nil }
        return boxedResult?.value
    }

    static func quickLookThumbnail(at url: URL, side: CGFloat, scale: CGFloat, iconMode: Bool) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: side, height: side),
            scale: max(2, scale),
            representationTypes: .thumbnail
        )
        request.iconMode = iconMode
        guard let representation = await generateQuickLookRepresentation(for: request),
              representation.type == .thumbnail else { return nil }
        return representation.nsImage
    }

    private static func loadMediaThumbnail(at url: URL, kind: FileEntry.MediaThumbnailKind, scale: CGFloat) async -> NSImage {
        let effectiveScale = max(2, scale)
        if let quickLook = await quickLookThumbnail(at: url, side: mediaThumbnailSide, scale: effectiveScale, iconMode: true) {
            return quickLook
        }
        if Task.isCancelled {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        let maxPixelSide = Int((mediaThumbnailSide * effectiveScale).rounded())
        let fallbackCGImage: CGImage? = await Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return nil }
            switch kind {
            case .image:
                return decodeImageThumbnail(at: url, maxPixelSide: maxPixelSide)
            case .video:
                return await decodeVideoThumbnail(at: url, maxPixelSide: maxPixelSide)
            }
        }.value
        if let fallbackCGImage, !Task.isCancelled {
            let size = NSSize(
                width: CGFloat(fallbackCGImage.width) / effectiveScale,
                height: CGFloat(fallbackCGImage.height) / effectiveScale
            )
            return NSImage(cgImage: fallbackCGImage, size: size)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    private nonisolated static func decodeImageThumbnail(at url: URL, maxPixelSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSide
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func decodeVideoThumbnail(at url: URL, maxPixelSide: Int) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            return nil
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSide, height: maxPixelSide)

        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite && seconds > 0.05 {
                let sampleTime = CMTime(seconds: min(0.5, seconds * 0.1), preferredTimescale: 600)
                if let result = try? await generator.image(at: sampleTime) {
                    return result.image
                }
            }
        }
        return (try? await generator.image(at: .zero))?.image
    }

    private static func loadColoredFolderIcon(at url: URL, color: FinderTagColor, scale: CGFloat) async -> NSImage {
        let diskColor = await Task.detached(priority: .userInitiated) { FinderTags.folderColor(for: url) }.value
        if diskColor == color {
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: CGSize(width: 128, height: 128),
                scale: max(2, scale),
                representationTypes: .icon
            )
            if let representation = await generateQuickLookRepresentation(for: request) {
                return representation.nsImage
            }
        }
        return tintedFolderIcon(NSWorkspace.shared.icon(forFile: url.path), color: color)
    }

    static func tintedFolderIcon(_ base: NSImage, color: FinderTagColor) -> NSImage {
        guard color != .none, color != .blue else { return base }
        let pixelSide = 256
        var targetRect = NSRect(x: 0, y: 0, width: pixelSide, height: pixelSide)
        guard let cgSource = base.cgImage(forProposedRect: &targetRect, context: nil, hints: nil) else {
            return base
        }
        let input = CIImage(cgImage: cgSource)
        let output: CIImage?
        if color == .gray {
            let controls = CIFilter(name: "CIColorControls")
            controls?.setValue(input, forKey: kCIInputImageKey)
            controls?.setValue(0.04, forKey: kCIInputSaturationKey)
            controls?.setValue(0.01, forKey: kCIInputBrightnessKey)
            output = controls?.outputImage
        } else {
            // Shift from macOS's base folder cyan-blue (~202°) to the target Finder tag hue.
            let baseHueDegrees = 202.0
            let targetHueDegrees: Double = switch color {
            case .red: 2
            case .orange: 28
            case .yellow: 48
            case .green: 132
            case .purple: 286
            case .blue, .gray, .none: baseHueDegrees
            }
            let radians = (targetHueDegrees - baseHueDegrees) * .pi / 180.0
            let hue = CIFilter(name: "CIHueAdjust")
            hue?.setValue(input, forKey: kCIInputImageKey)
            hue?.setValue(radians, forKey: kCIInputAngleKey)
            output = hue?.outputImage
        }
        guard let output,
              let cgResult = ciContext.createCGImage(output, from: input.extent) else {
            return base
        }
        return NSImage(cgImage: cgResult, size: base.size)
    }
}

struct BrowserFileIcon: View {
    let entry: FileEntry
    let side: CGFloat
    let loadsFileIcon: Bool
    var thumbnail: NSImage? = nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.quickLookSources) private var quickLookSources
    @State private var loadedIcon: (key: NSString, image: NSImage)?

    var body: some View {
        let key = loadsFileIcon ? FileIconCache.cacheKey(for: entry) : nil
        let cached = loadsFileIcon
            ? (FileIconCache.cachedImage(for: entry) ?? (loadedIcon?.key == key ? loadedIcon?.image : nil))
            : nil
        Group {
            if let image = thumbnail ?? cached {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if loadsFileIcon && (entry.folderTagColor != nil || entry.supportsMediaThumbnail) {
                Image(nsImage: FileIconCache.synchronousIcon(for: entry))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: entry.isFolder ? "folder.fill" : "doc")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(entry.isFolder ? (entry.folderTagColor?.swiftUIColor ?? Color.accentColor) : .secondary)
            }
        }
        .frame(width: side, height: side)
        .background {
            if let quickLookSources {
                QuickLookSource(url: entry.url, sources: quickLookSources)
                    .frame(width: side, height: side)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityHidden(true)
        .task(id: key) {
            guard let key, FileIconCache.cachedImage(for: entry) == nil else { return }
            let image = await FileIconCache.loadIcon(for: entry, scale: displayScale)
            guard !Task.isCancelled else { return }
            loadedIcon = (key, image)
        }
    }
}
