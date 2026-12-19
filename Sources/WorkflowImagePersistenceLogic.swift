import AppKit

struct WorkflowEncodedImageResult {
    let data: Data
    let outputURL: URL
}

struct WorkflowImageWriteResult: Equatable {
    let writtenURL: URL
    let writtenVersion: WorkflowFileVersion?
    let unremovedOriginalURL: URL?

    init(writtenURL: URL, writtenVersion: WorkflowFileVersion?, unremovedOriginalURL: URL? = nil) {
        self.writtenURL = writtenURL
        self.writtenVersion = writtenVersion
        self.unremovedOriginalURL = unremovedOriginalURL
    }
}

enum WorkflowImagePersistenceLogic {
    typealias UniqueURLResolver = (_ proposedName: String, _ directory: URL) -> URL

    /// Originals larger than this are not embedded, to avoid bloating saved files.
    /// Generous enough that real screenshots (incl. full-screen Retina PNGs)
    /// always round-trip; only pathologically large originals are skipped.
    static let maxEmbeddedOriginalBytes = 50 * 1024 * 1024

    static func encodedImageData(from image: NSImage,
                                 originalURL: URL,
                                 cleanOriginalPNG: Data? = nil,
                                 cleanOriginalPNGProvider: (() -> Data?)? = nil,
                                 prompt: String? = nil,
                                 editorState: EditorCanvasState? = nil,
                                 limits: ImageSafetyLimits = .runtime,
                                 uniqueURL: UniqueURLResolver) -> WorkflowEncodedImageResult? {
        guard let data = ImageEncoding.pngData(from: image) else { return nil }
        return encodedImageData(fromPNG: data,
                                originalURL: originalURL,
                                cleanOriginalPNG: cleanOriginalPNG,
                                cleanOriginalPNGProvider: cleanOriginalPNGProvider,
                                prompt: prompt,
                                editorState: editorState,
                                limits: limits,
                                uniqueURL: uniqueURL)
    }

    static func encodedImageData(from cgImage: CGImage,
                                 pointSize: NSSize?,
                                 originalURL: URL,
                                 cleanOriginalPNG: Data? = nil,
                                 cleanOriginalPNGProvider: (() -> Data?)? = nil,
                                 prompt: String? = nil,
                                 editorState: EditorCanvasState? = nil,
                                 limits: ImageSafetyLimits = .runtime,
                                 uniqueURL: UniqueURLResolver) -> WorkflowEncodedImageResult? {
        guard let data = ImageEncoding.pngData(from: cgImage, pointSize: pointSize) else { return nil }
        return encodedImageData(fromPNG: data,
                                originalURL: originalURL,
                                cleanOriginalPNG: cleanOriginalPNG,
                                cleanOriginalPNGProvider: cleanOriginalPNGProvider,
                                prompt: prompt,
                                editorState: editorState,
                                limits: limits,
                                uniqueURL: uniqueURL)
    }

    static func encodedImageData(fromPNG data: Data,
                                 originalURL: URL,
                                 cleanOriginalPNG: Data? = nil,
                                 cleanOriginalPNGProvider: (() -> Data?)? = nil,
                                 prompt: String? = nil,
                                 editorState: EditorCanvasState? = nil,
                                 limits: ImageSafetyLimits = .runtime,
                                 uniqueURL: UniqueURLResolver) -> WorkflowEncodedImageResult {
        let annotated = embedMetadata(in: data,
                                      cleanOriginalPNG: cleanOriginalPNG,
                                      cleanOriginalPNGProvider: cleanOriginalPNGProvider,
                                      prompt: prompt,
                                      editorState: editorState,
                                      limits: limits)
        return WorkflowEncodedImageResult(data: annotated, outputURL: pngOutputURL(originalURL, uniqueURL: uniqueURL))
    }

