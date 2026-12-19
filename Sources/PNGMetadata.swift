import Foundation
import zlib

/// Embeds and extracts Zoomies round-trip metadata in PNG text chunks so a
/// saved screenshot can carry its clean (pre-note) original plus the prompt
/// text that was burned onto it.
///
/// We manipulate PNG chunks directly instead of going through ImageIO's
/// `kCGImagePropertyPNGDictionary`: that dictionary only round-trips a fixed set
/// of standard tEXt keywords (Title, Author, Description, ...) and cannot write
/// the custom keywords this feature needs. The payloads are stored in
/// uncompressed `iTXt` chunks, which are UTF-8 safe.
enum PNGMetadata {
    /// Keyword for the base64-encoded clean original PNG.
    static let originalPNGKeyword = "Zoomies-OriginalPNG-v1"
    /// Keyword for the UTF-8 prompt text.
    static let promptKeyword = "Zoomies-Prompt-v1"
    /// Keyword for the JSON-encoded editable canvas state.
    static let editorStateKeyword = "Zoomies-EditorState-v1"
    /// Keyword for the JSON-encoded text + ink of a drawn note.
    static let inkNoteKeyword = "Zoomies-Note-v2"
    /// Notes from the retired text-and-ink editor. Still stripped on save, but
    /// no longer opened as notes: those PNGs reopen as plain images.
    static let legacyInkNoteKeyword = "Zoomies-InkNote-v1"
    static let maximumInkNoteChunkBytes = 16 * 1024 * 1024

    struct ExtractedMetadata {
        var originalPNG: Data?
        var prompt: String?
        var editorState: EditorCanvasState?
        var inkNote: InkNoteDocument?
        /// True when an `originalPNG` or `prompt` chunk was present and failed
        /// validation or safety checks.
        var hasInvalidOriginalOrPrompt = false
    }

    private static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let iTXtTypeCode: UInt32 = 0x6954_5874 // "iTXt"
    private static let iendTypeCode: UInt32 = 0x4945_4E44 // "IEND"
    private static let ihdrTypeCode: UInt32 = 0x4948_4452 // "IHDR"

    private static let originalPNGKeywordBytes = Array(originalPNGKeyword.utf8)
    private static let promptKeywordBytes = Array(promptKeyword.utf8)
    private static let editorStateKeywordBytes = Array(editorStateKeyword.utf8)
    private static let inkNoteKeywordBytes = Array(inkNoteKeyword.utf8)
    private static let legacyInkNoteKeywordBytes = Array(legacyInkNoteKeyword.utf8)
    private static let zoomiesKeywordBytes = [
        originalPNGKeywordBytes,
        promptKeywordBytes,
        editorStateKeywordBytes,
        inkNoteKeywordBytes,
        legacyInkNoteKeywordBytes
    ]

    /// Inserts the original PNG bytes and prompt as `iTXt` chunks just before
    /// `IEND`. Returns nil if either input is not a PNG, or the input PNG is
    /// malformed.
    static func embed(intoPNG pngData: Data,
                      originalPNG: Data,
                      prompt: String,
                      editorState: EditorCanvasState? = nil) -> Data? {
        guard hasPNGSignature(pngData), isPNG(originalPNG) else { return nil }
        guard let iendStart = indexOfChunk(type: iendTypeCode, in: pngData) else { return nil }

        let originalChunk = makeITXtChunk(keyword: originalPNGKeyword, text: originalPNG.base64EncodedData())
        let promptChunk = makeITXtChunk(keyword: promptKeyword, text: Data(prompt.utf8))
        let editorStateChunk = encodeEditorState(editorState).map { makeITXtChunk(keyword: editorStateKeyword, text: $0) }

        var result = Data()
        result.reserveCapacity(pngData.count + originalChunk.count + promptChunk.count + (editorStateChunk?.count ?? 0))
        appendStrippingZoomiesChunks(from: pngData, upTo: iendStart, into: &result)
        result.append(originalChunk)
        result.append(promptChunk)
        if let editorStateChunk {
            result.append(editorStateChunk)
        }
        result.append(pngData[iendStart..<pngData.endIndex])
        return result
    }

