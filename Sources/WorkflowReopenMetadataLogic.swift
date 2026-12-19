import AppKit

struct WorkflowReopenMetadata {
    var cleanOriginalPNG: Data?
    var image: NSImage?
    var prompt: String?
    var editorState: EditorCanvasState?
    var outerImageIsUnsafe: Bool = false
}

enum WorkflowReopenMetadataLogic {
    /// Resolves the clean baseline image, in-memory image, and pre-filled prompt
    /// for a workflow, recovering embedded round-trip metadata on reopen.
    ///
    /// Invalid editor metadata is ignored so the flattened visible image still
    /// opens instead of crashing or rejecting a usable PNG. An unsafe outer
    /// image is rejected without decoding.
    static func resolve(fileURL: URL,
                        initialImage: NSImage?,
                        limits: ImageSafetyLimits = .runtime) -> WorkflowReopenMetadata {
        // Fresh capture: the in-memory image is already the clean original and
        // there is nothing to recover. The caller encodes it on demand, so the
        // capture's PNG encode stays off the path to the rename panel.
        if initialImage != nil {
            return WorkflowReopenMetadata()
        }

        let inspected = ImageSafety.inspectAndReadFile(at: fileURL,
                                                       limits: limits,
                                                       readDataOnlyWhenSafe: true,
                                                       readDataOnlyWhenPNG: true)
        switch inspected.inspection {
        case .tooLarge:
            return WorkflowReopenMetadata(outerImageIsUnsafe: true)
        case .notAnImage:
            return WorkflowReopenMetadata()
        case .safe:
            break
        }

        guard inspected.isPNG else {
            return WorkflowReopenMetadata()
        }
        guard let fileData = inspected.data else {
            return WorkflowReopenMetadata(outerImageIsUnsafe: true)
        }
        guard PNGMetadata.isPNG(fileData) else {
            return WorkflowReopenMetadata()
        }
        let extracted = PNGMetadata.extractAll(fromPNG: fileData, limits: limits)
        return resolve(safePNGData: fileData, extracted: extracted, limits: limits)
    }

    static func resolve(fileData: Data,
                        limits: ImageSafetyLimits = .runtime) -> WorkflowReopenMetadata {
        switch ImageSafety.inspectData(fileData, limits: limits) {
        case .tooLarge:
            return WorkflowReopenMetadata(outerImageIsUnsafe: true)
        case .notAnImage:
            return WorkflowReopenMetadata()
        case .safe:
            break
        }

        guard PNGMetadata.isPNG(fileData) else {
            return WorkflowReopenMetadata()
        }
        let extracted = PNGMetadata.extractAll(fromPNG: fileData, limits: limits)
        return resolve(safePNGData: fileData, extracted: extracted, limits: limits)
    }

    /// Builds reopen metadata from an already-validated PNG and its single-pass
    /// extracted metadata without re-inspecting or re-scanning chunks.
    static func resolve(safePNGData fileData: Data,
                        extracted: PNGMetadata.ExtractedMetadata,
                        limits: ImageSafetyLimits = .runtime) -> WorkflowReopenMetadata {
        if let editorState = extracted.editorState {
            let validLegacyOriginal = extracted.hasInvalidOriginalOrPrompt ? nil : extracted.originalPNG
            let validPrompt = extracted.hasInvalidOriginalOrPrompt ? nil : extracted.prompt
            let image = ImageSafety.loadImageIfSafe(editorState.baseImagePNG, limits: limits)
                ?? validLegacyOriginal.flatMap { ImageSafety.loadImageIfSafe($0, limits: limits) }
            return WorkflowReopenMetadata(
                cleanOriginalPNG: validLegacyOriginal,
                image: image,
                prompt: validPrompt,
                editorState: editorState
            )
        }
        if !extracted.hasInvalidOriginalOrPrompt,
           let originalPNG = extracted.originalPNG,
           let prompt = extracted.prompt {
            return WorkflowReopenMetadata(
                cleanOriginalPNG: originalPNG,
                image: ImageSafety.loadImageIfSafe(originalPNG, limits: limits),
                prompt: prompt,
                editorState: nil
            )
        }
        // Plain PNG with no (or unusable) metadata: the file itself is the
        // clean baseline. The outer image was already inspected as safe.
        return WorkflowReopenMetadata(
            cleanOriginalPNG: fileData,
            image: nil,
            prompt: nil,
            editorState: nil
        )
    }
}
