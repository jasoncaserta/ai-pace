import Foundation
import Testing
@testable import AIPace

struct CodexProbeTests {
    @Test
    func numericValueParsesCommonJSONRepresentations() {
        let probe = CodexProbe()

        #expect(probe.numericValue(12) == 12)
        #expect(probe.numericValue("12.5") == 12.5)
        #expect(probe.numericValue(NSNumber(value: 7.25)) == 7.25)
        #expect(probe.numericValue("nope") == nil)
    }

    @Test
    func parseWindowRequiresUsedPercentAndParsesResetTimestamp() {
        let probe = CodexProbe()
        let window = probe.parseWindow([
            "usedPercent": "62.5",
            "resetsAt": 1_710_000_000,
        ])

        #expect(window?.usedPercent == 62.5)
        #expect(window?.resetsAt == Date(timeIntervalSince1970: 1_710_000_000))
        #expect(probe.parseWindow(["resetsAt": 1_710_000_000]) == nil)
    }

    @Test
    func limitsAreMatchedToWindowsByLength() {
        let probe = CodexProbe()
        func limits(_ primary: [String: Any]?, _ secondary: [String: Any]?) -> CodexRateLimits {
            CodexRateLimits(primary: probe.parseWindow(primary), secondary: probe.parseWindow(secondary), planType: nil)
        }

        let usual = limits(["usedPercent": 1, "windowDurationMins": 300], ["usedPercent": 2, "windowDurationMins": 10080])
        #expect(usual.window(.fiveHour).usedPercentage == 1)
        #expect(usual.window(.weekly).usedPercentage == 2)

        let noLengths = limits(["usedPercent": 1], ["usedPercent": 2])
        #expect(noLengths.window(.fiveHour).usedPercentage == 1)
        #expect(noLengths.window(.weekly).usedPercentage == 2)

        let onlyWeekly = limits(["usedPercent": 3, "windowDurationMins": 10080], nil)
        #expect(onlyWeekly.window(.fiveHour).usedPercentage == nil)
        #expect(onlyWeekly.window(.fiveHour).message == "No 5h limit returned.")
        #expect(onlyWeekly.window(.weekly).usedPercentage == 3)
    }

    @Test
    func readResponseReturnsMatchingPayload() async throws {
        let stream = AsyncStream<String> { continuation in
            continuation.yield("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ignored\":true}}")
            continuation.yield("not json")
            continuation.yield("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"rateLimits\":{}}}")
            continuation.finish()
        }

        let payload = try await readResponse(withID: 2, from: stream)

        #expect(payload["id"] as? Int == 2)
        #expect((payload["result"] as? [String: Any]) != nil)
    }

    @Test
    func readResponseThrowsMatchingServerError() async {
        let stream = AsyncStream<String> { continuation in
            continuation.yield("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"message\":\"No session\"}}")
            continuation.finish()
        }

        do {
            _ = try await readResponse(withID: 2, from: stream)
            Issue.record("Expected invalid response error")
        } catch let error as ProcessRunnerError {
            guard case .invalidResponse(let message) = error else {
                Issue.record("Unexpected error type: \(error)")
                return
            }
            #expect(message == "No session")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    /// Runs `body` with a fake `codex` that logs each launch and answers with `reply` for every rate limit request.
    private func withFakeCodex(
        reply: String,
        requestTimeout: Duration = .seconds(10),
        maximumAge: Duration = .seconds(3600),
        _ body: (CodexAppServer, _ executable: String, _ codexHome: URL, _ launches: () throws -> Int) async throws -> Void
    ) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("codex")
        let log = directory.appendingPathComponent("launches")
        try Data("""
        #!/bin/sh
        echo launch >> '\(log.path)'
        read -r line; echo '{"id":1,"result":{}}'
        read -r line
        id=2
        while read -r line; do \(reply); id=$((id+1)); done
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let server = CodexAppServer(requestTimeout: requestTimeout, maximumAge: maximumAge, codexHome: directory)
        try await body(server, executable.path, directory) {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
        }
    }

    @Test
    func appServerIsReusedUntilLoginOrConfigChanges() async throws {
        try await withFakeCodex(reply: #"echo "{\"id\":$id,\"result\":{}}""#) { server, executable, codexHome, launches in
            #expect(integerValue(try await server.readRateLimits(executable: executable)["id"]) == 2)
            #expect(integerValue(try await server.readRateLimits(executable: executable)["id"]) == 3)
            #expect(try launches() == 1)

            try Data("{}".utf8).write(to: codexHome.appendingPathComponent("auth.json"))
            #expect(integerValue(try await server.readRateLimits(executable: executable)["id"]) == 2)
            #expect(try launches() == 2)

            try Data().write(to: codexHome.appendingPathComponent("config.toml"))
            #expect(integerValue(try await server.readRateLimits(executable: executable)["id"]) == 2)
            #expect(try launches() == 3)
        }
    }

    @Test
    func appServerRestartsAfterExiting() async throws {
        try await withFakeCodex(reply: #"echo "{\"id\":$id,\"result\":{}}"; exit"#) { server, executable, _, launches in
            _ = try await server.readRateLimits(executable: executable)
            _ = try await server.readRateLimits(executable: executable)
            #expect(try launches() == 2)
        }
    }

    @Test
    func appServerRequestTimesOut() async throws {
        try await withFakeCodex(reply: "trap '' TERM", requestTimeout: .seconds(1)) { server, executable, _, _ in
            let error = await #expect(throws: CodexConnectionError.self) {
                _ = try await server.readRateLimits(executable: executable)["id"]
            }
            #expect(error?.localizedDescription == "Codex app-server request timed out.")
        }
    }

    @Test
    func appServerRestartsWhenTooOld() async throws {
        try await withFakeCodex(reply: #"echo "{\"id\":$id,\"result\":{}}""#, maximumAge: .zero) { server, executable, _, launches in
            _ = try await server.readRateLimits(executable: executable)
            _ = try await server.readRateLimits(executable: executable)
            #expect(try launches() == 2)
        }
    }

    @Test
    func appServerSurvivesErrorRepliesWhenLoginIsInAuthFile() async throws {
        try await withFakeCodex(reply: #"echo "{\"id\":$id,\"error\":{\"message\":\"HTTP 429\"}}""#) { server, executable, codexHome, launches in
            func expectErrorReply() async {
                await #expect(throws: ProcessRunnerError.self) {
                    _ = try await server.readRateLimits(executable: executable)["id"]
                }
            }

            // Without auth.json a new login couldn't be noticed, so each refresh starts fresh, without retrying.
            await expectErrorReply()
            await expectErrorReply()
            #expect(try launches() == 2)

            try Data("{}".utf8).write(to: codexHome.appendingPathComponent("auth.json"))
            await expectErrorReply()
            await expectErrorReply()
            #expect(try launches() == 3)
        }
    }
}
