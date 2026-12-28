import Darwin
import Foundation

enum UniqueFileURLLogic {
    static let defaultMaxWriteAttempts = 1_000

    static func candidateURL(forProposedName name: String,
                             in directory: URL,
                             attempt: Int) -> URL {
        let baseName = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension

        let fileName: String
        if attempt <= 1 {
            fileName = name
        } else {
            let suffix = "_\(attempt)"
            if ext.isEmpty {
                fileName = baseName + suffix
            } else {
                fileName = baseName + suffix + "." + ext
            }
        }

        return directory.appendingPathComponent(fileName)
    }

    static func uniqueURL(forProposedName name: String,
                          in directory: URL,
                          fileExists: (String) -> Bool) -> URL {
        var attempt = 1
        while true {
            let url = candidateURL(forProposedName: name, in: directory, attempt: attempt)
            if !fileExists(url.path) {
                return url
            }
            attempt += 1
        }
    }

    /// Atomically creates a brand-new file in `directory` without overwriting any
    /// pre-existing or concurrently created file. Retries with suffixed filenames
    /// (`_2`, `_3`, ...) on `EEXIST` up to `maxAttempts`, returning the actual
    /// written URL.
    static func writeUniqueFile(_ data: Data,
                                proposedName: String,
                                preferredURL: URL? = nil,
                                in directory: URL,
                                fileManager: FileManager = .default,
                                maxAttempts: Int = defaultMaxWriteAttempts,
                                beforeClaim: ((URL) throws -> Void)? = nil,
                                renameExclusive: ((_ sourcePath: String, _ destinationPath: String) -> Int32)? = nil,
                                hardLink: ((_ sourcePath: String, _ destinationPath: String) -> Int32)? = nil,
                                directWrite: ((_ data: Data, _ destination: URL) throws -> Void)? = nil) throws -> URL {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let tempURL = directory.appendingPathComponent(".zoomies-tmp-\(UUID().uuidString)")
        var tempRemoved = false
        // Set up before writing, so a full disk leaves no hidden partial file.
        defer {
            if !tempRemoved {
                try? fileManager.removeItem(at: tempURL)
            }
        }
        try data.write(to: tempURL, options: .withoutOverwriting)

        let resolvedRenameExcl = renameExclusive ?? { source, dest in
            Darwin.renamex_np(source, dest, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
        let resolvedHardLink = hardLink ?? { source, dest in
            Darwin.link(source, dest) == 0 ? 0 : errno
        }
        let resolvedDirectWrite = directWrite ?? { bytes, dest in
            try bytes.write(to: dest, options: .withoutOverwriting)
        }

        var triedPreferredPath: String?
        if let preferredURL,
           preferredURL.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
            triedPreferredPath = preferredURL.standardizedFileURL.path
            try beforeClaim?(preferredURL)
            if try claimDestination(preferredURL,
                                    fromTempURL: tempURL,
                                    tempRemoved: &tempRemoved,
                                    data: data,
                                    fileManager: fileManager,
                                    renameExclusive: resolvedRenameExcl,
                                    hardLink: resolvedHardLink,
                                    directWrite: resolvedDirectWrite) {
                return preferredURL
            }
        }

        let limit = max(1, maxAttempts)
        for attempt in 1...limit {
            let candidate = candidateURL(forProposedName: proposedName, in: directory, attempt: attempt)
            if candidate.standardizedFileURL.path == triedPreferredPath {
                continue
            }
            if fileManager.fileExists(atPath: candidate.path) {
                continue
            }
            try beforeClaim?(candidate)
            if try claimDestination(candidate,
                                    fromTempURL: tempURL,
                                    tempRemoved: &tempRemoved,
                                    data: data,
                                    fileManager: fileManager,
                                    renameExclusive: resolvedRenameExcl,
                                    hardLink: resolvedHardLink,
                                    directWrite: resolvedDirectWrite) {
                return candidate
            }
        }

        throw NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteFileExistsError,
            userInfo: [NSLocalizedDescriptionKey: "Could not find an available filename for \(proposedName)."]
        )
    }