    /// Embeds `editorState` (and an optional non-empty `prompt`) without writing
    /// a redundant `Zoomies-OriginalPNG-v1` chunk, since `editorState` already
    /// carries the clean `baseImagePNG` and annotations.
    static func embed(intoPNG pngData: Data,
                      editorState: EditorCanvasState,
                      prompt: String? = nil) -> Data? {
        guard let editorStateText = encodeEditorState(editorState) else { return nil }
        return embed(intoPNG: pngData, editorStateJSON: editorStateText, prompt: prompt)
    }

    /// Embeds already-encoded `editorStateJSON` (and an optional non-empty
    /// `prompt`) without writing a redundant `Zoomies-OriginalPNG-v1` chunk.
    static func embed(intoPNG pngData: Data,
                      editorStateJSON: Data,
                      prompt: String? = nil) -> Data? {
        guard hasPNGSignature(pngData) else { return nil }
        guard let iendStart = indexOfChunk(type: iendTypeCode, in: pngData) else { return nil }

        let promptChunk = prompt.flatMap { $0.isEmpty ? nil : makeITXtChunk(keyword: promptKeyword, text: Data($0.utf8)) }
        let editorStateChunk = makeITXtChunk(keyword: editorStateKeyword, text: editorStateJSON)
        var result = Data()
        result.reserveCapacity(pngData.count + (promptChunk?.count ?? 0) + editorStateChunk.count)
        appendStrippingZoomiesChunks(from: pngData, upTo: iendStart, into: &result)
        if let promptChunk {
            result.append(promptChunk)
        }
        result.append(editorStateChunk)
        result.append(pngData[iendStart..<pngData.endIndex])
        return result
    }

    /// Returns JSON-encoded `editorState` only when it passes `isSafeToRestore`
    /// and its serialized `Zoomies-EditorState-v1` iTXt chunk payload fits within
    /// `limits.maxEditorStateChunkBytes` so reopening is guaranteed to accept it.
    static func validatedEditorStateJSON(_ editorState: EditorCanvasState,
                                         limits: ImageSafetyLimits = .runtime) -> Data? {
        guard editorState.isSafeToRestore(limits: limits),
              let json = encodeEditorState(editorState),
              iTXtPayloadLength(keyword: editorStateKeyword, textBytesCount: json.count) <= limits.maxEditorStateChunkBytes else {
            return nil
        }
        return json
    }

    /// True when `originalPNG` is safe and its base64 `Zoomies-OriginalPNG-v1`
    /// iTXt chunk payload fits within `limits.maxOriginalPNGChunkBytes`.
    static func isSafeOriginalChunk(_ originalPNG: Data,
                                    limits: ImageSafetyLimits = .runtime) -> Bool {
        guard originalPNG.count <= limits.maxEmbeddedImageBytes,
              ImageSafety.isSafePNG(originalPNG, limits: limits) else {
            return false
        }
        let base64Bytes = ((originalPNG.count + 2) / 3) * 4
        return iTXtPayloadLength(keyword: originalPNGKeyword, textBytesCount: base64Bytes) <= limits.maxOriginalPNGChunkBytes
    }

    private static func iTXtPayloadLength(keyword: String, textBytesCount: Int) -> Int {
        keyword.utf8.count + 5 + textBytesCount
    }

    /// Scans PNG chunks once and extracts every Zoomies metadata chunk present.
    static func extractAll(fromPNG pngData: Data,
                           limits: ImageSafetyLimits = .runtime) -> ExtractedMetadata {
        var result = ExtractedMetadata()
        guard hasPNGSignature(pngData) else { return result }

        var cursor = pngData.startIndex + 8
        var hasOversizedEditorState = false
        var seenInkNote = false

        while let chunk = nextChunk(in: pngData, cursor: &cursor) {
            guard chunk.type == iTXtTypeCode else { continue }
            if isKeyword(originalPNGKeywordBytes, in: chunk.payload) {
                if let decoded = validatedOriginal(chunk.payload, limits: limits) {
                    result.originalPNG = decoded
                } else {
                    result.hasInvalidOriginalOrPrompt = true
                    result.originalPNG = nil
                }
            } else if isKeyword(promptKeywordBytes, in: chunk.payload) {
                if chunk.payload.count <= limits.maxPromptChunkBytes,
                   let text = parseITXt(chunk.payload),
                   text.count <= limits.maxPromptLength {
                    result.prompt = text
                } else {
                    result.hasInvalidOriginalOrPrompt = true
                    result.prompt = nil
                }
            } else if isKeyword(editorStateKeywordBytes, in: chunk.payload) {
                guard chunk.payload.count <= limits.maxEditorStateChunkBytes else {
                    hasOversizedEditorState = true
                    result.editorState = nil
                    continue
                }
                if !hasOversizedEditorState, let payloadBytes = parseITXtPayloadBytes(chunk.payload) {
                    result.editorState = decodeEditorState(payloadBytes, limits: limits)
                }
            } else if !seenInkNote, isKeyword(inkNoteKeywordBytes, in: chunk.payload) {
                seenInkNote = true
                if chunk.payload.count <= maximumInkNoteChunkBytes,
                   let payloadBytes = parseITXtPayloadBytes(chunk.payload),
                   let document = try? JSONDecoder().decode(InkNoteDocument.self, from: payloadBytes),
                   document.isSafeToRestore {
                    result.inkNote = document
                }
            }
        }

        return result
    }

