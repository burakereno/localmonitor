import Darwin
import Foundation

actor ProjectLogReader {
    private struct Signature: Equatable {
        let size: Int
        let modified: Date
        let fileNumber: UInt64
    }

    private var lastRead: (url: URL, signature: Signature, lines: [String])?

    func lines(at url: URL) -> [String]? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date,
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        let signature = Signature(size: size.intValue, modified: modified, fileNumber: number.uint64Value)
        if let lastRead, lastRead.url == url, lastRead.signature == signature { return lastRead.lines }
        let lines = ProjectProcessManager.logLines(at: url)
        lastRead = (url, signature, lines)
        return lines
    }

    func rotateLargeLogs(at urls: [URL]) async {
        for url in urls {
            guard !Task.isCancelled else { return }
            await rotateIfNeeded(at: url)
        }
    }

    private func rotateIfNeeded(at url: URL) async {
        var info = stat()
        guard lstat(url.path, &info) == 0, ProjectProcessManager.isOwnedLog(info),
              info.st_size > ProjectProcessManager.maximumLogBytes else { return }
        let source = open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard source >= 0 else { return }
        defer { close(source) }
        var opened = stat()
        guard fstat(source, &opened) == 0, Self.sameFile(opened, info) else { return }

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".rotate-\(UUID().uuidString)")
        // APFS can snapshot the open descriptor without rewriting every byte of a busy log.
        if fclonefileat(source, AT_FDCWD, temporary.path, UInt32(CLONE_NOOWNERCOPY)) != 0 {
            guard copySnapshot(source, opened: opened, to: temporary) else { return }
        }
        defer { unlink(temporary.path) }
        var archive = stat()
        guard lstat(temporary.path, &archive) == 0, ProjectProcessManager.isOwnedLog(archive),
              archive.st_size == opened.st_size, chmod(temporary.path, 0o600) == 0 else { return }
        let previous = url.deletingPathExtension().appendingPathExtension("previous.log")

        // Launch, Clear, and Remove can run during the copy. Commit on their actor
        // only if the live file still matches the snapshot that was copied.
        let snapshot = opened
        let rotated = await MainActor.run {
            var current = stat()
            guard !Task.isCancelled, lstat(url.path, &current) == 0, Self.sameFile(current, snapshot),
                  rename(temporary.path, previous.path) == 0 else { return false }
            return ftruncate(source, 0) == 0
        }
        if rotated, lastRead?.url == url { lastRead = nil }
    }

    private func copySnapshot(_ source: Int32, opened: stat, to temporary: URL) -> Bool {
        let output = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard output >= 0 else { return false }
        var complete = false
        defer {
            close(output)
            if !complete { unlink(temporary.path) }
        }
        // Bound the copy to the original size even if a server is continuously appending.
        var remaining = opened.st_size
        while remaining > 0 {
            guard !Task.isCancelled else { return false }
            let transferred = sendLogChunk(from: source, to: output, bytes: min(Int(remaining), 256 * 1_024))
            guard transferred > 0 else { return false }
            remaining -= off_t(transferred)
        }
        complete = true
        return true
    }

    private func sendLogChunk(from source: Int32, to output: Int32, bytes: Int) -> Int {
        var buffer = [UInt8](repeating: 0, count: bytes)
        let count = read(source, &buffer, bytes)
        guard count > 0, write(output, buffer, count) == count else { return 0 }
        return count
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && ProjectProcessManager.isOwnedLog(a) && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }
}

enum LogRedaction {
    static func redact(_ text: String) -> String {
        let rules = [
            (#"(?i)\b(?:bearer|basic)\s+\S+"#, "[redacted]"),
            (#"(?i)(\b[a-z][a-z0-9+.-]{0,32}://)[^/\s@]+@"#, "$1[redacted]@"),
            (#"(?i)(\b[\w.-]{0,128}(?:password|passwd|token|secret|api[-_]?key|private[-_]?key|authorization|cookie)[\w.-]{0,128}["']?\s*[:=]\s*)[^\r\n]+"#, "$1[redacted]"),
            (#"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?(?:-----END [^-]*PRIVATE KEY-----|$)"#, "[redacted]")
        ]
        return rules.reduce(text) { result, pair in
            result.replacingOccurrences(of: pair.0, with: pair.1, options: .regularExpression)
        }
    }
}
