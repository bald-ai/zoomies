import AppKit

/// Manages interactions with the NSPasteboard and on-disk clipboard cache.
///
/// Responsibilities:
/// - Copy images to the pasteboard for editor actions.
/// - Copy files to the pasteboard for rename/note/editor flows.
/// - For "Copy+Delete", cache a copy of the file under
///   `~/Library/Caches/zoomies/clipboard` so paste still works after
///   the original file is removed.
final class ClipboardService {
    typealias PasteboardWriter = (_ objects: [any NSPasteboardWriting]) -> Bool

    static let defaultMaxCachedFileCount = 10
    static let defaultMaxCachedBytes: UInt64 = 200 * 1024 * 1024

    private static let knownNonImageExtensions: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "m4a", "mp3", "wav"
    ]

    private let cacheDirectory: URL
    private let fileManager: FileManager
    private let pasteboardWriter: PasteboardWriter
    private let tiffWriter: (Data) -> Void
    private let customPasteboardChangeCount: (() -> Int)?
    private let usesRealPasteboard: Bool
    private var mockPasteboardChangeCount = 0
    private let maxCachedFileCount: Int
    private let maxCachedBytes: UInt64

    /// Current change counter of the target pasteboard. Callers use this to
    /// detect when another app or user action replaced clipboard contents
    /// between a Copy+Delete attempt and a retry.
    var pasteboardChangeCount: Int {
        if let customPasteboardChangeCount {
            return customPasteboardChangeCount()
        }
        if usesRealPasteboard {
            return NSPasteboard.general.changeCount
        }
        return mockPasteboardChangeCount
    }

    init(fileManager: FileManager = .default,
         cacheDirectory: URL? = nil,
         pasteboardWriter: PasteboardWriter? = nil,
         pasteboardChangeCount: (() -> Int)? = nil,
         tiffWriter: @escaping (Data) -> Void = ClipboardService.writeTIFFToGeneralPasteboard,
         maxCachedFileCount: Int = ClipboardService.defaultMaxCachedFileCount,
         maxCachedBytes: UInt64 = ClipboardService.defaultMaxCachedBytes) {
        self.fileManager = fileManager
        self.usesRealPasteboard = pasteboardWriter == nil
        self.pasteboardWriter = pasteboardWriter ?? ClipboardService.writeToGeneralPasteboard
        self.customPasteboardChangeCount = pasteboardChangeCount
        self.tiffWriter = tiffWriter
        self.maxCachedFileCount = max(1, maxCachedFileCount)
        self.maxCachedBytes = maxCachedBytes

        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let base = fileManager.homeDirectoryForCurrentUser
            self.cacheDirectory = base
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
                .appendingPathComponent("zoomies", isDirectory: true)
                .appendingPathComponent("clipboard", isDirectory: true)
        }

        // Best-effort directory creation.
        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }
    
    /// Removes all cached files under `~/Library/Caches/zoomies/clipboard`.
    /// This keeps paste behavior correct while preventing unbounded growth during frequent use.
    func purgeAllCachedFiles() {
        DirectoryPurgeLogic.purgeContents(of: cacheDirectory, fileManager: fileManager)
    }

    /// Places an image on the general pasteboard. Used by the editor's Copy
    /// action where only image data (not a file URL) is required.
    func writeImage(_ image: NSImage) {
        if writeObjectsToPasteboard([image]) {
            return
        }

        // Fallback for targets that expect explicit TIFF data.
        if let tiffData = image.tiffRepresentation {
            tiffWriter(tiffData)
            if !usesRealPasteboard && customPasteboardChangeCount == nil {
                mockPasteboardChangeCount += 1
            }
        }
    }

    /// Copies a file into the clipboard cache directory without touching the
    /// pasteboard. Safe to invoke on a background queue.
    func cacheFileForClipboard(at url: URL) -> URL? {
        do {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let cachedURL = uniqueCachedURL(for: url.lastPathComponent)
            // Best-effort replacement to avoid fileExists/remove TOCTOU windows.
            try? fileManager.removeItem(at: cachedURL)
            try fileManager.copyItem(at: url, to: cachedURL)
            pruneCacheIfNeeded(keeping: cachedURL)
            return cachedURL
        } catch {
            return nil
        }
    }

    /// Writes PNG bytes into the clipboard cache directory without touching the
    /// pasteboard. Safe to invoke on a background queue.
    func cachePNGDataForClipboard(_ data: Data, fileName: String) -> URL? {
        let pngFileName = (fileName as NSString).deletingPathExtension + ".png"
        let cachedURL = uniqueCachedURL(for: pngFileName)
        do {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: cachedURL, options: .atomic)
            pruneCacheIfNeeded(keeping: cachedURL)
            return cachedURL
        } catch {
            return nil
        }
    }

    /// Publishes an existing file URL (and optional image) to the pasteboard.
    /// Must be called on the main thread when using the real general pasteboard.
    @discardableResult
    func publishFileURL(_ sourceURL: URL, preloadedImage: NSImage? = nil) -> URL? {
        if let preloadedImage {
            return writeObjectsToPasteboard([sourceURL as NSURL, preloadedImage]) ? sourceURL : nil
        }

        if Self.isKnownNonImageExtension(sourceURL.pathExtension) {
            return writeObjectsToPasteboard([sourceURL as NSURL]) ? sourceURL : nil
        }

        guard let image = NSImage(contentsOf: sourceURL) else {
            // Even if we can't build an NSImage, still publish the file URL so
            // Finder-style pastes work.
            return writeObjectsToPasteboard([sourceURL as NSURL]) ? sourceURL : nil
        }

        return writeObjectsToPasteboard([sourceURL as NSURL, image]) ? sourceURL : nil
    }

    /// Copies a file to the pasteboard.
    ///
    /// - Parameters:
    ///   - url: The source file URL.
    ///   - useCache: When true, the method copies the file into the
    ///     clipboard cache directory and publishes that cached URL on the
    ///     pasteboard. This is used for "Copy+Delete" so that paste continues
    ///     to work after the original file is deleted.
    ///   - preloadedImage: When non-nil, publishes this already-in-memory image
    ///     alongside the URL instead of re-reading and decoding the file from disk.
    /// - Returns: The published file URL when cache (if requested) and pasteboard
    ///   publication both succeeded; otherwise `nil`. Copy+Delete must not delete
    ///   the source on `nil`.
    @discardableResult
    func copyFile(at url: URL, useCache: Bool, preloadedImage: NSImage? = nil) -> URL? {
        let sourceURL: URL

        if useCache {
            guard let cachedURL = cacheFileForClipboard(at: url) else {
                return nil
            }
            sourceURL = cachedURL
        } else {
            sourceURL = url
        }

        return publishFileURL(sourceURL, preloadedImage: preloadedImage)
    }

    /// Writes an in-memory image to the clipboard cache as a file and publishes
    /// the cached file URL on the pasteboard. Used for "Copy+Delete" from the
    /// editor where the edited image was never saved to disk.
    ///
    /// - Returns: The cached file URL when the cache file was written and the
    ///   pasteboard accepted it; otherwise `nil`. Callers must keep the source
    ///   file if this returns `nil`.
    @discardableResult
    func copyImageAsFile(_ image: NSImage, fileName: String) -> URL? {
        guard let data = ImageEncoding.pngData(from: image),
              let cachedURL = cachePNGDataForClipboard(data, fileName: fileName) else {
            return nil
        }

        return writeObjectsToPasteboard([cachedURL as NSURL, image]) ? cachedURL : nil
    }

    // MARK: - Helpers

    private func writeObjectsToPasteboard(_ objects: [any NSPasteboardWriting]) -> Bool {
        let ok = pasteboardWriter(objects)
        if ok && !usesRealPasteboard && customPasteboardChangeCount == nil {
            mockPasteboardChangeCount += 1
        }
        return ok
    }

    private static func isKnownNonImageExtension(_ ext: String) -> Bool {
        guard !ext.isEmpty else { return false }
        return knownNonImageExtensions.contains(ext.lowercased())
    }

    /// Evicts oldest cached entries once count or total size exceeds the rolling
    /// cap, while never deleting the entry that was just written.
    private func pruneCacheIfNeeded(keeping protectedURL: URL) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(at: cacheDirectory,
                                                              includingPropertiesForKeys: Array(keys),
                                                              options: [.skipsHiddenFiles]) else {
            return
        }

        let protectedPath = protectedURL.standardizedFileURL.path
        struct Entry {
            let url: URL
            let isProtected: Bool
            let size: UInt64
            let sortDate: Date
        }

        var entries: [Entry] = []
        entries.reserveCapacity(urls.count)
        var totalBytes: UInt64 = 0

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                continue
            }
            let size = UInt64(max(0, values.fileSize ?? 0))
            let sortDate = values.contentModificationDate ?? values.creationDate ?? .distantPast
            let isProtected = url.standardizedFileURL.path == protectedPath
            entries.append(Entry(url: url, isProtected: isProtected, size: size, sortDate: sortDate))
            totalBytes &+= size
        }

        guard entries.count > maxCachedFileCount || totalBytes > maxCachedBytes else { return }

        // Oldest first so eviction always drops the stalest entries.
        let oldestFirst = entries.sorted { lhs, rhs in
            if lhs.sortDate != rhs.sortDate { return lhs.sortDate < rhs.sortDate }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        var remainingCount = entries.count
        var remainingBytes = totalBytes
        for entry in oldestFirst {
            guard remainingCount > maxCachedFileCount || remainingBytes > maxCachedBytes else { break }
            if entry.isProtected { continue }
            if (try? fileManager.removeItem(at: entry.url)) != nil {
                remainingCount -= 1
                remainingBytes = remainingBytes > entry.size ? remainingBytes - entry.size : 0
            }
        }
    }

    private func uniqueCachedURL(for fileName: String) -> URL {
        UniqueFileURLLogic.uniqueURL(
            forProposedName: fileName,
            in: cacheDirectory,
            fileExists: { [fileManager] path in fileManager.fileExists(atPath: path) }
        )
    }

    private static func writeToGeneralPasteboard(_ objects: [any NSPasteboardWriting]) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.writeObjects(objects)
    }

    private static func writeTIFFToGeneralPasteboard(_ data: Data) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .tiff)
    }
}
