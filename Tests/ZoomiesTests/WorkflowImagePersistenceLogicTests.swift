import XCTest
import AppKit
@testable import Zoomies

final class WorkflowImagePersistenceLogicTests: XCTestCase {
    func testEncodedImageDataConvertsNonPngExtensionToUniquePngURL() throws {
        let image = TestSupport.solidImage(width: 80, height: 40, color: .systemRed)
        let originalURL = URL(fileURLWithPath: "/tmp/example.heic")

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: originalURL,
                uniqueURL: { proposedName, directory in
                    XCTAssertEqual(proposedName, "example.png")
                    return directory.appendingPathComponent("example_2.png")
                }
            )
        )

        XCTAssertFalse(encoded.data.isEmpty)
        XCTAssertEqual(encoded.outputURL.lastPathComponent, "example_2.png")
    }

    func testEncodedImageDataEmbedsRoundTripMetadataForPNG() throws {
        let image = TestSupport.solidImage(width: 60, height: 30, color: .systemRed)
        let original = try TestSupport.solidImagePNGData(width: 40, height: 20, color: .systemBlue)

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: URL(fileURLWithPath: "/tmp/example.png"),
                cleanOriginalPNG: original,
                prompt: "embed me",
                uniqueURL: { name, directory in directory.appendingPathComponent(name) }
            )
        )

        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: encoded.data))
        XCTAssertEqual(extracted.prompt, "embed me")
        XCTAssertEqual(extracted.originalPNG, original)
    }

    func testEncodedImageDataEmbedsEditorStateWithoutPrompt() throws {
        let image = TestSupport.solidImage(width: 60, height: 30, color: .systemRed)
        let base = try TestSupport.solidImagePNGData(width: 40, height: 20, color: .systemBlue)
        let state = EditorCanvasState(
            baseImagePNG: base,
            items: [.arrow(start: .init(NSPoint(x: 1, y: 2)),
                           end: .init(NSPoint(x: 20, y: 10)),
                           color: .init(.systemRed),
                           lineWidth: 4)]
        )

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: URL(fileURLWithPath: "/tmp/example.png"),
                editorState: state,
                uniqueURL: { name, directory in directory.appendingPathComponent(name) }
            )
        )

        let extracted = try XCTUnwrap(PNGMetadata.extractEditorState(fromPNG: encoded.data))
        XCTAssertEqual(extracted.baseImagePNG, base)
        XCTAssertEqual(extracted.items, state.items)
    }

    func testEncodedImageDataEmbedsPromptAndEditorStateTogetherWithoutRedundantOriginal() throws {
        let image = TestSupport.solidImage(width: 60, height: 30, color: .systemRed)
        let original = try TestSupport.solidImagePNGData(width: 40, height: 20, color: .systemBlue)
        let state = EditorCanvasState(
            baseImagePNG: original,
            items: [.text(.init(text: "label",
                                origin: .init(NSPoint(x: 8, y: 9)),
                                color: .init(.systemBlue),
                                fontSize: 18))]
        )

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: URL(fileURLWithPath: "/tmp/example.png"),
                cleanOriginalPNG: original,
                prompt: "embed me",
                editorState: state,
                uniqueURL: { name, directory in directory.appendingPathComponent(name) }
            )
        )

        // When editorState is embedded, Zoomies-OriginalPNG-v1 is intentionally
        // omitted to avoid duplicating the full-size PNG payload.
        XCTAssertNil(PNGMetadata.extract(fromPNG: encoded.data))
        let all = PNGMetadata.extractAll(fromPNG: encoded.data)
        XCTAssertNil(all.originalPNG)
        XCTAssertEqual(all.prompt, "embed me")
        XCTAssertEqual(all.editorState?.baseImagePNG, original)
        XCTAssertEqual(all.editorState?.items, state.items)

        let reopened = WorkflowReopenMetadataLogic.resolve(fileData: encoded.data)
        XCTAssertEqual(reopened.prompt, "embed me")
        XCTAssertEqual(reopened.editorState?.items, state.items)
        XCTAssertNotNil(reopened.image)
    }

    func testEncodedImageDataSkipsEmbeddingWhenPromptEmpty() throws {
        let image = TestSupport.solidImage(width: 60, height: 30)
        let original = try TestSupport.solidImagePNGData(width: 40, height: 20)

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: URL(fileURLWithPath: "/tmp/example.png"),
                cleanOriginalPNG: original,
                prompt: "",
                uniqueURL: { name, directory in directory.appendingPathComponent(name) }
            )
        )

        XCTAssertNil(PNGMetadata.extract(fromPNG: encoded.data))
    }

    func testEncodedImageDataRewritesNonPNGInputToPNGAndEmbeds() throws {
        // PNG-only: a non-PNG input is rewritten to .png on save and still
        // carries the round-trip metadata.
        let image = TestSupport.solidImage(width: 60, height: 30)
        let original = try TestSupport.solidImagePNGData(width: 40, height: 20)

        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: URL(fileURLWithPath: "/tmp/example.jpg"),
                cleanOriginalPNG: original,
                prompt: "embed me",
                uniqueURL: { name, directory in directory.appendingPathComponent(name) }
            )
        )

        XCTAssertEqual(encoded.outputURL.pathExtension, "png")
        XCTAssertTrue(PNGMetadata.isPNG(encoded.data))
        let extracted = try XCTUnwrap(PNGMetadata.extract(fromPNG: encoded.data))
        XCTAssertEqual(extracted.prompt, "embed me")
        XCTAssertEqual(extracted.originalPNG, original)
    }

    func testWriteEncodedImageDataRemovesOriginalWhenOutputMoves() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let originalURL = root.appendingPathComponent("shot.heic")
        let outputURL = root.appendingPathComponent("shot.png")
        let fileManager = FileManager.default

        try Data("old".utf8).write(to: originalURL, options: .atomic)

        let finalURL = try WorkflowImagePersistenceLogic.writeEncodedImageData(
            Data("new".utf8),
            to: outputURL,
            originalURL: originalURL,
            fileManager: fileManager
        )

        XCTAssertEqual(finalURL, outputURL)
        XCTAssertTrue(fileManager.fileExists(atPath: outputURL.path))
        XCTAssertFalse(fileManager.fileExists(atPath: originalURL.path))
    }

    func testWriteEncodedImageDataRetriesToUniqueFilenameWhenConcurrentFileAppearsBetweenSelectionAndWrite() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let originalURL = root.appendingPathComponent("shot.jpg")
        try Data("original jpeg".utf8).write(to: originalURL, options: .atomic)
        let image = TestSupport.solidImage(width: 60, height: 30, color: .systemBlue)

        // Step 1: URL selection picks shot.png because it does not exist yet.
        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: image,
                originalURL: originalURL,
                uniqueURL: { name, dir in
                    UniqueFileURLLogic.uniqueURL(forProposedName: name, in: dir, fileExists: { FileManager.default.fileExists(atPath: $0) })
                }
            )
        )
        XCTAssertEqual(encoded.outputURL.lastPathComponent, "shot.png")

        // Step 2: A concurrent workflow creates shot.png before this write executes.
        try Data("concurrent note".utf8).write(to: encoded.outputURL, options: .atomic)

        // Step 3: Write must NOT overwrite shot.png; it must retry to shot_2.png and then remove shot.jpg.
        let actualURL = try WorkflowImagePersistenceLogic.writeEncodedImageData(
            encoded.data,
            to: encoded.outputURL,
            originalURL: originalURL
        )
        XCTAssertEqual(actualURL.lastPathComponent, "shot_2.png")
        XCTAssertEqual(try Data(contentsOf: encoded.outputURL), Data("concurrent note".utf8),
                       "Pre-existing concurrent file must never be overwritten")
        XCTAssertEqual(try Data(contentsOf: actualURL), encoded.data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path),
                       "Original JPEG should be removed only after unique PNG is safely written")
    }

    func testUniqueFileWriteHandlesEEXISTRaceBetweenCheckAndClaim() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        var racedOnce = false
        let written = try UniqueFileURLLogic.writeUniqueFile(
            Data("mine".utf8),
            proposedName: "race.png",
            in: root,
            beforeClaim: { candidate in
                if !racedOnce, candidate.lastPathComponent == "race.png" {
                    racedOnce = true
                    try Data("winner".utf8).write(to: candidate, options: .atomic)
                }
            }
        )

        XCTAssertEqual(written.lastPathComponent, "race_2.png")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("race.png")), Data("winner".utf8))
        XCTAssertEqual(try Data(contentsOf: written), Data("mine".utf8))
    }

    func testOversizedEditorStateFallsBackToCleanOriginalAndPromptSoNoteStaysEditable() throws {
        let burned = TestSupport.solidImage(width: 80, height: 60, color: .systemRed)
        let cleanOriginal = try TestSupport.solidImagePNGData(width: 80, height: 40, color: .systemBlue)
        let pastedTile = try TestSupport.noiseImagePNGData(width: 48, height: 48)
        let oversizedState = EditorCanvasState(
            baseImagePNG: cleanOriginal,
            items: [
                .image(pngData: pastedTile, rect: .init(NSRect(x: 0, y: 0, width: 48, height: 48))),
                .image(pngData: pastedTile, rect: .init(NSRect(x: 10, y: 10, width: 48, height: 48)))
            ]
        )

        // Limit allows cleanOriginal + prompt, but is smaller than the serialized editorState chunk.
        let stateJSON = try JSONEncoder().encode(oversizedState)
        var limits = ImageSafetyLimits.runtime
        limits.maxEditorStateChunkBytes = max(32, stateJSON.count - 10)
        XCTAssertTrue(oversizedState.isSafeToRestore(limits: limits))
        XCTAssertNil(PNGMetadata.validatedEditorStateJSON(oversizedState, limits: limits))

        var providerInvocations = 0
        let encoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: burned,
                originalURL: URL(fileURLWithPath: "/tmp/oversized.png"),
                cleanOriginalPNG: nil,
                cleanOriginalPNGProvider: {
                    providerInvocations += 1
                    return cleanOriginal
                },
                prompt: "Keep me editable",
                editorState: oversizedState,
                limits: limits,
                uniqueURL: { name, dir in dir.appendingPathComponent(name) }
            )
        )

        XCTAssertEqual(providerInvocations, 1, "Clean original must be encoded on demand when editorState exceeds chunk limit")
        XCTAssertNil(PNGMetadata.extractEditorState(fromPNG: encoded.data, limits: limits),
                     "Unreadable oversized editorState must not be embedded")
        let legacy = try XCTUnwrap(PNGMetadata.extract(fromPNG: encoded.data, limits: limits))
        XCTAssertEqual(legacy.prompt, "Keep me editable")
        XCTAssertEqual(legacy.originalPNG, cleanOriginal)

        let reopened = WorkflowReopenMetadataLogic.resolve(fileData: encoded.data, limits: limits)
        XCTAssertNil(reopened.editorState)
        XCTAssertEqual(reopened.prompt, "Keep me editable")
        XCTAssertEqual(reopened.cleanOriginalPNG, cleanOriginal)
        XCTAssertNotNil(reopened.image)

        // Contrast: when editorState fits, cleanOriginalPNGProvider must not be called.
        var skippedProviderCalls = 0
        let normalEncoded = try XCTUnwrap(
            WorkflowImagePersistenceLogic.encodedImageData(
                from: burned,
                originalURL: URL(fileURLWithPath: "/tmp/normal.png"),
                cleanOriginalPNG: nil,
                cleanOriginalPNGProvider: {
                    skippedProviderCalls += 1
                    return cleanOriginal
                },
                prompt: "Fits fine",
                editorState: oversizedState,
                limits: .runtime,
                uniqueURL: { name, dir in dir.appendingPathComponent(name) }
            )
        )
        XCTAssertEqual(skippedProviderCalls, 0)
        let normalReopened = WorkflowReopenMetadataLogic.resolve(fileData: normalEncoded.data)
        XCTAssertEqual(normalReopened.prompt, "Fits fine")
        XCTAssertNotNil(normalReopened.editorState)
    }

    func testWriteUniqueFileExclusiveClaimCollisionRetryAndNoLeftoverTempFiles() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let first = try UniqueFileURLLogic.writeUniqueFile(
            Data("first".utf8),
            proposedName: "shot.png",
            in: root
        )
        XCTAssertEqual(first.lastPathComponent, "shot.png")

        let second = try UniqueFileURLLogic.writeUniqueFile(
            Data("second".utf8),
            proposedName: "shot.png",
            in: root
        )
        XCTAssertEqual(second.lastPathComponent, "shot_2.png")
        XCTAssertEqual(try Data(contentsOf: first), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second".utf8))

        let allEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(allEntries.contains { $0.hasPrefix(".zoomies-tmp-") },
                       "No temporary files may remain after writeUniqueFile: \(allEntries)")
    }

    func testWriteUniqueFileRemovesTempFileBeforeDirectWriteFallbackWhenRenameAndLinkUnsupported() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        var directWriteAttempts = 0
        var tempFilesVisibleDuringDirectWrite: [String] = []
        let written = try UniqueFileURLLogic.writeUniqueFile(
            Data("fallback payload".utf8),
            proposedName: "vol.png",
            in: root,
            beforeClaim: { candidate in
                if candidate.lastPathComponent == "vol.png" {
                    try Data("intervening".utf8).write(to: candidate, options: .atomic)
                }
            },
            renameExclusive: { _, _ in ENOTSUP },
            hardLink: { _, _ in ENOTSUP },
            directWrite: { data, destination in
                directWriteAttempts += 1
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
                tempFilesVisibleDuringDirectWrite.append(contentsOf: entries.filter { $0.hasPrefix(".zoomies-tmp-") })
                try data.write(to: destination, options: .withoutOverwriting)
            }
        )

        XCTAssertEqual(written.lastPathComponent, "vol_2.png")
        XCTAssertEqual(directWriteAttempts, 2, "Should hit EEXIST on vol.png and succeed on vol_2.png")
        XCTAssertTrue(tempFilesVisibleDuringDirectWrite.isEmpty,
                      "Temp file must be deleted BEFORE directWrite fallback so disk space is never doubled")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("vol.png")), Data("intervening".utf8))
        XCTAssertEqual(try Data(contentsOf: written), Data("fallback payload".utf8))
        let allEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(allEntries.contains { $0.hasPrefix(".zoomies-tmp-") })
    }

    func testWriteEncodedImageDataWithDetailsReportsUnremovedOriginalWhenDeletionFails() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.removeIfExists(root) }

        let originalURL = root.appendingPathComponent("locked.jpg")
        let outputURL = root.appendingPathComponent("locked.png")
        try Data("original jpeg".utf8).write(to: originalURL, options: .atomic)

        let result = try WorkflowImagePersistenceLogic.writeEncodedImageDataWithDetails(
            Data("converted png".utf8),
            to: outputURL,
            originalURL: originalURL,
            removeOriginal: { _ in
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                              userInfo: [NSLocalizedDescriptionKey: "File is locked"])
            }
        )

        XCTAssertEqual(result.writtenURL, outputURL)
        XCTAssertEqual(result.unremovedOriginalURL, originalURL)
        XCTAssertEqual(try Data(contentsOf: outputURL), Data("converted png".utf8),
                       "Converted output must be preserved intact")
        XCTAssertEqual(try Data(contentsOf: originalURL), Data("original jpeg".utf8))
    }
}
