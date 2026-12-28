import Foundation
import Darwin

/// Copies a file or folder, with real progress and a cancel that takes effect
/// at once, to places that may refuse everything but the data (network shares).
///
/// `FileManager.copyItem` cannot report how far it has got and cannot be
/// stopped once started, and it also copies metadata (extended attributes,
/// flags, ACLs) that some shares reject — a Samba share answers "Operation not
/// permitted" and the copy fails *after* creating a file of size zero. So the
/// data is copied here, in pieces, counting every byte written and looking at
/// `shouldCancel` between pieces; the modification date, the download marker
/// and (best effort) the other metadata follow once the data is safely there.
public enum ResilientCopy {
    /// Piece size: big enough for speed on a fast disk, small enough that a
    /// slow share is asked for something it can answer in well under a second.
    private static let chunkSize = 4 << 20

    /// Copies `source` to `destination` (file, folder or symlink).
    ///
    /// - Parameters:
    ///   - progress: Called with the bytes copied so far (whole tree), at most
    ///     about twenty times a second, and once more at the end.
    ///   - shouldCancel: Polled between pieces. When it returns true the copy
    ///     stops, what was written is removed and `CancellationError` is thrown.
    public static func copyItem(
        at source: URL,
        to destination: URL,
        progress: (@Sendable (UInt64) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) throws {
        var counter = Counter(report: progress, shouldCancel: shouldCancel)
        do {
            try copyContentsOnly(at: source, to: destination, counter: &counter)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        counter.finish()
    }

    /// Same, without progress or cancel (kept for callers that need neither).
    static func copyContentsOnly(at source: URL, to destination: URL) throws {
        var counter = Counter(report: nil, shouldCancel: nil)
        try copyContentsOnly(at: source, to: destination, counter: &counter)
    }

    private struct Counter {
        var copied: UInt64 = 0
        var lastReport = Date.distantPast
        let report: (@Sendable (UInt64) -> Void)?
        let shouldCancel: (@Sendable () -> Bool)?

        init(report: (@Sendable (UInt64) -> Void)?, shouldCancel: (@Sendable () -> Bool)?) {
            self.report = report
            self.shouldCancel = shouldCancel
        }

        mutating func add(_ bytes: Int) throws {
            copied += UInt64(bytes)
            if shouldCancel?() == true { throw CancellationError() }
            if let report, Date.now.timeIntervalSince(lastReport) >= 0.05 {
                lastReport = .now
                report(copied)
            }
        }

        func finish() { report?(copied) }
    }

    private static func copyContentsOnly(at source: URL, to destination: URL, counter: inout Counter) throws {
        let fileManager = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
        if counter.shouldCancel?() == true { throw CancellationError() }
        if values.isSymbolicLink == true {
            let target = try fileManager.destinationOfSymbolicLink(atPath: source.path)
            try fileManager.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            return
        }
        if values.isDirectory == true {
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: false)
            for child in try fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try copyContentsOnly(at: child, to: destination.appendingPathComponent(child.lastPathComponent), counter: &counter)
            }
        } else {
            try streamFile(from: source, to: destination, counter: &counter)
            // Metadata last, best effort: a share that refuses it must not undo a good copy.
            _ = copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA))
        }
        if let date = values.contentModificationDate {
            try? fileManager.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
        }
        if let marker = Quarantine.value(of: source) {
            Quarantine.apply(marker, to: destination)
        }
    }

    private static func streamFile(from source: URL, to destination: URL, counter: inout Counter) throws {
        let input = open(source.path, O_RDONLY)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output) }

        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if count == 0 { break }
            var written = 0
            while written < count {
                let result = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                if result < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += result
            }
            try counter.add(count)
        }
        fsync(output)
    }
}
