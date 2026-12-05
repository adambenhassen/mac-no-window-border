import Foundation

/// The app's log: `~/Library/Logs/macos-no-window-border.log`, opened for appending.
///
/// Both engines write here, in the same format, so a user with a bug report has one file to send
/// whichever engine was running. Opening it is best-effort by design: a log that cannot be opened
/// must not stop the app from changing windows, and a write failure stops the logging and says so
/// once through `NSLog`.
///
/// The log is kept so an issue can be looked into later. A new file is started each day and when
/// one passes `limit`; the finished one is renamed by the time it started
/// (`macos-no-window-border.2026-12-05-074136.log`), gzip-compressed (`zgrep` reads it), and
/// deleted `retention` after its last line. Lines come from any thread and are written as they are
/// said, so the lines of a quit land before the process goes.
final class LogFile {
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/macos-no-window-border.log")
    }

    static let limit: UInt64 = 5 * 1024 * 1024
    static let retention: TimeInterval = 30 * 24 * 60 * 60

    private let url: URL
    private let now: () -> Date
    private let lock = NSLock()
    /// nil once logging has stopped.
    private var handle: FileHandle?
    /// When the live file's first line was written: its name once it is finished, and its day.
    private var startedAt: Date
    /// Compression and pruning, off the writers' threads.
    private let maintenance = DispatchQueue(label: "com.noborder.logfile")

    /// nil means logging is off.
    init?(url: URL = LogFile.defaultURL, now: @escaping () -> Date = Date.init) {
        self.url = url
        self.now = now
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = attributes?[.size] as? UInt64 ?? 0
        startedAt = size > 0 ? attributes?[.creationDate] as? Date ?? now() : now()
        if isFinished(size: size, at: now()) {
            guard moveAside() else { return nil }
            startedAt = now()
        }
        guard let handle = Self.openLive(url) else { return nil }
        self.handle = handle
        let time = now()
        maintenance.async { Self.tidy(next: url, at: time) }
    }

    /// One line, timestamped to the millisecond. Returns false when logging has stopped.
    @discardableResult
    func write(_ line: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var target = handle else { return false }
        let time = now()
        do {
            let size = try target.offset()
            if size == 0 { startedAt = time }
            if isFinished(size: size, at: time) {
                try target.close()
                handle = nil
                guard moveAside(), let next = Self.openLive(url) else { return false }
                target = next
                handle = next
                startedAt = time
            }
            try target.write(contentsOf: Data("\(Self.timestamp(time)) \(line)\n".utf8))
            return true
        } catch {
            NSLog("NoBorder: stopped writing the log: %@", error.localizedDescription)
            handle = nil
            return false
        }
    }

    /// Tests: wait for the compression and pruning queued so far.
    func settle() { maintenance.sync {} }

    /// Past `limit`, or holding an earlier day's lines.
    private func isFinished(size: UInt64, at time: Date) -> Bool {
        size >= Self.limit || (size > 0 && !Calendar.current.isDate(startedAt, inSameDayAs: time))
    }

    /// Rename the live file by the time it started, and queue its compression. False when the
    /// rename failed: logging stops rather than grow one file forever.
    private func moveAside() -> Bool {
        let finished = Self.finishedURL(next: url, startedAt: startedAt)
        guard rename(url.path, finished.path) == 0 else {
            let code = errno
            NSLog("NoBorder: could not move the finished log aside (errno %d): not logging", code)
            return false
        }
        let time = now()
        maintenance.async { [url] in
            Self.compress(finished)
            Self.prune(next: url, at: time)
        }
        return true
    }

    private static func openLive(_ url: URL) -> FileHandle? {
        let path = url.path
        if !FileManager.default.fileExists(atPath: path) {
            guard FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
        }
        guard let handle = FileHandle(forWritingAtPath: path) else { return nil }
        handle.seekToEndOfFile()
        return handle
    }

    /// `macos-no-window-border.2026-12-05-074136.log` beside the live file; `-2`, `-3`… on the
    /// stamp if a file of that name is already there.
    static func finishedURL(next live: URL, startedAt: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let stem = live.deletingPathExtension().lastPathComponent
        let stamp = formatter.string(from: startedAt)
        let directory = live.deletingLastPathComponent()
        var candidate = directory.appendingPathComponent("\(stem).\(stamp).log")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path)
                || FileManager.default.fileExists(atPath: candidate.path + ".gz") {
            candidate = directory.appendingPathComponent("\(stem).\(stamp)-\(counter).log")
            counter += 1
        }
        return candidate
    }

    /// The finished files beside the live one: compressed, not yet compressed, half-compressed.
    static func finishedFiles(next live: URL) -> [URL] {
        let directory = live.deletingLastPathComponent()
        let stem = live.deletingPathExtension().lastPathComponent
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            NSLog("NoBorder: could not list the logs: %@", error.localizedDescription)
            return []
        }
        return names
            .filter { $0 != live.lastPathComponent && $0.hasPrefix(stem + ".") }
            .filter { $0.hasSuffix(".log") || $0.hasSuffix(".log.gz") || $0.hasSuffix(".log.gz-partial") }
            .map { directory.appendingPathComponent($0) }
    }

    /// At launch: drop what a quit left half-compressed, compress what it left uncompressed, and
    /// delete what is past `retention`.
    private static func tidy(next live: URL, at time: Date) {
        for file in finishedFiles(next: live) {
            if file.lastPathComponent.hasSuffix(".gz-partial") {
                remove(file)
            } else if file.pathExtension == "log" {
                compress(file)
            }
        }
        prune(next: live, at: time)
    }

    /// gzip `file` to `file.gz` through a partial file, so a reader never sees half of one, and keep
    /// its modification time: the time of its last line, which `prune` ages it by.
    private static func compress(_ file: URL) {
        let partial = URL(fileURLWithPath: file.path + ".gz-partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil),
              let out = FileHandle(forWritingAtPath: partial.path) else {
            NSLog("NoBorder: could not compress %@: no room for the archive", file.lastPathComponent)
            return
        }
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-c", file.path]
        gzip.standardOutput = out
        do {
            try gzip.run()
            gzip.waitUntilExit()
            try out.close()
            guard gzip.terminationStatus == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: ["gzip status": gzip.terminationStatus])
            }
            let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            if let modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: partial.path)
            }
            try FileManager.default.moveItem(atPath: partial.path, toPath: file.path + ".gz")
            try FileManager.default.removeItem(at: file)
        } catch {
            NSLog("NoBorder: could not compress %@: %@", file.lastPathComponent, String(describing: error))
            remove(partial)
        }
    }

    /// Delete the finished files whose last line is older than `retention`.
    private static func prune(next live: URL, at time: Date) {
        for file in finishedFiles(next: live) where !file.lastPathComponent.hasSuffix(".gz-partial") {
            let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if let modified, time.timeIntervalSince(modified) > retention { remove(file) }
        }
    }

    private static func remove(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            NSLog("NoBorder: could not delete %@: %@", file.lastPathComponent, error.localizedDescription)
        }
    }

    /// "2026-12-05 07:41:21.042".
    private static func timestamp(_ time: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.string(from: time)
    }
}
