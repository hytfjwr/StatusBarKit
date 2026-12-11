import Foundation
@testable import StatusBarKit
import Testing

struct ShellCommandTests {
    @Test
    func `Shell API executes command and returns output`() async throws {
        let output = try await ShellCommand.run("echo hello")
        #expect(output == "hello")
    }

    @Test
    func `Argv API executes command and returns output`() async throws {
        let output = try await ShellCommand.run("echo", arguments: ["world"])
        #expect(output == "world")
    }

    @Test
    func `Output is trimmed of surrounding whitespace`() async throws {
        let output = try await ShellCommand.run("printf", arguments: ["  spaced  "])
        #expect(output == "spaced")
    }

    @Test
    func `Timeout throws ShellCommandError.timeout`() async throws {
        await #expect(throws: ShellCommandError.timeout) {
            try await ShellCommand.run("sleep 1", timeout: 0.1)
        }
    }

    @Test
    func `Argv API correctly passes multiple arguments`() async throws {
        let output = try await ShellCommand.run("printf", arguments: ["%s-%s", "hello", "world"])
        #expect(output == "hello-world")
    }

    @Test
    func `Output larger than the pipe buffer is read in full`() async throws {
        let output = try await ShellCommand.run("head -c 200000 /dev/zero | tr '\\0' a")
        #expect(output.count == 200_000)
        #expect(output.allSatisfy { $0 == "a" })
    }

    @Test
    func `Large stdout and stderr are both read in full`() async throws {
        let result = try await ShellCommand.runWithResult(
            "head -c 100000 /dev/zero | tr '\\0' o; head -c 100000 /dev/zero | tr '\\0' e >&2",
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout.count == 100_000)
        #expect(result.stderr.count == 100_000)
    }

    @Test
    func `Child runs as the leader of its own process group`() async throws {
        let output = try await ShellCommand.run("echo $$ $(ps -o pgid= -p $$)")
        let ids = output.split(separator: " ").compactMap { pid_t($0) }
        try #require(ids.count == 2)
        #expect(ids[0] == ids[1])
        #expect(ids[1] != getpgrp())
    }

    @Test
    func `Timeout terminates processes the child started`() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }

        await #expect(throws: ShellCommandError.timeout) {
            try await ShellCommand.run("sleep 60 & echo $! > '\(pidFile.path)'; wait", timeout: 1)
        }

        let pid = try readPID(from: pidFile)
        #expect(await waitUntilGone(pid, within: 3))
    }

    @Test
    func `Timeout kills processes that ignore SIGTERM after the grace period`() async throws {
        let pidFile = temporaryFile()
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let start = ContinuousClock.now
        await #expect(throws: ShellCommandError.timeout) {
            try await ShellCommand.run("trap '' TERM; sleep 60 & echo $! > '\(pidFile.path)'; wait", timeout: 1)
        }
        #expect(ContinuousClock.now - start < .seconds(ProcessRun.killGracePeriod))

        let pid = try readPID(from: pidFile)
        #expect(await waitUntilGone(pid, within: ProcessRun.killGracePeriod + 3))
    }

    @Test
    func `Returns after the child exits even when a background process holds stdout`() async throws {
        let start = ContinuousClock.now
        let output = try await ShellCommand.run("sleep 30 & echo $!", timeout: 5)
        let elapsed = ContinuousClock.now - start

        let pid = try #require(pid_t(output))
        defer { kill(pid, SIGKILL) }
        #expect(elapsed < .seconds(3))
    }

    // MARK: - Helpers

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ShellCommandTests-\(UUID().uuidString)")
    }

    private func readPID(from file: URL) throws -> pid_t {
        let text = try String(contentsOf: file, encoding: .utf8)
        return try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func waitUntilGone(_ pid: pid_t, within seconds: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if kill(pid, 0) != 0 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return kill(pid, 0) != 0
    }
}
