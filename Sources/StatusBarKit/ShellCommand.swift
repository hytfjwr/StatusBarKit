import Foundation
import Synchronization

// MARK: - ShellCommandError

/// Errors thrown by ``ShellCommand``.
public enum ShellCommandError: LocalizedError, Equatable {
    /// The process did not finish within the specified timeout interval.
    case timeout

    /// The process exited with a non-zero status.
    case nonZeroExit(ShellCommandResult)

    public var errorDescription: String? {
        switch self {
        case .timeout: "Shell command timed out"
        case let .nonZeroExit(result): "Command exited with code \(result.exitCode): \(result.stderr)"
        }
    }
}

// MARK: - ShellCommandResult

/// The complete result of a shell command execution.
public struct ShellCommandResult: Sendable, Equatable {
    /// Standard output (trimmed).
    public let stdout: String
    /// Standard error (trimmed).
    public let stderr: String
    /// Process exit code.
    public let exitCode: Int32
}

// MARK: - ShellCommand

public enum ShellCommand {
    private static let defaultEnvironment: [String: String] = ProcessInfo.processInfo.environment.merging([
        "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    ]) { _, new in new }

    /// Executes an external command using an argv array (no shell interpretation).
    /// This is the preferred API — immune to shell injection.
    /// Throws ``ShellCommandError/nonZeroExit(_:)`` when the process exits with a non-zero status.
    public static func run(_ executable: String, arguments: [String], timeout: TimeInterval = 5) async throws -> String {
        let result = try await runWithResult(executable, arguments: arguments, timeout: timeout)
        guard result.exitCode == 0 else {
            throw ShellCommandError.nonZeroExit(result)
        }
        return result.stdout
    }

    /// Executes a shell command via `/bin/bash -c`. Use the argv-based overload instead
    /// when any part of the command includes external/user-controlled data.
    /// Throws ``ShellCommandError/nonZeroExit(_:)`` when the process exits with a non-zero status.
    public static func run(_ command: String, timeout: TimeInterval = 5) async throws -> String {
        let result = try await runWithResult(command, timeout: timeout)
        guard result.exitCode == 0 else {
            throw ShellCommandError.nonZeroExit(result)
        }
        return result.stdout
    }

    /// Executes an external command and returns the full result including stderr and exit code.
    /// Does not throw on non-zero exit — the caller decides how to handle exit codes.
    public static func runWithResult(
        _ executable: String, arguments: [String], timeout: TimeInterval = 5,
    ) async throws -> ShellCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + arguments
        return try await runProcess(process, timeout: timeout)
    }

    /// Executes a shell command via `/bin/bash -c` and returns the full result.
    /// Does not throw on non-zero exit — the caller decides how to handle exit codes.
    public static func runWithResult(
        _ command: String, timeout: TimeInterval = 5,
    ) async throws -> ShellCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        return try await runProcess(process, timeout: timeout)
    }

    private static func runProcess(_ process: Process, timeout: TimeInterval) async throws -> ShellCommandResult {
        process.environment = defaultEnvironment
        let run = ProcessRun(process: process)
        return try await withCheckedThrowingContinuation { continuation in
            run.start(timeout: timeout, continuation: continuation)
        }
    }
}

// MARK: - ProcessRun

/// One execution of a `Process`. Reads stdout and stderr while the process runs, so output larger
/// than the pipe buffer cannot block the child. On timeout, signals the child's whole process group
/// so that processes the child started do not outlive it.
final class ProcessRun: @unchecked Sendable {
    /// How long the process group gets to exit after SIGTERM before it receives SIGKILL.
    static let killGracePeriod: TimeInterval = 2
    /// How long to keep reading after the process exits. A background process that inherited
    /// stdout or stderr keeps the pipe open, so EOF may not arrive until it exits.
    static let drainGracePeriod: TimeInterval = 0.5

    private struct State {
        var continuation: CheckedContinuation<ShellCommandResult, any Error>?
        var stdout = Data()
        var stderr = Data()
        var openStreams = 2
        var exitStatus: Int32?
    }

    private let process: Process
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let stdoutChannel: DispatchIO
    private let stderrChannel: DispatchIO
    private let ioQueue = DispatchQueue(label: "StatusBarKit.ShellCommand.io")
    private let state = Mutex(State())

