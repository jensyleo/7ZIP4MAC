import Foundation
import Testing
@testable import SevenZipKit

@Suite("Runner cancel")
struct RunnerCancelTests {
    @Test("a process that ignores SIGTERM is ended for good soon after cancelling")
    func killsAStubbornProcess() async throws {
        let shell = try SevenZipExecutable(validatingURL: URL(fileURLWithPath: "/bin/sh"))
        let runner = SevenZipRunner(executable: shell)
        let started = Date()
        let task = Task {
            try await runner.stream(["-c", "trap '' TERM; exec sleep 60"]) { _ in }
        }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        _ = try? await task.value
        #expect(Date().timeIntervalSince(started) < 10, "returned long before the 60 s the process would have taken")
    }
}