    /// Atomically moves an existing file at `sourceURL` to an unused filename
    /// in `directory` without overwriting any pre-existing or concurrently
    /// created file. Uses `renamex_np(..., RENAME_EXCL)` with fallback to
    /// `Darwin.link` + unlink when `RENAME_EXCL` is unsupported.
    static func moveFileUniquely(from sourceURL: URL,
                                 proposedName: String,
                                 preferredURL: URL? = nil,
                                 in directory: URL,
                                 fileManager: FileManager = .default,
                                 maxAttempts: Int = defaultMaxWriteAttempts,
                                 beforeClaim: ((URL) throws -> Void)? = nil) throws -> URL {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        func tryMoveExclusive(to destination: URL) throws -> Bool {
            if Darwin.renamex_np(sourceURL.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
                return true
            }
            let err = errno
            if err == EEXIST {
                return false
            }
            if err == ENOTSUP || err == EOPNOTSUPP || err == ENOSYS || err == EINVAL {
                if Darwin.link(sourceURL.path, destination.path) == 0 {
                    try? fileManager.removeItem(at: sourceURL)
                    return true
                }
                let linkErr = errno
                if linkErr == EEXIST {
                    return false
                }
                if linkErr == ENOTSUP || linkErr == EOPNOTSUPP || linkErr == EPERM || linkErr == ENOSYS || linkErr == EXDEV {
                    do {
                        try fileManager.moveItem(at: sourceURL, to: destination)
                        return true
                    } catch let nsError as NSError
                        where nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteFileExistsError {
                        return false
                    } catch let posixError as POSIXError where posixError.code == .EEXIST {
                        return false
                    }
                }
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(linkErr),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(linkErr))]
                )
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
            )
        }

        var triedPreferredPath: String?
        if let preferredURL,
           preferredURL.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL {
            triedPreferredPath = preferredURL.standardizedFileURL.path
            try beforeClaim?(preferredURL)
            if try tryMoveExclusive(to: preferredURL) {
                return preferredURL
            }
        }

        let limit = max(1, maxAttempts)
        for attempt in 1...limit {
            let candidate = candidateURL(forProposedName: proposedName, in: directory, attempt: attempt)
            if candidate.standardizedFileURL.path == triedPreferredPath {
                continue
            }
            if fileManager.fileExists(atPath: candidate.path) {
                continue
            }
            try beforeClaim?(candidate)
            if try tryMoveExclusive(to: candidate) {
                return candidate
            }
        }

        throw NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteFileExistsError,
            userInfo: [NSLocalizedDescriptionKey: "Could not find an available filename for \(proposedName)."]
        )
    }

    /// Publishes `tempURL` at `destination` atomically without overwriting an
    /// existing file. Prefers `renamex_np(..., RENAME_EXCL)` (atomic, zero extra
    /// disk space), then falls back to `Darwin.link`, and if the volume rejects
    /// both, removes `tempURL` first before falling back to `withoutOverwriting`
    /// so peak disk usage is never doubled.
    private static func claimDestination(_ destination: URL,
                                         fromTempURL tempURL: URL,
                                         tempRemoved: inout Bool,
                                         data: Data,
                                         fileManager: FileManager,
                                         renameExclusive: (String, String) -> Int32,
                                         hardLink: (String, String) -> Int32,
                                         directWrite: (Data, URL) throws -> Void) throws -> Bool {
        if !tempRemoved {
            let renameErr = renameExclusive(tempURL.path, destination.path)
            if renameErr == 0 {
                tempRemoved = true
                return true
            }
            if renameErr == EEXIST {
                return false
            }
            if renameErr == ENOTSUP || renameErr == EOPNOTSUPP || renameErr == ENOSYS || renameErr == EINVAL {
                let linkErr = hardLink(tempURL.path, destination.path)
                if linkErr == 0 {
                    try? fileManager.removeItem(at: tempURL)
                    tempRemoved = true
                    return true
                }
                if linkErr == EEXIST {
                    return false
                }
                if linkErr == ENOTSUP || linkErr == EOPNOTSUPP || linkErr == EPERM || linkErr == ENOSYS || linkErr == EXDEV {
                    // Remove the staged temp file BEFORE writing directly so we
                    // never hold two full copies on a volume rejecting rename/link.
                    try? fileManager.removeItem(at: tempURL)
                    tempRemoved = true
                } else {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(linkErr),
                        userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(linkErr))]
                    )
                }
            } else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(renameErr),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(renameErr))]
                )
            }
        }

        do {
            try directWrite(data, destination)
            return true
        } catch let nsError as NSError
            where nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteFileExistsError {
            return false
        } catch let posixError as POSIXError where posixError.code == .EEXIST {
            return false
        }
    }
}