    init(process: Process) {
        self.process = process
        stdoutChannel = Self.makeChannel(for: stdoutPipe, queue: ioQueue)
        stderrChannel = Self.makeChannel(for: stderrPipe, queue: ioQueue)
    }

    private static func makeChannel(for pipe: Pipe, queue: DispatchQueue) -> DispatchIO {
        // The pipe owns the descriptor; the cleanup handler keeps it open until the channel is done.
        DispatchIO(type: .stream, fileDescriptor: pipe.fileHandleForReading.fileDescriptor, queue: queue) { _ in
            withExtendedLifetime(pipe) {}
        }
    }

    func start(timeout: TimeInterval, continuation: CheckedContinuation<ShellCommandResult, any Error>) {
        state.withLock { $0.continuation = continuation }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [self] process in
            process.terminationHandler = nil
            processDidExit(status: process.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            closeChannels()
            takeContinuation()?.resume(throwing: error)
            return
        }

        let pid = process.processIdentifier
        // Process spawns the child as the leader of a new process group. Check it before relying on
        // it: signaling a group the child does not lead could reach unrelated processes.
        let leadsGroup = getpgid(pid) == pid

        read(stdoutChannel) { $0.stdout.append($1) }
        read(stderrChannel) { $0.stderr.append($1) }

        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
            timeoutDidFire(pid: pid, leadsGroup: leadsGroup)
        }
    }

    private func read(_ channel: DispatchIO, append: @escaping @Sendable (inout State, Data) -> Void) {
        channel.read(offset: 0, length: Int.max, queue: ioQueue) { [self] done, data, _ in
            if let data, !data.isEmpty {
                state.withLock { append(&$0, Data(data)) }
            }
            if done {
                streamDidClose()
            }
        }
    }

    private func streamDidClose() {
        let finished = state.withLock { state -> (CheckedContinuation<ShellCommandResult, any Error>, ShellCommandResult)? in
            state.openStreams -= 1
            return Self.takeResultIfFinished(&state)
        }
        if let (continuation, result) = finished {
            continuation.resume(returning: result)
        }
    }

    private func processDidExit(status: Int32) {
        let (finished, waitingForOutput) = state.withLock { state in
            state.exitStatus = status
            let finished = Self.takeResultIfFinished(&state)
            return (finished, state.continuation != nil)
        }
        if let (continuation, result) = finished {
            continuation.resume(returning: result)
        } else if waitingForOutput {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainGracePeriod) { [self] in
                closeChannels()
            }
        }
    }

    private func timeoutDidFire(pid: pid_t, leadsGroup: Bool) {
        // Once the process has exited, the result only waits for its output; the drain grace period bounds that.
        let continuation = state.withLock { state in
            state.exitStatus == nil ? state.continuation.take() : nil
        }
        guard let continuation else {
            return
        }

        signal(SIGTERM, pid: pid, leadsGroup: leadsGroup)
        closeChannels()
        continuation.resume(throwing: ShellCommandError.timeout)

        DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGracePeriod) { [self] in
            signal(SIGKILL, pid: pid, leadsGroup: leadsGroup)
        }
    }

    private func signal(_ signal: Int32, pid: pid_t, leadsGroup: Bool) {
        if leadsGroup {
            // The group outlives the child while any of its descendants is alive, so this also
            // reaches processes left behind after the child itself has exited.
            killpg(pid, signal)
        } else if process.isRunning {
            kill(pid, signal)
        }
    }

    private func closeChannels() {
        stdoutChannel.close(flags: .stop)
        stderrChannel.close(flags: .stop)
    }

    private func takeContinuation() -> CheckedContinuation<ShellCommandResult, any Error>? {
        state.withLock { $0.continuation.take() }
    }

    private static func takeResultIfFinished(
        _ state: inout State,
    ) -> (CheckedContinuation<ShellCommandResult, any Error>, ShellCommandResult)? {
        guard state.openStreams == 0, let exitStatus = state.exitStatus, let continuation = state.continuation.take() else {
            return nil
        }
        let result = ShellCommandResult(
            stdout: decode(state.stdout),
            stderr: decode(state.stderr),
            exitCode: exitStatus,
        )
        return (continuation, result)
    }

    private static func decode(_ data: Data) -> String {
        String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
