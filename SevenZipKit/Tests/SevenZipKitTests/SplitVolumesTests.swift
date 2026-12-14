import Foundation
import Testing
@testable import SevenZipKit

@Suite("Split volumes")
struct SplitVolumesTests {
    @Test("only name.<archive extension>.NNN is a 7-Zip volume")
    func numbers() {
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/daphne batocera.7z.001")) == 1)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/a.zip.017")) == 17)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/A.7Z.002")) == 2)
        // Not 7-Zip's naming: a bare number, or a base that isn't an archive.
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/movie.001")) == nil)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/movie.mkv.001")) == nil)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/a.7z")) == nil)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/a.7z.0001")) == nil)
        #expect(SplitVolumes.volumeNumber(of: URL(fileURLWithPath: "/x/a.7z.0a1")) == nil)
    }

    @Test("a later 7-Zip volume resolves to the first one beside it; other numbered files are left alone")
    func redirect() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "7zk-split-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for n in ["001", "002", "003"] { try Data([1]).write(to: dir.appending(path: "set name.7z.\(n)")) }
        let first = dir.appending(path: "set name.7z.001")
        #expect(SplitVolumes.firstVolume(for: dir.appending(path: "set name.7z.003")) == first)
        #expect(SplitVolumes.firstVolume(for: first) == first)
        // No first volume beside it: leave the file alone.
        try Data([1]).write(to: dir.appending(path: "lone.7z.002"))
        let lone = dir.appending(path: "lone.7z.002")
        #expect(SplitVolumes.firstVolume(for: lone) == lone)
        // A split of something that is not an archive (made by another tool) is not redirected.
        for n in ["001", "002"] { try Data([1]).write(to: dir.appending(path: "video.mkv.\(n)")) }
        let video = dir.appending(path: "video.mkv.002")
        #expect(SplitVolumes.firstVolume(for: video) == video)
    }
}

@Suite("Other volume conventions")
struct OtherVolumeConventionTests {
    private func folder(_ names: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "7zk-vol-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names { try Data([1]).write(to: dir.appending(path: name)) }
        return dir
    }

    @Test("RAR new style: any later part resolves to the first, keeping the zero padding", arguments: [
        ("Set.part1.rar", "Set.part3.rar", "Set.part1.rar"),
        ("Set.part01.rar", "Set.part12.rar", "Set.part01.rar"),
        ("Set X.part001.rar", "Set X.part010.rar", "Set X.part001.rar"),
        ("Set.PART01.RAR", "Set.PART02.RAR", "Set.part01.rar"),
    ])
    func rarNewStyle(first: String, later: String, expected: String) throws {
        let dir = try folder([first, later])
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = SplitVolumes.firstVolume(for: dir.appending(path: later))
        #expect(result.lastPathComponent.lowercased() == expected.lowercased())
        #expect(SplitVolumes.firstVolume(for: dir.appending(path: first)).lastPathComponent == first)
    }

    @Test("RAR old style and ARJ: the numbered files resolve to the main file")
    func oldStyle() throws {
        let dir = try folder(["old.rar", "old.r00", "old.r07", "arj.arj", "arj.a01"])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SplitVolumes.firstVolume(for: dir.appending(path: "old.r07")).lastPathComponent == "old.rar")
        #expect(SplitVolumes.firstVolume(for: dir.appending(path: "old.r00")).lastPathComponent == "old.rar")
        #expect(SplitVolumes.firstVolume(for: dir.appending(path: "arj.a01")).lastPathComponent == "arj.arj")
    }

    @Test("nothing is redirected when the first volume is missing, or the name is something else")
    func leftAlone() throws {
        let dir = try folder(["lone.part2.rar", "x.r00", "report.a01", "data.r05", "keep.zip", "keep.z01"])
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["lone.part2.rar", "x.r00", "report.a01", "data.r05", "keep.z01", "keep.zip"] {
            let url = dir.appending(path: name)
            #expect(SplitVolumes.firstVolume(for: url) == url, "\(name) stays as it is")
        }
    }
}