    /// Extracts the embedded clean original and prompt. Returns nil for non-PNG
    /// input, when either chunk is missing, or when a chunk/original image
    /// exceeds safety limits.
    static func extract(fromPNG pngData: Data,
                        limits: ImageSafetyLimits = .runtime) -> (originalPNG: Data, prompt: String)? {
        guard hasPNGSignature(pngData) else { return nil }

        var original: Data?
        var prompt: String?
        var cursor = pngData.startIndex + 8
        while let chunk = nextChunk(in: pngData, cursor: &cursor) {
            guard chunk.type == iTXtTypeCode else { continue }
            if isKeyword(originalPNGKeywordBytes, in: chunk.payload) {
                guard let decoded = validatedOriginal(chunk.payload, limits: limits) else { return nil }
                original = decoded
            } else if isKeyword(promptKeywordBytes, in: chunk.payload) {
                guard chunk.payload.count <= limits.maxPromptChunkBytes,
                      let text = parseITXt(chunk.payload), text.count <= limits.maxPromptLength else { return nil }
                prompt = text
            }
        }
        guard let original, let prompt else { return nil }
        return (original, prompt)
    }

    private struct Chunk {
        let type: UInt32
        let payload: Data
    }

    /// Iterates complete chunks only, and never reads past IEND. A truncated
    /// tail retains the complete metadata preceding it, as in earlier files.
    private static func nextChunk(in data: Data, cursor: inout Int) -> Chunk? {
        let endIndex = data.endIndex
        guard cursor + 8 <= endIndex,
              let length = readUInt32(data, at: cursor),
              let type = readUInt32(data, at: cursor + 4) else { return nil }
        let dataStart = cursor + 8
        let len = Int(length)
        let payloadEnd = dataStart + len
        guard payloadEnd <= endIndex, payloadEnd + 4 <= endIndex else { return nil }
        cursor = type == iendTypeCode ? endIndex : payloadEnd + 4
        return Chunk(type: type, payload: data[dataStart..<payloadEnd])
    }

    private static func validatedOriginal(_ payload: Data, limits: ImageSafetyLimits) -> Data? {
        guard payload.count <= limits.maxOriginalPNGChunkBytes,
              let payloadBytes = parseITXtPayloadBytes(payload),
              let decoded = Data(base64Encoded: payloadBytes),
              ImageSafety.isSafePNG(decoded, limits: limits),
              decoded.count <= limits.maxEmbeddedImageBytes else { return nil }
        return decoded
    }

    static func extractEditorState(fromPNG pngData: Data,
                                   limits: EditorCanvasState.SafetyLimits = .runtime) -> EditorCanvasState? {
        guard hasPNGSignature(pngData) else { return nil }
        var editorState: EditorCanvasState?
        var cursor = pngData.startIndex + 8
        while let chunk = nextChunk(in: pngData, cursor: &cursor) {
            guard chunk.type == iTXtTypeCode,
                  isKeyword(editorStateKeywordBytes, in: chunk.payload) else { continue }
            guard chunk.payload.count <= limits.maxEditorStateChunkBytes else { return nil }
            if let payloadBytes = parseITXtPayloadBytes(chunk.payload) {
                editorState = decodeEditorState(payloadBytes, limits: limits)
            }
        }
        return editorState
    }

