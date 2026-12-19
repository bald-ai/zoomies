import Darwin
import Foundation

/// Reads fresh filesystem attributes on each check, including for URLs with
/// cached resource values. A different inode or an in-place edit invalidates
/// an earlier copy of a file. Ignore status-change time because Finder tags
/// and other extended attributes can change it without touching the contents.
struct WorkflowFileVersion: Equatable {
    private let device: dev_t
    private let inode: ino_t
    private let length: off_t
    private let createdSeconds: Int
    private let createdNanoseconds: Int
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int

    init?(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        length = info.st_size
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
    }

    func matches(_ url: URL) -> Bool {
        WorkflowFileVersion(at: url) == self
    }
}
