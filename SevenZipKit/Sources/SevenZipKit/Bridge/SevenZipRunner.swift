import Foundation

/// Thread-safe accumulator for pipe data drained on a background thread.
///
/// `Data` is mutated from a dedicated drain thread and read once that thread
/// has signalled completion; the lock makes the hand-off explicit for the
/// Swift 6 concurrency checker.
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ data: Data) {
        lock.lock()
        storage.append(data)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Holds a reference to a running `Process` so a cancellation handler on
/// another task can terminate it. `Process` is not `Sendable`; access is
/// serialised through a lock.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var terminated = false

    /// Stores the process, terminating it immediately if cancellation already
    /// arrived before the process was assigned.
    func adopt(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        if terminated {
            process.terminate()
        } else {
            self.process = process
        }
    }

    func terminate() {
        lock.lock()
        defer { lock.unlock() }
        terminated = true
        guard let process else { return }
        process.terminate()
        // 7-Zip answers SIGTERM at its next safe point, which on a network
        // share can be a long way off while it waits on a read or a write. If
        // it is still there after a moment, end it for good.
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
            lock.lock()
            let stillRunning = self.process?.isRunning == true
            lock.unlock()
            if stillRunning { kill(pid, SIGKILL) }
        }
    }
}

/// A password handed to the engine through a terminal instead of the command
/// line, where any local user could read it with `ps`.
///
/// 7-Zip reads a password it is not given as `-pSECRET` from the terminal on
/// its standard input, with echo off. A pseudo-terminal is the only stdin it
/// accepts that from (a plain pipe is ignored), and the text can be written to
/// it before the engine starts, so no prompt has to be watched for.
private final class TerminalInput: @unchecked Sendable {
    let slave: FileHandle
    private let master: FileHandle

    /// `nil` if no pseudo-terminal can be opened.
    init?(text: String) {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else { return nil }
        master = FileHandle(fileDescriptor: masterFD, closeOnDealloc: false)
        slave = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        master.write(Data(text.utf8))
    }

    /// Closes both ends once the engine has exited.
    func close() {
        try? slave.close()
        try? master.close()
    }
}

/// How a password reaches the engine: the argument (if any) to put on its
/// command line, and the text to feed it on standard input.
///
/// When opening an existing archive 7-Zip asks for the password by itself, and
/// a bare `-p` would instead mean "empty password", so no flag is passed. When
/// creating one the bare `-p` is what makes it ask (twice, to confirm).
public struct PasswordHandoff: Sendable {
    public let argument: String?
    public let input: String?

    /// The terminal's line limit is 1,024 bytes and a line break ends the
    /// answer, so a password that cannot travel that way keeps the old
    /// `-pSECRET` form. With no password at all, `-p` alone makes 7-Zip fail
    /// fast instead of waiting for an answer nobody will give.
    public init(_ password: String, creating: Bool = false) {
        let fits = !password.isEmpty && password.utf8.count <= 1000
            && !password.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        if fits {
            argument = creating ? "-p" : nil
            input = String(repeating: password + "\n", count: creating ? 2 : 1)
        } else {
            argument = "-p" + password
            input = nil
        }
    }

    /// `arguments` plus this hand-off's flag, if it has one.
    public func appending(to arguments: [String]) -> [String] {
        argument.map { arguments + [$0] } ?? arguments
    }
}

/// The single low-level gateway that launches the official `7zz` engine.
///
/// This is the only place in the codebase that spawns a process. Higher
/// layers (`SevenZipBridge`, the services) speak only in terms of arguments
/// and ``ProcessResult``; the UI never reaches this type directly.
public struct SevenZipRunner: Sendable {
    public let executable: SevenZipExecutable

    public init(executable: SevenZipExecutable) {
        self.executable = executable
    }

