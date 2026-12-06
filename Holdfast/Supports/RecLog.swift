//
//  RecLog.swift
//  Holdfast
//

import Foundation

/// Appends one line per event to ~/Library/Logs/Holdfast/recordings.log, so what happened to a recording's
/// tracks can be read afterwards. Also printed.
enum RecLog {
    private static let queue = DispatchQueue(label: "reclog")
    private static let maxFileBytes: Int64 = 5 * 1024 * 1024
    /// The log file, also for the "Open Recordings Log" button
    static let url: URL? = {
        guard let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/Holdfast", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("recordings.log")
    }()
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func write(_ message: String) {
        print(message)
        let now = Date()
        queue.async {
            guard let url = url, let data = "\(stamp.string(from: now)) \(message)\n".data(using: .utf8) else { return }
            rotateIfNeeded(at: url)
            append(data, to: url)
        }
    }

    private static func rotateIfNeeded(at url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_size >= maxFileBytes else { return }
        let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".1")
        _ = rename(url.path, backup.path)
    }

    private static func append(_ data: Data, to url: URL) {
        var fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd < 0 {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        }
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    /// Returns when every line written so far is in the file. For quitting, which would otherwise drop the last
    /// lines, those that say where the recording was saved among them.
    static func flush() {
        queue.sync {}
    }
}
