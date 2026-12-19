import XCTest
import zlib
@testable import Zoomies

final class FinderReopenLogicTests: XCTestCase {
    func testSingleSafeImageOpensExactURLWithoutChangingFile() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let file = root.appendingPathComponent("selected.png")
        let bytes = try TestSupport.solidImagePNGData()
        try bytes.write(to: file)
        XCTAssertEqual(FinderReopenLogic.resolve(.success(.single(url: file))), .open(file))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testMissingUnreadableAndOversizedImagesNeverOpen() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let file = root.appendingPathComponent("selected.png")
        for bytes in [Data(), Data("plain text".utf8)] {
            try bytes.write(to: file)
            XCTAssertEqual(FinderReopenLogic.resolve(.success(.single(url: file))),
                           .warning(title: "Not an Image", message: "The selected Finder item is not a readable image.", settingsURL: nil))
        }
        try XCTUnwrap(TestSupport.stubPNGDeclaringSize(width: 100_000, height: 100_000)).write(to: file)
        guard case .warning(let title, _, nil) = FinderReopenLogic.resolve(.success(.single(url: file))) else {
            return XCTFail("Oversized image must be rejected before opening")
        }
        XCTAssertEqual(title, "Image is too large")
    }

    func testNotePNGsReopenAsNotesAndEverythingElseAsImages() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let png = try TestSupport.solidImagePNGData()
        let document = InkNoteDocument(note: "Fix the label")
        let note = root.appendingPathComponent("note.png")
        try XCTUnwrap(PNGMetadata.embed(intoPNG: png, inkNote: document)).write(to: note)
        XCTAssertEqual(FinderReopenLogic.resolve(.success(.single(url: note))), .openNote(note, document))

        var old = document
        old.version = 1
        let legacy = root.appendingPathComponent("legacy.png")
        XCTAssertNil(PNGMetadata.embed(intoPNG: png, inkNote: old),
                     "Writer must refuse to embed an unreadable version-1 note")
        try Self.embedRawITXtChunk(keyword: PNGMetadata.inkNoteKeyword,
                                   payloadText: try JSONEncoder().encode(old),
                                   intoPNG: png).write(to: legacy)
        XCTAssertEqual(FinderReopenLogic.resolve(.success(.single(url: legacy))), .open(legacy),
                       "Notes from the old ink editor open as plain images")

        let markdown = root.appendingPathComponent("plan.md")
        try Data("# Plan\n".utf8).write(to: markdown)
        guard case .warning(let title, _, _) = FinderReopenLogic.resolve(.success(.single(url: markdown))) else {
            return XCTFail("Markdown no longer opens as a note")
        }
        XCTAssertEqual(title, "Not an Image")
    }

    func testSelectionCountsAndErrorsHaveDistinctRecoveryMessages() {
        let cases: [(Result<FinderSelectionService.Selection, Error>, String, Bool)] = [
            (.success(.none), "No Finder Selection", false),
            (.success(.multiple(count: 3)), "Multiple Finder Items Selected", false),
            (.failure(NSError(domain: "FinderSelectionService", code: -2)), "Automation Permission Required", true),
            (.failure(FinderSelectionLookupError.timeout.asNSError), "Finder didn’t respond", false),
            (.failure(NSError(domain: "FinderSelectionService", code: -1)), "Finder Error", false),
            (.failure(NSError(domain: "other", code: -2)), "Finder Error", false)
        ]
        for (input, title, settingsLink) in cases {
            guard case .warning(let actualTitle, let message, let url) = FinderReopenLogic.resolve(input) else {
                XCTFail("Unexpected open decision"); continue
            }
            XCTAssertEqual(actualTitle, title)
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(url != nil, settingsLink)
            if settingsLink { XCTAssertEqual(url, "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") }
        }
    }

    func testInspectSkipsReadingFullFileBytesForNonPNGImages() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let jpegURL = root.appendingPathComponent("large-photo.jpg")
        try TestSupport.solidImageJPEGData(width: 80, height: 60).write(to: jpegURL)

        var jpegReadCalled = false
        let jpegResolved = FinderReopenLogic.resolveWithMetadata(
            .success(.single(url: jpegURL)),
            readFileContents: { url in
                jpegReadCalled = true
                return try Data(contentsOf: url)
            }
        )
        XCTAssertEqual(jpegResolved.decision, .open(jpegURL))
        XCTAssertFalse(jpegReadCalled, "Non-PNG images cannot carry Zoomies metadata and must not read full file bytes")

        let pngURL = root.appendingPathComponent("shot.png")
        try TestSupport.solidImagePNGData(width: 40, height: 20).write(to: pngURL)

        var pngReadCalled = false
        let pngResolved = FinderReopenLogic.resolveWithMetadata(
            .success(.single(url: pngURL)),
            readFileContents: { url in
                pngReadCalled = true
                return try Data(contentsOf: url)
            }
        )
        XCTAssertEqual(pngResolved.decision, .open(pngURL))
        XCTAssertTrue(pngReadCalled, "PNG images should still be read for Zoomies metadata extraction")
    }

    func testReopenRejectsFileReplacedWhileReadingMetadata() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }
        let file = root.appendingPathComponent("changing.png")
        let original = try TestSupport.solidImagePNGData(width: 40, height: 20)
        let replacement = try TestSupport.solidImagePNGData(width: 60, height: 30)
        try original.write(to: file)
        let resolved = FinderReopenLogic.resolveWithMetadata(.success(.single(url: file)), readFileContents: { url in
            let data = try Data(contentsOf: url)
            try replacement.write(to: url, options: .atomic)
            return data
        })
        guard case .warning(let title, _, nil) = resolved.decision else {
            return XCTFail("The old PNG data must not open on top of the replacement")
        }
        XCTAssertEqual(title, FinderReopenLogic.selectionChangedTitle)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
    }

    private static func embedRawITXtChunk(keyword: String, payloadText: Data, intoPNG png: Data) -> Data {
        let iendStart = png.count - 12
        var payload = Data()
        payload.append(contentsOf: keyword.utf8)
        payload.append(contentsOf: [0, 0, 0, 0, 0])
        payload.append(payloadText)
        var typeAndPayload = Data("iTXt".utf8)
        typeAndPayload.append(payload)
        let crc = typeAndPayload.withUnsafeBytes { buf in
            UInt32(zlib.crc32(0, buf.bindMemory(to: Bytef.self).baseAddress, uInt(buf.count)))
        }
        func be(_ v: UInt32) -> [UInt8] {
            [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
        }
        var out = Data(png[..<iendStart])
        out.append(contentsOf: be(UInt32(payload.count)))
        out.append(typeAndPayload)
        out.append(contentsOf: be(crc))
        out.append(png[iendStart...])
        return out
    }
}
