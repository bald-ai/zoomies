import XCTest
import AppKit
@testable import Zoomies

final class ClipboardServiceTests: XCTestCase {
    func testImagePublicationUsesTIFFFallbackOnlyAfterObjectRejection() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let image = try XCTUnwrap(NSImage(data: TestSupport.noiseImagePNGData(width: 12, height: 8)))
        var accepted = true
        var images: [NSImage] = []
        var tiffs: [Data] = []
        let service = ClipboardService(cacheDirectory: root, pasteboardWriter: { objects in
            images += objects.compactMap { $0 as? NSImage }
            return accepted
        }, tiffWriter: { tiffs.append($0) })
        service.writeImage(image)
        XCTAssertTrue(images.first === image)
        XCTAssertTrue(tiffs.isEmpty)
        accepted = false
        service.writeImage(image)
        XCTAssertEqual(images.count, 2)
        let fallback = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(tiffs.first)))
        XCTAssertEqual(fallback.pixelsWide, 12)
        XCTAssertEqual(fallback.pixelsHigh, 8)
        let original = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        XCTAssertEqual(fallback.colorAt(x: 5, y: 3), original.colorAt(x: 5, y: 3))
    }

    func testPurgeAllCachedFilesRemovesExistingFiles() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)

        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })
        try Data("a".utf8).write(to: cache.appendingPathComponent("a.txt"), options: .atomic)
        try Data("b".utf8).write(to: cache.appendingPathComponent("b.txt"), options: .atomic)

        service.purgeAllCachedFiles()
        let remaining = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCopyFileWithCacheCreatesCachedCopy() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("image.png")
        try TestSupport.writeSolidImagePNG(to: source)

        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })
        service.copyFile(at: source, useCache: true)

        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertEqual(cached.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached[0].path))
    }

    func testCopyFileWithoutCacheDoesNotWriteCacheFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("image.png")
        try TestSupport.writeSolidImagePNG(to: source)

        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })
        service.copyFile(at: source, useCache: false)

        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(cached.isEmpty)
    }

    func testCopyFileWithCacheUsesUniqueNameOnCollision() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("image.png")
        try TestSupport.writeSolidImagePNG(to: source)

        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })
        service.copyFile(at: source, useCache: true)
        service.copyFile(at: source, useCache: true)

        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertEqual(cached.count, 2)
        XCTAssertTrue(cached.contains(where: { $0.lastPathComponent == "image.png" }))
        XCTAssertTrue(cached.contains(where: { $0.lastPathComponent == "image_2.png" }))
    }

    func testCopyFileWithCacheMissingSourceDoesNotCreateCacheEntry() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("missing.png")

        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })
        service.copyFile(at: source, useCache: true)

        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(cached.isEmpty)
    }

    func testCopyFileWithCacheReturnsFalseWhenCacheCopyFailsAndDoesNotFallBack() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cacheAsFile = root.appendingPathComponent("clipboard")
        try Data("not-a-directory".utf8).write(to: cacheAsFile, options: .atomic)
        let source = root.appendingPathComponent("image.png")
        try TestSupport.writeSolidImagePNG(to: source)

        var pasteboardWrites = 0
        let service = ClipboardService(
            fileManager: .default,
            cacheDirectory: cacheAsFile,
            pasteboardWriter: { _ in
                pasteboardWrites += 1
                return true
            }
        )

        XCTAssertNil(service.copyFile(at: source, useCache: true))
        XCTAssertEqual(pasteboardWrites, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testCopyFileWithCacheReturnsFalseWhenPasteboardPublicationFails() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("image.png")
        try TestSupport.writeSolidImagePNG(to: source)

        let service = ClipboardService(
            fileManager: .default,
            cacheDirectory: cache,
            pasteboardWriter: { _ in false }
        )

        XCTAssertNil(service.copyFile(at: source, useCache: true))
        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertEqual(cached.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testCopyImageAsFileReturnsFalseWhenPasteboardPublicationFails() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let service = ClipboardService(
            fileManager: .default,
            cacheDirectory: cache,
            pasteboardWriter: { _ in false }
        )

        XCTAssertNil(service.copyImageAsFile(TestSupport.solidImage(), fileName: "shot.png"))
        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertEqual(cached.count, 1)
    }

    func testCopyImageAsFileWritesPNGAtNativePixelSize() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let service = ClipboardService(fileManager: .default, cacheDirectory: cache, pasteboardWriter: { _ in true })

        // Editor composites are bitmap-backed at the capture's pixel density.
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try TestSupport.noiseImagePNGData(width: 120, height: 80)))
        rep.size = NSSize(width: 60, height: 40)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)

        let url = try XCTUnwrap(service.copyImageAsFile(image, fileName: "shot.jpg"))
        XCTAssertEqual(url.pathExtension, "png")
        let data = try Data(contentsOf: url)
        XCTAssertTrue(PNGMetadata.isPNG(data))
        let dims = try XCTUnwrap(PNGMetadata.pixelDimensions(ofPNG: data))
        XCTAssertEqual(dims.width, 120)
        XCTAssertEqual(dims.height, 80)
    }

    func testCopyFileWithCacheMissingSourceReturnsFalse() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let source = root.appendingPathComponent("missing.png")

        var pasteboardWrites = 0
        let service = ClipboardService(
            fileManager: .default,
            cacheDirectory: cache,
            pasteboardWriter: { _ in
                pasteboardWrites += 1
                return true
            }
        )
        XCTAssertNil(service.copyFile(at: source, useCache: true))
        XCTAssertEqual(pasteboardWrites, 0)

        let cached = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        XCTAssertTrue(cached.isEmpty)
    }

    func testCopyFileWithPreloadedImagePublishesInMemoryImageWithoutDecodingFromDisk() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        // File contains non-image bytes so NSImage(contentsOf:) would return nil
        // if it attempted to decode from disk.
        let file = root.appendingPathComponent("shot.png")
        try Data("not-decoded-from-disk".utf8).write(to: file, options: .atomic)
        let inMemory = TestSupport.solidImage(width: 40, height: 20, color: .systemGreen)

        var publishedObjects: [any NSPasteboardWriting] = []
        let service = ClipboardService(fileManager: .default,
                                       cacheDirectory: cache,
                                       pasteboardWriter: { objects in
                                           publishedObjects = objects
                                           return true
                                       })

        XCTAssertEqual(service.copyFile(at: file, useCache: false, preloadedImage: inMemory), file)
        XCTAssertEqual(publishedObjects.count, 2)
        XCTAssertEqual(publishedObjects[0] as? URL, file)
        XCTAssertTrue((publishedObjects[1] as? NSImage) === inMemory)
    }

    func testCopyFileSkipsImageDecodeForKnownNonImageExtensions() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        // Even if a .mp4/.mov/.m4v file contained valid PNG bytes, known video
        // extensions must skip NSImage(contentsOf:) and publish only the URL.
        let pngBytes = try TestSupport.solidImagePNGData(width: 20, height: 10)
        for ext in ["mp4", "mov", "m4v"] {
            let video = root.appendingPathComponent("clip.\(ext)")
            try pngBytes.write(to: video, options: .atomic)
            var publishedObjects: [any NSPasteboardWriting] = []
            let service = ClipboardService(fileManager: .default,
                                           cacheDirectory: cache,
                                           pasteboardWriter: { objects in
                                               publishedObjects = objects
                                               return true
                                           })
            XCTAssertEqual(service.copyFile(at: video, useCache: false), video)
            XCTAssertEqual(publishedObjects.count, 1, "Expected URL-only publication for .\(ext)")
            XCTAssertEqual(publishedObjects[0] as? URL, video)
        }
    }

    func testCacheAutoPrunesOldestEntriesBeyondCountLimitWhileKeepingNewest() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let service = ClipboardService(fileManager: .default,
                                       cacheDirectory: cache,
                                       pasteboardWriter: { _ in true },
                                       maxCachedFileCount: 3,
                                       maxCachedBytes: 10 * 1024 * 1024)

        var created: [URL] = []
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 1...5 {
            let source = root.appendingPathComponent("item_\(index).mp4")
            try Data("payload-\(index)".utf8).write(to: source, options: .atomic)
            let cached = try XCTUnwrap(service.copyFile(at: source, useCache: true))
            try FileManager.default.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(TimeInterval(index * 10))],
                ofItemAtPath: cached.path
            )
            created.append(cached)
        }

        let remaining = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .sorted()
        XCTAssertEqual(remaining, ["item_3.mp4", "item_4.mp4", "item_5.mp4"])
    }

    func testCacheAutoPrunesBeyondByteCapAndNeverDeletesJustWrittenFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let cache = root.appendingPathComponent("clipboard", isDirectory: true)
        let service = ClipboardService(fileManager: .default,
                                       cacheDirectory: cache,
                                       pasteboardWriter: { _ in true },
                                       maxCachedFileCount: 10,
                                       maxCachedBytes: 1_000)

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 1...3 {
            let source = root.appendingPathComponent("chunk_\(index).mp4")
            try Data(repeating: UInt8(index), count: 400).write(to: source, options: .atomic)
            let cached = try XCTUnwrap(service.copyFile(at: source, useCache: true))
            try FileManager.default.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(TimeInterval(index * 10))],
                ofItemAtPath: cached.path
            )
        }

        // 3 * 400 = 1200 > 1000, so chunk_1 must have been evicted leaving chunk_2 and chunk_3 (800 bytes).
        var remaining = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .sorted()
        XCTAssertEqual(remaining, ["chunk_2.mp4", "chunk_3.mp4"])

        // A single file larger than maxCachedBytes must evict older entries but NEVER delete itself.
        let huge = root.appendingPathComponent("huge.mp4")
        try Data(repeating: 0xAB, count: 1_500).write(to: huge, options: .atomic)
        let hugeCached = try XCTUnwrap(service.copyFile(at: huge, useCache: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hugeCached.path))
        remaining = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .sorted()
        XCTAssertEqual(remaining, ["huge.mp4"])
    }
}
