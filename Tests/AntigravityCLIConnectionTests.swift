import Foundation

@main
struct AntigravityCLIConnectionTests {
    static var failures = 0

    static func expect(_ condition: Bool, _ label: String) {
        if condition {
            print("PASS \(label)")
        } else {
            failures += 1
            print("FAIL \(label)")
        }
    }

    static func data(_ text: String) -> Data { Data(text.utf8) }

    static func makeScript(_ body: String, in directory: URL, name: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        let content = "#!/bin/sh\n" + body + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    static func main() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-island-agy-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // MARK: - CLI path resolution

        let home = "/Users/example"
        let pathHit = AntigravityConnection.locateCLI(
            environment: ["PATH": "/custom/bin:/usr/bin"],
            homeDirectory: home,
            isExecutable: { $0 == "/custom/bin/agy" || $0 == "\(home)/.local/bin/agy" }
        )
        expect(pathHit == "/custom/bin/agy", "PATH takes precedence over ~/.local/bin/agy")

        let homeLocalHit = AntigravityConnection.locateCLI(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { $0 == "\(home)/.local/bin/agy" || $0 == "/opt/homebrew/bin/agy" }
        )
        expect(homeLocalHit == "\(home)/.local/bin/agy", "falls back to ~/.local/bin/agy when missing from GUI PATH")

        let homebrewHit = AntigravityConnection.locateCLI(
            environment: ["PATH": ""],
            homeDirectory: home,
            isExecutable: { $0 == "/opt/homebrew/bin/agy" }
        )
        expect(homebrewHit == "/opt/homebrew/bin/agy", "checks Homebrew Apple Silicon path")

        let intelHomebrewHit = AntigravityConnection.locateCLI(
            environment: [:],
            homeDirectory: home,
            isExecutable: { $0 == "/usr/local/bin/agy" }
        )
        expect(intelHomebrewHit == "/usr/local/bin/agy", "checks /usr/local/bin/agy fallback")

        let missingCLI = AntigravityConnection.locateCLI(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { _ in false }
        )
        expect(missingCLI == nil, "returns nil when agy is not installed anywhere")

        // MARK: - A. Real Process execution (mock scripts, no real account or tokens)

        let successScript = try makeScript(
            #"printf '%s\n' '{"status":"SUCCESS","response":{"source":"cli"},"usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","name":"Five Hour","window":"5h","remaining_fraction":0.75,"reset_time":"2099-01-01T05:00:00Z"}]}]}}'"#,
            in: tempDir,
            name: "agy-ok"
        )
        let okOutput = try await AntigravityConnection.runProcess(
            executable: successScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        expect(okOutput.exitCode == 0, "CLI executes successfully with exit code 0")
        let okUsage = try AntigravityConnection.processOutput(okOutput)
        expect(okUsage.limits.count == 1 && abs((okUsage.limits[0].usedFraction ?? -1) - 0.25) < 0.0001,
               "CLI output maps remaining_fraction 0.75 to usedFraction 0.25")

        // Verify arguments are passed directly without shell splitting and stdin is closed.
        let stdinArgsScript = try makeScript(
            #"if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then if read -r line; then echo "STDIN_OPEN" >&2; exit 2; fi; printf '%s\n' '{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"}]}]}}'; else exit 3; fi"#,
            in: tempDir,
            name: "agy-stdin-closed"
        )
        let stdinOut = try await AntigravityConnection.runProcess(
            executable: stdinArgsScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        expect(stdinOut.exitCode == 0, "CLI receives exact arguments and closed stdin (does not hang on interactive input)")

        // stderr warnings with exit 0 still succeed.
        let stderrWarnScript = try makeScript(
            #"echo "warning: harmless notice" >&2; printf '%s\n' '{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.6,"reset_time":"2099-01-01T05:00:00Z"}]}]}}'"#,
            in: tempDir,
            name: "agy-stderr-warn"
        )
        let warnOut = try await AntigravityConnection.runProcess(
            executable: stderrWarnScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        let warnUsage = try AntigravityConnection.processOutput(warnOut)
        expect(warnOut.exitCode == 0 && abs((warnUsage.limits[0].usedFraction ?? -1) - 0.4) < 0.0001,
               "stderr warnings do not break a successful exit-0 CLI response")

        // Empty stdout is rejected.
        let emptyScript = try makeScript("exit 0", in: tempDir, name: "agy-empty")
        let emptyOut = try await AntigravityConnection.runProcess(
            executable: emptyScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        do {
            _ = try AntigravityConnection.processOutput(emptyOut)
            expect(false, "empty stdout throws emptyOutput")
        } catch AntigravityConnection.CLIError.emptyOutput {
            expect(true, "empty stdout throws emptyOutput")
        }

        // Non-zero exit without auth/network hint maps to nonZeroExit.
        let failScript = try makeScript("echo 'unexpected error' >&2; exit 42", in: tempDir, name: "agy-fail")
        let failOut = try await AntigravityConnection.runProcess(
            executable: failScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        do {
            _ = try AntigravityConnection.processOutput(failOut)
            expect(false, "unknown non-zero exit throws nonZeroExit(42)")
        } catch AntigravityConnection.CLIError.nonZeroExit(let code) {
            expect(code == 42, "unknown non-zero exit throws nonZeroExit(42)")
        }

        // Missing executable throws cliNotFound.
        do {
            _ = try await AntigravityConnection.runProcess(
                executable: tempDir.appendingPathComponent("does-not-exist").path,
                arguments: ["usage", "--json"],
                environment: [:],
                timeout: 5
            )
            expect(false, "missing executable throws cliNotFound")
        } catch AntigravityConnection.CLIError.cliNotFound {
            expect(true, "missing executable throws cliNotFound")
        }

        // Timeout terminates a hanging CLI safely.
        let hangScript = try makeScript("sleep 10", in: tempDir, name: "agy-hang")
        do {
            _ = try await AntigravityConnection.runProcess(
                executable: hangScript,
                arguments: ["usage", "--json"],
                environment: [:],
                timeout: 0.25
            )
            expect(false, "hanging CLI throws timeout")
        } catch AntigravityConnection.CLIError.timeout {
            expect(true, "hanging CLI throws timeout")
        }

        // Large stderr on exit 0 must not deadlock stdout capture.
        let chattyStderrScript = try makeScript(
            #"i=0; while [ $i -lt 1500 ]; do printf '0123456789012345678901234567890123456789012345678901234567890123\n' >&2; i=$((i+1)); done; printf '%s\n' '{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2099-01-01T05:00:00Z"}]}]}}'"#,
            in: tempDir,
            name: "agy-chatty-stderr"
        )
        let chattyOut = try await AntigravityConnection.runProcess(
            executable: chattyStderrScript,
            arguments: ["usage", "--json"],
            environment: [:],
            timeout: 5
        )
        let chattyUsage = try AntigravityConnection.processOutput(chattyOut)
        expect(chattyOut.exitCode == 0 && chattyUsage.limits.count == 1,
               "large stderr (>64KB) does not deadlock pipe capture")

        // MARK: - B. JSON parsing

        let multiFixture = data(#"""
        {
          "status": "SUCCESS",
          "response": { "meta": "ignored", "extra_field": 123 },
          "usage_data": {
            "unknown_top": true,
            "groups": [
              {
                "name": "Gemini Models",
                "description": "Google Gemini models",
                "extra_group": "ignored",
                "buckets": [
                  {
                    "id": "gemini-5h",
                    "name": "Five Hour Limit",
                    "description": "Resets every 5 hours",
                    "window": "5h",
                    "remaining_fraction": 0.72,
                    "reset_time": "2099-06-01T12:00:00Z",
                    "extra_bucket": "ignored"
                  },
                  {
                    "id": "gemini-weekly",
                    "name": "Weekly Limit",
                    "description": "Resets weekly",
                    "window": "weekly",
                    "remaining_fraction": 0.4,
                    "reset_time": "2099-06-07T00:00:00.500Z"
                  }
                ]
              },
              {
                "name": "Claude and GPT models",
                "description": "Third-party models",
                "buckets": [
                  {
                    "id": "3p-5h",
                    "name": "Five Hour Limit",
                    "window": "5h",
                    "remaining_fraction": 1.0,
                    "reset_time": "1970-01-01T00:00:00Z"
                  },
                  {
                    "id": "3p-weekly",
                    "name": "Weekly Limit",
                    "window": "weekly",
                    "remaining_fraction": 0.0
                  }
                ]
              }
            ]
          }
        }
        """#)
        let parsed = try AntigravityConnection.parse(multiFixture)
        expect(parsed.limits.count == 4, "parses multiple groups and multiple buckets without merging")
        let gemini = parsed.limits.filter { $0.groupID == "Gemini Models" }
        let thirdParty = parsed.limits.filter { $0.groupID == "Claude and GPT models" }
        expect(gemini.count == 2 && thirdParty.count == 2, "preserves separate quota group identities")
        expect(gemini[0].kind == .session && gemini[0].label == "5h" && abs((gemini[0].usedFraction ?? -1) - 0.28) < 0.0001,
               "maps 5h remaining_fraction 0.72 to usedFraction 0.28")
        expect(gemini[0].resetAt != nil, "parses ISO8601 reset_time without fractional seconds")
        expect(gemini[1].kind == .weekly && gemini[1].label == "week" && abs((gemini[1].usedFraction ?? -1) - 0.6) < 0.0001,
               "maps weekly remaining_fraction 0.40 to usedFraction 0.60")
        expect(gemini[1].resetAt != nil, "parses ISO8601 reset_time with fractional seconds")
        expect(thirdParty[0].usedFraction == 0.0 && thirdParty[0].resetAt == nil,
               "treats 1970 epoch-0 sentinel reset_time as nil without fabricating a reset date")
        expect(thirdParty[1].usedFraction == 1.0 && thirdParty[1].resetAt == nil,
               "keeps missing reset_time as nil and remaining_fraction 0.0 as usedFraction 1.0")
        expect(parsed.account == nil && parsed.accountID == nil,
               "does not fabricate account identity when CLI output omits it")

        // Mixed valid + invalid buckets keeps valid readings and rejects invalid ones.
        let mixedFixture = data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  { "id": "valid", "window": "5h", "remaining_fraction": 0.5 },
                  { "id": "too-high", "window": "weekly", "remaining_fraction": 1.2 },
                  { "id": "negative", "window": "weekly", "remaining_fraction": -0.1 },
                  { "id": "string-val", "window": "weekly", "remaining_fraction": "0.5" },
                  { "id": "bool-val", "window": "weekly", "remaining_fraction": true },
                  { "id": "missing-val", "window": "weekly" },
                  { "id": "disabled-val", "window": "weekly", "disabled": true, "remaining_fraction": 0.9 }
                ]
              }
            ]
          }
        }
        """#)
        let mixed = try AntigravityConnection.parse(mixedFixture)
        expect(mixed.limits.count == 1 && mixed.limits[0].id == "valid",
               "rejects out-of-range, non-numeric, boolean, missing, and disabled buckets while preserving valid ones")

        // Unknown window value stays .other (never inferred from model name).
        let modelNameFixture = data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              {
                "name": "Custom Models",
                "buckets": [
                  { "id": "custom-1", "name": "Gemini 4 Argon 5h Weekly", "window": "monthly", "remaining_fraction": 0.8 }
                ]
              }
            ]
          }
        }
        """#)
        let customWindow = try AntigravityConnection.parse(modelNameFixture)
        expect(customWindow.limits[0].kind == .other && customWindow.limits[0].label == "monthly",
               "authoritative window field prevents guessing kind from model name")

        // Invalid JSON.
        do {
            _ = try AntigravityConnection.parse(data("{broken json"))
            expect(false, "invalid JSON throws invalidJSON")
        } catch AntigravityConnection.CLIError.invalidJSON {
            expect(true, "invalid JSON throws invalidJSON")
        }

        // Non-SUCCESS status (generic).
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"INTERNAL_ERROR","usage_data":{"groups":[]}}"#))
            expect(false, "non-SUCCESS status throws nonSuccessStatus")
        } catch AntigravityConnection.CLIError.nonSuccessStatus(let status) {
            expect(status == "INTERNAL_ERROR", "non-SUCCESS status throws nonSuccessStatus")
        }

        // Non-SUCCESS status (auth required).
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"ERROR","error":"Not signed in. Run agy login."}"#))
            expect(false, "auth error JSON classifies as signInRequired")
        } catch AntigravityConnection.CLIError.signInRequired {
            expect(true, "auth error JSON classifies as signInRequired")
        }

        // Non-SUCCESS status (network failure).
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"ERROR","error":{"message":"dial tcp: connection refused"}}"#))
            expect(false, "network error object JSON classifies as networkFailure")
        } catch AntigravityConnection.CLIError.networkFailure {
            expect(true, "network error object JSON classifies as networkFailure")
        }

        // Missing usage_data.
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","response":"ok"}"#))
            expect(false, "missing usage_data throws usageDataMissing")
        } catch AntigravityConnection.CLIError.usageDataMissing {
            expect(true, "missing usage_data throws usageDataMissing")
        }

        // Empty groups.
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[]}}"#))
            expect(false, "empty groups throws usageDataMissing")
        } catch AntigravityConnection.CLIError.usageDataMissing {
            expect(true, "empty groups throws usageDataMissing")
        }

        // All invalid fractions -> noValidBuckets.
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"b","window":"5h","remaining_fraction":2.0}]}]}}"#))
            expect(false, "all invalid remaining_fraction throws noValidBuckets")
        } catch AntigravityConnection.CLIError.noValidBuckets {
            expect(true, "all invalid remaining_fraction throws noValidBuckets")
        }

        // MARK: - C. Provider integration & error classification

        let recorder = CallRecorder()
        let observedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let fetchedUsage = try await AntigravityConnection.fetch(
            locate: { "/mock/agy" },
            environment: ["HTTPS_PROXY": "http://127.0.0.1:8888"],
            timeout: 15,
            now: observedNow
        ) { executable, arguments, environment, timeout in
            recorder.record(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
            return AntigravityConnection.CLIOutput(
                exitCode: 0,
                stdout: multiFixture,
                stderr: Data()
            )
        }
        let observed = recorder.snapshot()
        expect(observed.executable == "/mock/agy"
               && observed.arguments == ["usage", "--json"]
               && observed.timeout == 15
               && observed.environment["HTTPS_PROXY"] == "http://127.0.0.1:8888",
               "fetch invokes exact executable, arguments, environment, and timeout")
        expect(fetchedUsage.updatedAt == observedNow,
               "fetch records observation timestamp")

        do {
            _ = try await AntigravityConnection.fetch(locate: { nil }) { _, _, _, _ in
                fatalError("runner must not be called when CLI is missing")
            }
            expect(false, "missing CLI path throws cliNotFound without invoking runner")
        } catch AntigravityConnection.CLIError.cliNotFound {
            expect(true, "missing CLI path throws cliNotFound without invoking runner")
        }

        // Non-zero exit with auth error classifies as signInRequired.
        let authFailOut = AntigravityConnection.CLIOutput(
            exitCode: 1,
            stdout: Data(),
            stderr: data("Please sign in with agy login first.")
        )
        do {
            _ = try AntigravityConnection.processOutput(authFailOut)
            expect(false, "exit 1 auth stderr classifies as signInRequired")
        } catch AntigravityConnection.CLIError.signInRequired {
            expect(true, "exit 1 auth stderr classifies as signInRequired")
        }

        // Non-zero exit with network error classifies as networkFailure.
        let netFailOut = AntigravityConnection.CLIOutput(
            exitCode: 1,
            stdout: Data(),
            stderr: data("error: could not resolve host: network unreachable")
        )
        do {
            _ = try AntigravityConnection.processOutput(netFailOut)
            expect(false, "exit 1 network stderr classifies as networkFailure")
        } catch AntigravityConnection.CLIError.networkFailure {
            expect(true, "exit 1 network stderr classifies as networkFailure")
        }

        // Snapshot preservation on transient/non-login errors vs clearing on signInRequired.
        let nonLoginErrors: [AntigravityConnection.CLIError] = [
            .cliNotFound, .timeout, .networkFailure, .nonZeroExit(1),
            .emptyOutput, .invalidJSON, .nonSuccessStatus("ERROR"),
            .usageDataMissing, .noValidBuckets
        ]
        for error in nonLoginErrors {
            let desc = AntigravityConnection.describe(error)
            expect(!desc.needsLogin, "\(error) must not be classified as sign-in required")

            let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: error)
            expect(preserved.refreshFailed
                   && preserved.limits.count == parsed.limits.count
                   && preserved.updatedAt == parsed.updatedAt
                   && preserved.message == desc.message,
                   "\(error) preserves previous snapshot marked stale with accurate message")
        }

        let signInDesc = AntigravityConnection.describe(AntigravityConnection.CLIError.signInRequired)
        expect(signInDesc.needsLogin, "signInRequired sets needsLogin = true")
        let cleared = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.signInRequired)
        expect(cleared.needsLogin && cleared.limits.isEmpty && !cleared.refreshFailed,
               "signInRequired clears stale quota snapshot")

        // Never leak raw stderr into user-facing messages.
        let leakyFail = AntigravityConnection.describe(AntigravityConnection.CLIError.nonZeroExit(1))
        expect(!leakyFail.message.contains("token") && !leakyFail.message.contains("stderr"),
               "error message does not expose raw CLI stderr or sensitive terms")

        print("Antigravity CLI tests: \(failures) failures")
        if failures != 0 { exit(1) }
    }

    private final class CallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var executable = ""
        private var arguments: [String] = []
        private var environment: [String: String] = [:]
        private var timeout: TimeInterval = 0

        func record(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) {
            lock.lock()
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.timeout = timeout
            lock.unlock()
        }

        func snapshot() -> (executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            return (executable, arguments, environment, timeout)
        }
    }
}