    private static func embedMetadata(in data: Data,
                                      cleanOriginalPNG: Data?,
                                      cleanOriginalPNGProvider: (() -> Data?)?,
                                      prompt: String?,
                                      editorState: EditorCanvasState?,
                                      limits: ImageSafetyLimits) -> Data {
        let validPrompt = prompt.flatMap { $0.isEmpty ? nil : $0 }
        // Only omit Zoomies-OriginalPNG-v1 when editorState is both safe to
        // restore and fits within PNGMetadata's chunk read limit. Otherwise
        // fall back to encoding/embedding cleanOriginalPNG so the burned note
        // remains editable on reopen.
        if let editorState,
           editorState.baseImagePNG.count < maxEmbeddedOriginalBytes,
           let editorStateJSON = PNGMetadata.validatedEditorStateJSON(editorState, limits: limits),
           let embedded = PNGMetadata.embed(intoPNG: data, editorStateJSON: editorStateJSON, prompt: validPrompt) {
            return embedded
        }
        if let validPrompt {
            let resolvedOriginal = cleanOriginalPNG ?? cleanOriginalPNGProvider?()
            if let resolvedOriginal,
               resolvedOriginal.count < maxEmbeddedOriginalBytes,
               PNGMetadata.isSafeOriginalChunk(resolvedOriginal, limits: limits),
               let embedded = PNGMetadata.embed(intoPNG: data, originalPNG: resolvedOriginal,
                                                prompt: validPrompt, editorState: nil) {
                return embedded
            }
        }
        return data
    }

    private static func pngOutputURL(_ originalURL: URL, uniqueURL: UniqueURLResolver) -> URL {
        let ext = originalURL.pathExtension.lowercased()
        guard ext != "png", !ext.isEmpty else { return originalURL }
        let proposedName = originalURL.deletingPathExtension().lastPathComponent + ".png"
        return uniqueURL(proposedName, originalURL.deletingLastPathComponent())
    }

    static func writeEncodedImageData(_ data: Data,
                                      to outputURL: URL,
                                      originalURL: URL,
                                      fileManager: FileManager = .default) throws -> URL {
        try writeEncodedImageDataWithDetails(
            data,
            to: outputURL,
            originalURL: originalURL,
            fileManager: fileManager
        ).writtenURL
    }

    static func writeEncodedImageDataWithDetails(_ data: Data,
                                                 to outputURL: URL,
                                                 originalURL: URL,
                                                 fileManager: FileManager = .default,
                                                 removeOriginal: ((URL) throws -> Void)? = nil) throws -> WorkflowImageWriteResult {
        // Updating an already-owned file replaces it atomically in place.
        if outputURL.standardizedFileURL == originalURL.standardizedFileURL {
            try data.write(to: outputURL, options: .atomic)
            return WorkflowImageWriteResult(writtenURL: outputURL, writtenVersion: WorkflowFileVersion(at: outputURL))
        }

        // Creating a brand-new output URL (e.g. converting .jpg/.heic -> .png)
        // must never overwrite a concurrently created file at the same path.
        let originalVersion = WorkflowFileVersion(at: originalURL)
        let directory = outputURL.deletingLastPathComponent()
        let proposedName = retryProposedName(outputURL: outputURL, originalURL: originalURL)
        let writtenURL = try UniqueFileURLLogic.writeUniqueFile(
            data,
            proposedName: proposedName,
            preferredURL: outputURL,
            in: directory,
            fileManager: fileManager
        )

        let writtenVersion = WorkflowFileVersion(at: writtenURL)
        var unremovedOriginalURL: URL?
        if writtenURL.standardizedFileURL != originalURL.standardizedFileURL,
           fileManager.fileExists(atPath: originalURL.path) {
            if originalVersion?.matches(originalURL) == true {
                do {
                    if let removeOriginal {
                        try removeOriginal(originalURL)
                    } else {
                        try fileManager.removeItem(at: originalURL)
                    }
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Already gone; nothing left behind.
                } catch {
                    unremovedOriginalURL = originalURL
                }
            } else {
                unremovedOriginalURL = originalURL
            }
        }

        return WorkflowImageWriteResult(
            writtenURL: writtenURL,
            writtenVersion: writtenVersion,
            unremovedOriginalURL: unremovedOriginalURL
        )
    }

    private static func retryProposedName(outputURL: URL, originalURL: URL) -> String {
        let originalBase = originalURL.deletingPathExtension().lastPathComponent
        let outputBase = outputURL.deletingPathExtension().lastPathComponent
        let outputExt = outputURL.pathExtension
        if !originalBase.isEmpty,
           outputBase == originalBase || outputBase.hasPrefix(originalBase + "_") {
            return outputExt.isEmpty ? originalBase : "\(originalBase).\(outputExt)"
        }
        return outputURL.lastPathComponent
    }
}
