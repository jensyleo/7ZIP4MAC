import Foundation

/// Multi-volume archives, whatever tool made them, and which file to open.
///
/// 7-Zip (and the fallback engine) read a whole set from its *first* volume,
/// and fail, or see only a fragment, when given a later one. The conventions:
///
/// - 7-Zip's `-v`: `name.7z.001`, `.002`, … (also `name.zip.001`, `name.tar.001`).
/// - RAR, new style: `name.part1.rar`, `name.part2.rar` (any zero padding).
/// - RAR, old style: `name.rar`, then `name.r00`, `name.r01`, ….
/// - ARJ: `name.arj`, then `name.a01`, `name.a02`, ….
/// - Info-ZIP / WinZip split ZIP: `name.z01`, …, `name.zip`: 7-Zip opens the
///   set from any of them, so nothing to redirect there.
///
/// Only names of those forms are touched. A bare `name.001`, or
/// `video.mkv.001`, made by another tool is left alone: macOS can only tell
/// file types apart by the last extension, so the system offers the app for
/// every `.001`, and this is where the app decides which ones are really an
/// archive's volumes.
public enum SplitVolumes {
    /// Archive extensions a 7-Zip volume set can carry before the number.
    static let archiveExtensions: Set<String> = ["7z", "zip", "tar", "gz", "bz2", "xz", "wim", "rar"]

    /// The volume number if `url` is `<name>.<archive extension>.<3 digits>`.
    public static func volumeNumber(of url: URL) -> Int? {
        let ext = url.pathExtension
        guard ext.count == 3, ext.allSatisfy(\.isASCII), ext.allSatisfy(\.isNumber) else { return nil }
        let base = url.deletingPathExtension()
        guard archiveExtensions.contains(base.pathExtension.lowercased()) else { return nil }
        return Int(ext)
    }

    /// The first volume when `url` is a later volume of a set whose first
    /// volume sits beside it; otherwise `url` itself.
    public static func firstVolume(for url: URL) -> URL {
        let fileManager = FileManager.default
        func existing(_ candidate: URL) -> URL? {
            fileManager.fileExists(atPath: candidate.path) ? candidate : nil
        }
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let lower = name.lowercased()

        // 7-Zip volumes: name.7z.002 -> name.7z.001
        if let number = volumeNumber(of: url), number > 1,
           let first = existing(url.deletingPathExtension().appendingPathExtension("001")) {
            return first
        }
        // RAR new style: name.part2.rar -> name.part1.rar (same zero padding)
        if lower.hasSuffix(".rar"),
           let match = try? /^(.*)\.part(\d+)\.rar$/.ignoresCase().firstMatch(in: name) {
            let digits = String(match.output.2)
            if let number = Int(digits), number > 1 {
                let first = String(repeating: "0", count: max(0, digits.count - 1)) + "1"
                if let found = existing(directory.appendingPathComponent("\(match.output.1).part\(first).rar")) { return found }
            }
            return url
        }
        // RAR old style: name.r00 / name.r01 -> name.rar;  ARJ: name.a01 -> name.arj
        let ext = url.pathExtension.lowercased()
        let base = url.deletingPathExtension().lastPathComponent
        if ext.count == 3, ext.dropFirst().allSatisfy(\.isASCII), ext.dropFirst().allSatisfy(\.isNumber) {
            let target: String? = ext.hasPrefix("r") ? "rar" : ext.hasPrefix("a") ? "arj" : nil
            if let target, let found = existing(directory.appendingPathComponent(base + "." + target)) { return found }
        }
        return url
    }
}