    /// The setup shared by `run()` and `stream()`: a `Process` wired to the
    /// engine with stdin disabled — or, when there is a password, a terminal
    /// that already holds it, so the engine never waits for a person — and both pipes
    /// attached, plus a background thread ready to drain stderr into
    /// `errorBox` — started only once the caller has confirmed the process
    /// actually launched. Doesn't call `process.run()` itself, since `run()`
    /// and `stream()` each need to react to a launch failure differently
    /// (one resumes a continuation directly, the other also owns a
    /// `ProcessBox` for cancellation).
    private static func makeProcess(
        _ arguments: [String],
        executableURL: URL,
        workingDirectory: URL?,
        input: TerminalInput?,
        pipedInput: String?
    ) -> (process: Process, outputPipe: Pipe, errorBox: DataBox, errorDone: DispatchSemaphore, errorThread: Thread) {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        if let pipedInput {
            // Small enough to sit in the pipe's buffer, so it can be written
            // and closed up front: the engine reads it, then sees end-of-file.
            let inputPipe = Pipe()
            inputPipe.fileHandleForWriting.write(Data(pipedInput.utf8))
            try? inputPipe.fileHandleForWriting.close()
            process.standardInput = inputPipe
        } else {
            process.standardInput = input?.slave ?? FileHandle.nullDevice
        }

        let errorBox = DataBox()
        let errorDone = DispatchSemaphore(value: 0)
        let errorHandle = errorPipe.fileHandleForReading
        let errorThread = Thread {
            errorBox.append(errorHandle.readDataToEndOfFile())
            errorDone.signal()
        }
        return (process, outputPipe, errorBox, errorDone, errorThread)
    }

    /// Runs `7zz` with the given arguments and returns once it exits.
    ///
    /// Standard output and standard error are drained concurrently so that a
    /// large listing can never deadlock by filling a pipe buffer.
    ///
    /// - Parameter arguments: Arguments passed verbatim to `7zz`.
    /// - Returns: The captured ``ProcessResult``.
    /// - Throws: ``ArchiveError/launchFailed(reason:)`` if the process cannot start.
    public func run(_ arguments: [String], input: String? = nil, pipedInput: String? = nil) async throws -> ProcessResult {
        let executableURL = executable.url
        return try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                let terminal = input.flatMap { TerminalInput(text: $0) }
                defer { terminal?.close() }
                let (process, outputPipe, errorBox, errorDone, errorThread) = Self.makeProcess(
                    arguments, executableURL: executableURL, workingDirectory: nil, input: terminal,
                    pipedInput: pipedInput
                )

                do {
                    try process.run()
                } catch {
                    continuation.resume(
                        throwing: ArchiveError.launchFailed(reason: error.localizedDescription)
                    )
                    return
                }

                errorThread.start()
                let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                errorDone.wait()

                continuation.resume(
                    returning: ProcessResult(
                        exitCode: process.terminationStatus,
                        standardOutput: outputData,
                        standardError: errorBox.value
                    )
                )
            }
        }
    }

    /// Runs `7zz`, streaming standard output to `onOutput` as it arrives.
    ///
    /// Used for long operations (extraction, compression) that report live
    /// progress. Standard error is captured and returned for error handling.
    /// If the surrounding task is cancelled the engine process is terminated.
    ///
    /// - Parameters:
    ///   - arguments: Arguments passed verbatim to `7zz`.
    ///   - onOutput: Called on a background thread with each chunk of stdout text.
    /// - Returns: The exit code and the captured standard error.
    /// - Throws: ``ArchiveError/launchFailed(reason:)`` if the process cannot start,
    ///   or ``ArchiveError/cancelled`` if cancelled before completing.
    public func stream(
        _ arguments: [String],
        workingDirectory: URL? = nil,
        input: String? = nil,
        pipedInput: String? = nil,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> (exitCode: Int32, standardError: Data) {
        let executableURL = executable.url
        let box = ProcessBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    let terminal = input.flatMap { TerminalInput(text: $0) }
                    defer { terminal?.close() }
                    let (process, outputPipe, errorBox, errorDone, errorThread) = Self.makeProcess(
                        arguments, executableURL: executableURL, workingDirectory: workingDirectory,
                        input: terminal, pipedInput: pipedInput
                    )

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(
                            throwing: ArchiveError.launchFailed(reason: error.localizedDescription)
                        )
                        return
                    }
                    box.adopt(process)
                    errorThread.start()

                    // Drain stdout incrementally; `availableData` blocks until
                    // data arrives and returns empty at end-of-file.
                    let outputHandle = outputPipe.fileHandleForReading
                    while true {
                        let chunk = outputHandle.availableData
                        if chunk.isEmpty { break }
                        onOutput(String(decoding: chunk, as: UTF8.self))
                    }

                    process.waitUntilExit()
                    errorDone.wait()
                    continuation.resume(
                        returning: (process.terminationStatus, errorBox.value)
                    )
                }
            }
        } onCancel: {
            box.terminate()
        }
    }
}