    /// Replaces any Zoomies chunks with the editable note, so the PNG reopens
    /// in the note flow. Validates the document and the serialized iTXt chunk
    /// size against `maxChunkBytes` so we never write a note our own reader
    /// would reject.
    static func embed(intoPNG pngData: Data,
                      inkNote: InkNoteDocument,
                      maxChunkBytes: Int = maximumInkNoteChunkBytes) -> Data? {
        guard hasPNGSignature(pngData),
              inkNote.isSafeToRestore,
              let iendStart = indexOfChunk(type: iendTypeCode, in: pngData),
              let json = try? JSONEncoder().encode(inkNote),
              iTXtPayloadLength(keyword: inkNoteKeyword, textBytesCount: json.count) <= maxChunkBytes else { return nil }
        let noteChunk = makeITXtChunk(keyword: inkNoteKeyword, text: json)
        var result = Data()
        result.reserveCapacity(pngData.count + noteChunk.count)
        appendStrippingZoomiesChunks(from: pngData, upTo: iendStart, into: &result)
        result.append(noteChunk)
        result.append(pngData[iendStart..<pngData.endIndex])
        return result
    }

    static func extractInkNote(fromPNG pngData: Data) -> InkNoteDocument? {
        guard hasPNGSignature(pngData) else { return nil }
        var cursor = pngData.startIndex + 8
        while let chunk = nextChunk(in: pngData, cursor: &cursor) {
            guard chunk.type == iTXtTypeCode,
                  isKeyword(inkNoteKeywordBytes, in: chunk.payload) else { continue }
            guard chunk.payload.count <= maximumInkNoteChunkBytes,
                  let payloadBytes = parseITXtPayloadBytes(chunk.payload),
                  let document = try? JSONDecoder().decode(InkNoteDocument.self, from: payloadBytes),
                  document.isSafeToRestore else { return nil }
            return document
        }
        return nil
    }

    /// True when the data starts with the 8-byte PNG signature.
    static func isPNG(_ data: Data) -> Bool {
        hasPNGSignature(data)
    }

    // MARK: - Chunk building

    /// `text` must already be UTF-8 bytes (base64 and JSON output both are).
    private static func makeITXtChunk(keyword: String, text: Data) -> Data {
        var payload = Data()
        payload.reserveCapacity(keyword.utf8.count + 5 + text.count)
        payload.append(contentsOf: keyword.utf8)
        payload.append(0x00) // keyword null separator
        payload.append(0x00) // compression flag: uncompressed
        payload.append(0x00) // compression method
        payload.append(0x00) // empty language tag, terminated
        payload.append(0x00) // empty translated keyword, terminated
        payload.append(text)
        return assembleChunk(type: "iTXt", payload: payload)
    }

    /// JSON-encoded state; `JSONEncoder` always produces UTF-8.
    private static func encodeEditorState(_ editorState: EditorCanvasState?) -> Data? {
        guard let editorState else { return nil }
        return try? JSONEncoder().encode(editorState)
    }

    private static func decodeEditorState(_ data: Data,
                                          limits: EditorCanvasState.SafetyLimits = .runtime) -> EditorCanvasState? {
        guard let state = try? JSONDecoder().decode(EditorCanvasState.self, from: data),
              state.isSafeToRestore(limits: limits) else {
            return nil
        }
        return state
    }

    /// Reads width/height from the IHDR chunk without allocating a bitmap.
    static func pixelDimensions(ofPNG data: Data) -> (width: Int, height: Int)? {
        // Signature + IHDR length/type + width/height fit in the first 24 bytes.
        guard hasPNGSignature(data), data.count >= 24 else { return nil }
        let start = data.startIndex
        guard readUInt32(data, at: start + 12) == ihdrTypeCode,
              let width = readUInt32(data, at: start + 16),
              let height = readUInt32(data, at: start + 20),
              width > 0,
              height > 0 else {
            return nil
        }
        return (Int(width), Int(height))
    }

    private static func isKeyword(_ keywordBytes: [UInt8], in payload: Data) -> Bool {
        let count = keywordBytes.count
        guard payload.count > count else { return false }
        let start = payload.startIndex
        let keywordEnd = start + count
        return payload[start..<keywordEnd].elementsEqual(keywordBytes) && payload[keywordEnd] == 0
    }

    private static func assembleChunk(type: String, payload: Data) -> Data {
        var chunk = Data()
        chunk.reserveCapacity(payload.count + 12)
        chunk.append(contentsOf: bigEndianBytes(UInt32(payload.count)))
        chunk.append(contentsOf: type.utf8)
        chunk.append(payload)
        // The CRC covers the chunk type and payload, not the length.
        let crc = crc32(chunk[(chunk.startIndex + 4)...])
        chunk.append(contentsOf: bigEndianBytes(crc))
        return chunk
    }

