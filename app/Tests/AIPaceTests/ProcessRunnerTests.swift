import Foundation
import Testing
@testable import AIPace

struct ProcessRunnerTests {
    @Test
    func expandUserPathUsesProvidedHomeDirectory() {
        #expect(ProcessRunner.expandUserPath("~/bin", homeDirectory: "/tmp/home") == "/tmp/home/bin")
        #expect(ProcessRunner.expandUserPath("/usr/bin", homeDirectory: "/tmp/home") == "/usr/bin")
    }

    @Test
    func pathDirectoriesDeduplicatesAndPreservesOrder() {
        let directories = ProcessRunner.pathDirectories(
            environment: ["PATH": "~/bin:/usr/bin:/usr/bin"],
            loginShellPath: "/custom/bin:~/.local/bin:/usr/bin",
            homeDirectory: "/tmp/home"
        )

        #expect(Array(directories.prefix(4)) == ["/tmp/home/bin", "/usr/bin", "/custom/bin", "/tmp/home/.local/bin"])
        #expect(directories.contains("/opt/homebrew/bin"))
    }

    @Test
    func environmentBuildsPathFromProvidedDirectories() {
        let environment = ProcessRunner.environment(
            base: ["LANG": "en_US.UTF-8"],
            pathDirectories: ["/usr/local/bin", "/usr/bin"]
        )

        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment["PATH"] == "/usr/local/bin:/usr/bin")
    }

    @Test
    func whichFindsExecutableInSpecifiedDirectories() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let executable = directory.appendingPathComponent("demo-tool")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        #expect(ProcessRunner.which("demo-tool", directories: [directory.path]) == executable.path)
        #expect(ProcessRunner.which("missing-tool", directories: [directory.path]) == nil)
    }

    @Test
    func runSyncReturnsOutputLargerThanThePipeBuffer() throws {
        let output = try ProcessRunner.runSync(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' e >&2; head -c 300000 /dev/zero | tr '\\0' o"],
            input: nil,
            timeout: 10,
            currentDirectory: nil
        )

        #expect(output.count == 300_000)
    }

    @Test
    func runSyncTerminatesProcessAfterTimeout() {
        let start = Date()
        #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.runSync(
                executable: "/bin/sleep",
                arguments: ["10"],
                input: nil,
                timeout: 0.2,
                currentDirectory: nil
            )
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test
    func runSyncKillsProcessThatIgnoresTermination() {
        let start = Date()
        let error = #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.runSync(
                executable: "/bin/sh",
                arguments: ["-c", "trap '' TERM INT; sleep 15; sleep 15"],
                input: nil,
                timeout: 0.2,
                currentDirectory: nil
            )
        }
        #expect(error?.localizedDescription == "Took too long to respond.")
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test(arguments: [0, 1])
    func runSyncTimeoutKeepsErrorOutputWhateverTheExitStatus(status: Int) {
        let error = #expect(throws: ProcessRunnerError.self) {
            try ProcessRunner.runSync(
                executable: "/bin/sh",
                arguments: ["-c", "trap 'exit \(status)' TERM; echo 'Please sign in' >&2; while :; do sleep 0.02; done"],
                input: nil,
                timeout: 0.5,
                currentDirectory: nil
            )
        }
        #expect(error?.localizedDescription.hasPrefix("Took too long to respond: Please sign in") == true)
    }

    @Test
    func runSyncReturnsOutputWhenHelperKeepsPipesOpen() throws {
        let start = Date()
        let output = try ProcessRunner.runSync(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 15 & echo done"],
            input: nil,
            timeout: 10,
            currentDirectory: nil
        )

        #expect(output == "done\n")
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test
    func loginShellPathCacheKeepsOnlySuccessfulLookups() {
        nonisolated(unsafe) var results: [String?] = [nil, "/first", "/second", nil]
        let cache = LoginShellPathCache { results.removeFirst() }

        #expect(cache.value() == nil)
        #expect(cache.value() == "/first")
        #expect(cache.value() == "/first")
        #expect(cache.value(refreshing: true) == "/second")
        #expect(cache.value(refreshing: true) == "/second")
    }
}
