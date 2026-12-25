// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

enum LogFile {
    /// Multiple processes can write the same log. O_APPEND avoids the seek/write race.
    static func append(_ data: Data, to path: String, truncateAbove limit: Int64? = nil) -> Bool {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
        do {
            if let limit, info.st_size > limit {
                // Keep the last log intact if the replacement cannot be written.
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            } else {
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            }
            return true
        } catch {
            return false
        }
    }

    /// Replace the previous backup atomically. A failed rename must preserve both files.
    static func rotateIfNeeded(path: String, limit: Int64) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= limit else { return false }
        return Darwin.rename(path, path + ".1") == 0
    }
}