    // MARK: - Chunk parsing

    /// Parses an uncompressed `iTXt` chunk payload and returns its text byte
    /// slice without copying or converting through `String`.
    static func parseITXtPayloadBytes<Bytes: RandomAccessCollection>(_ data: Bytes) -> Bytes.SubSequence?
        where Bytes.Element == UInt8, Bytes.Index == Int {
        guard let keywordNull = data.firstIndex(of: 0x00),
              String(bytes: data[data.startIndex..<keywordNull], encoding: .utf8) != nil else {
            return nil
        }

        var cursor = keywordNull + 1
        guard cursor + 2 <= data.endIndex else { return nil }
        let compressionFlag = data[cursor]
        cursor += 2 // skip compression flag + method
        guard compressionFlag == 0 else { return nil } // we only write uncompressed

        guard let languageNull = data[cursor..<data.endIndex].firstIndex(of: 0x00) else { return nil }
        cursor = languageNull + 1
        guard let translatedNull = data[cursor..<data.endIndex].firstIndex(of: 0x00) else { return nil }
        cursor = translatedNull + 1

        return data[cursor..<data.endIndex]
    }

    /// Parses an uncompressed `iTXt` chunk payload and returns its text.
    /// Accepts a slice with any start index; returns nil for compressed,
    /// empty, or truncated payloads.
    static func parseITXt(_ data: ArraySlice<UInt8>) -> String? {
        guard let payloadBytes = parseITXtPayloadBytes(data) else { return nil }
        return String(bytes: payloadBytes, encoding: .utf8)
    }

    static func parseITXt(_ data: Data) -> String? {
        guard let payloadBytes = parseITXtPayloadBytes(data) else { return nil }
        return String(data: payloadBytes, encoding: .utf8)
    }

    private static func indexOfChunk(type targetType: UInt32, in data: Data) -> Int? {
        var index = data.startIndex + 8
        let endIndex = data.endIndex
        while index + 8 <= endIndex {
            guard let length = readUInt32(data, at: index),
                  let type = readUInt32(data, at: index + 4) else { return nil }
            let dataStart = index + 8
            let len = Int(length)
            guard dataStart + len + 4 <= endIndex else { return nil }
            if type == targetType {
                return index
            }
            index = dataStart + len + 4
        }
        return nil
    }

    /// Appends every chunk before `iendStart` except `iTXt` chunks whose
    /// keyword is a Zoomies keyword. Matching is on the keyword alone, so
    /// compressed or malformed Zoomies chunks are stripped too rather than left
    /// behind next to the fresh ones.
    private static func appendStrippingZoomiesChunks(from data: Data, upTo iendStart: Int, into result: inout Data) {
        let start = data.startIndex
        guard iendStart - start >= 8 else {
            result.append(data[start..<iendStart])
            return
        }

        var runStart = start
        var index = start + 8
        while index + 8 <= iendStart {
            guard let length = readUInt32(data, at: index),
                  let type = readUInt32(data, at: index + 4) else { break }
            let dataStart = index + 8
            let len = Int(length)
            let chunkEnd = dataStart + len + 4
            guard chunkEnd <= iendStart else { break }

            let shouldSkip: Bool
            if type == iTXtTypeCode {
                let payload = data[dataStart..<(dataStart + len)]
                shouldSkip = zoomiesKeywordBytes.contains { isKeyword($0, in: payload) }
            } else {
                shouldSkip = false
            }

            if shouldSkip {
                if runStart < index {
                    result.append(data[runStart..<index])
                }
                runStart = chunkEnd
            }
            index = chunkEnd
        }

        if runStart < index {
            result.append(data[runStart..<index])
        }
    }

    // MARK: - Bytes & CRC

    private static func hasPNGSignature(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let start = data.startIndex
        return data[start..<(start + 8)].elementsEqual(signature)
    }

    /// Big-endian read at an absolute index; works on `Data` and slices.
    private static func readUInt32(_ data: Data, at index: Int) -> UInt32? {
        guard index >= data.startIndex, index + 4 <= data.endIndex else { return nil }
        return (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }

    private static func bigEndianBytes(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    private static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { buffer in
            UInt32(zlib.crc32(0, buffer.bindMemory(to: Bytef.self).baseAddress, uInt(buffer.count)))
        }
    }
}
