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

        // agy 1.6.3 usage --json, stripped of session metadata and free text.
        let commandSample = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly",
             "remaining_fraction":0.5254552960395813,"reset_time":"2026-12-28T01:34:02Z"},
            {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h",
             "remaining_fraction":0.4868137240409851,"reset_time":"2026-12-24T06:34:43Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},
            {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}
        ]}}}
        """
        let liveSample = try AntigravityConnection.parse(data(commandSample)).limits
        expect(liveSample.map(\.groupLabel) == ["Gemini Models", "Gemini Models", "Claude and GPT models", "Claude and GPT models"],
               "agy 1.6.3 preserves both quota groups")
        expect(liveSample.map(\.kind) == [.weekly, .session, .weekly, .session],
               "agy 1.6.3 preserves each group's weekly and five-hour windows")
        expect(liveSample.map(\.usedFraction) == [1 - 0.5254552960395813, 1 - 0.4868137240409851, 0, 0],
               "agy 1.6.3 converts remaining fractions exactly once")
        expect(liveSample.map(\.resetAt) == [Date(timeIntervalSince1970: 1798421642),
                                             Date(timeIntervalSince1970: 1798094083), nil, nil],
               "agy 1.6.3 preserves UTC resets and absent resets")
        do {
            _ = try AntigravityConnection.parse(data(commandSample.replacingOccurrences(of: "usage", with: "other")))
            expect(false, "rejects unrelated command data")
        } catch AntigravityConnection.CLIError.usageDataMissing {
            expect(true, "rejects unrelated command data")
        }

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
        expect(mixed.limits.count == 1 && mixed.limits[0].id == "id-window:id=valid&window=5h",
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

        // MARK: - D. R3-01 error classification & snapshot preservation

        let r3NetworkAuthCases: [String] = [
            "Unable to sign in: network unreachable",
            "not signed in: dial tcp connection refused",
            "authentication required: dns lookup failed",
            "Please sign in (offline)",
            "token expired while proxy unreachable",
            "proxy authentication required",
            "error: tls_error while checking session",
            "failed to sign in: i/o timeout",
            "connection reset by peer",
            "no such host",
            "could not resolve host",
            "timed out waiting for server"
        ]
        for message in r3NetworkAuthCases {
            let stderrOut = AntigravityConnection.CLIOutput(exitCode: 1, stdout: Data(), stderr: data(message))
            do {
                _ = try AntigravityConnection.processOutput(stderrOut)
                expect(false, "R3-01 stderr '\(message)' classifies as networkFailure")
            } catch AntigravityConnection.CLIError.networkFailure {
                let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.networkFailure)
                expect(!preserved.needsLogin
                       && preserved.refreshFailed
                       && preserved.limits.count == parsed.limits.count
                       && preserved.updatedAt == parsed.updatedAt,
                       "R3-01 stderr '\(message)' preserves previous snapshot with refreshFailed = true")
            }
        }

        // Structured UNAUTHENTICATED combined with network failure stays conservative (.networkFailure).
        let unauthNetJSON = data(#"{"status":"UNAUTHENTICATED","error":{"message":"Unable to sign in: network unreachable"}}"#)
        do {
            _ = try AntigravityConnection.parse(unauthNetJSON)
            expect(false, "R3-01 UNAUTHENTICATED JSON with network error classifies as networkFailure")
        } catch AntigravityConnection.CLIError.networkFailure {
            let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.networkFailure)
            expect(!preserved.needsLogin && preserved.refreshFailed && preserved.limits.count == parsed.limits.count,
                   "R3-01 UNAUTHENTICATED JSON with network error preserves previous snapshot")
        }

        // Non-zero exit with UNAUTHENTICATED JSON and network stderr also preserves snapshot.
        let unauthNetExit = AntigravityConnection.CLIOutput(
            exitCode: 1,
            stdout: data(#"{"status":"UNAUTHENTICATED","error":"Unable to sign in"}"#),
            stderr: data("network unreachable")
        )
        do {
            _ = try AntigravityConnection.processOutput(unauthNetExit)
            expect(false, "R3-01 exit 1 UNAUTHENTICATED with network stderr classifies as networkFailure")
        } catch AntigravityConnection.CLIError.networkFailure {
            let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.networkFailure)
            expect(!preserved.needsLogin && preserved.refreshFailed && preserved.limits.count == parsed.limits.count,
                   "R3-01 exit 1 UNAUTHENTICATED with network stderr preserves snapshot")
        }

        // Explicit sign-in/auth failures without network signals still set needsLogin = true and clear snapshot.
        let r3AuthCases: [String] = [
            "Not signed in. Run agy login.",
            "Please sign in first.",
            "Authentication required",
            "token expired",
            "session expired",
            "invalid_grant",
            "UNAUTHENTICATED",
            "no credentials"
        ]
        for message in r3AuthCases {
            let authOut = AntigravityConnection.CLIOutput(exitCode: 1, stdout: Data(), stderr: data(message))
            do {
                _ = try AntigravityConnection.processOutput(authOut)
                expect(false, "R3-01 auth error '\(message)' classifies as signInRequired")
            } catch AntigravityConnection.CLIError.signInRequired {
                let clearedAuth = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.signInRequired)
                expect(clearedAuth.needsLogin && clearedAuth.limits.isEmpty && !clearedAuth.refreshFailed,
                       "R3-01 auth error '\(message)' sets needsLogin = true and clears stale snapshot")
            }
        }

        // Ambiguous non-auth failure and words containing tls/eof substrings must not misclassify.
        let r3NonZeroCases: [String] = [
            "Unable to sign in: internal error",
            "error checking controls whereof",
            "internal error; do not reauthenticate",
            "server failure; don't re-authenticate",
            "transient failure; no need to sign in"
        ]
        for message in r3NonZeroCases {
            let nonZeroOut = AntigravityConnection.CLIOutput(exitCode: 7, stdout: Data(), stderr: data(message))
            do {
                _ = try AntigravityConnection.processOutput(nonZeroOut)
                expect(false, "R3-01 '\(message)' stays nonZeroExit(7)")
            } catch AntigravityConnection.CLIError.nonZeroExit(let code) {
                let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.nonZeroExit(code))
                expect(code == 7 && !preserved.needsLogin && preserved.refreshFailed && preserved.limits.count == parsed.limits.count,
                       "R3-01 '\(message)' preserves previous snapshot as nonZeroExit(7)")
            }
        }

        // Without prior snapshot, networkFailure does not set needsLogin or refreshFailed.
        let netNoPrev = AntigravityConnection.failedSnapshot(previous: nil, error: AntigravityConnection.CLIError.networkFailure)
        expect(!netNoPrev.needsLogin && !netNoPrev.refreshFailed && netNoPrev.limits.isEmpty,
               "R3-01 networkFailure without previous snapshot keeps needsLogin = false and refreshFailed = false")
        let signInNoPrev = AntigravityConnection.failedSnapshot(previous: nil, error: AntigravityConnection.CLIError.signInRequired)
        expect(signInNoPrev.needsLogin && !signInNoPrev.refreshFailed && signInNoPrev.limits.isEmpty,
               "R3-01 signInRequired without previous snapshot keeps needsLogin = true and refreshFailed = false")

        // Stale previous snapshot marked needsLogin = true is cleared back to false when preserving non-login failure.
        var dirtyPrev = parsed
        dirtyPrev.needsLogin = true
        let cleanedPrev = AntigravityConnection.failedSnapshot(previous: dirtyPrev, error: AntigravityConnection.CLIError.networkFailure)
        expect(!cleanedPrev.needsLogin && cleanedPrev.refreshFailed && cleanedPrev.limits.count == parsed.limits.count,
               "R3-01 preserved snapshot enforces needsLogin = false")

        // MARK: - E. R3-02 exact window classification

        let r3WindowFixture = data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              {
                "name": "Window Matrix",
                "buckets": [
                  { "id": "w-5h", "window": "5h", "remaining_fraction": 0.9 },
                  { "id": "w-week", "window": "week", "remaining_fraction": 0.8 },
                  { "id": "w-weekly", "window": "weekly", "remaining_fraction": 0.7 },
                  { "id": "w-5h-ws", "window": "  5H \n", "remaining_fraction": 0.6 },
                  { "id": "w-week-ws", "window": "\tWeek  ", "remaining_fraction": 0.5 },
                  { "id": "w-15h", "window": "15h", "remaining_fraction": 0.45 },
                  { "id": "w-15h-ws", "window": "  15H  ", "remaining_fraction": 0.44 },
                  { "id": "w-17d", "window": "17d", "remaining_fraction": 0.4 },
                  { "id": "w-17d-ws", "window": "  17D  ", "remaining_fraction": 0.39 },
                  { "id": "w-empty", "window": "", "name": "Gemini 5h Weekly", "remaining_fraction": 0.35 },
                  { "id": "w-space", "window": "   ", "description": "Resets every 5 hours / 7d", "remaining_fraction": 0.3 },
                  { "id": "w-missing", "name": "Claude Five Hour 7d", "remaining_fraction": 0.25 },
                  { "id": "w-unknown", "window": "25h", "remaining_fraction": 0.2 },
                  { "id": "w-biweekly", "window": "biweekly", "remaining_fraction": 0.15 },
                  { "id": "w-session-word", "window": "session", "remaining_fraction": 0.1 },
                  { "id": "w-extra", "window": "5h extra", "remaining_fraction": 0.05 },
                  { "id": "w-alias-5h", "window": "five_hour", "remaining_fraction": 0.95 },
                  { "id": "w-alias-7d", "window": "7d", "remaining_fraction": 0.85 }
                ]
              }
            ]
          }
        }
        """#)
        let r3Windows = try AntigravityConnection.parse(r3WindowFixture)
        let byID: [String: ConnectedLimit] = Dictionary(uniqueKeysWithValues: r3Windows.limits.map { limit in
            let rawID = limit.id
                .split(separator: "&").first
                .map { String($0.dropFirst("id-window:id=".count)) } ?? limit.id
            return (rawID, limit)
        })
        expect(r3Windows.limits.count == 18, "R3-02 retains all known and unknown window buckets without dropping any")
        expect(byID["w-5h"]?.kind == .session && byID["w-5h"]?.label == "5h", "R3-02 maps '5h' to .session")
        expect(byID["w-week"]?.kind == .weekly && byID["w-week"]?.label == "week", "R3-02 maps 'week' to .weekly")
        expect(byID["w-weekly"]?.kind == .weekly && byID["w-weekly"]?.label == "week", "R3-02 maps 'weekly' to .weekly")
        expect(byID["w-5h-ws"]?.kind == .session && byID["w-5h-ws"]?.label == "5h", "R3-02 trims and lowercases '  5H \\n' to .session")
        expect(byID["w-week-ws"]?.kind == .weekly && byID["w-week-ws"]?.label == "week", "R3-02 trims and lowercases '\\tWeek  ' to .weekly")
        expect(byID["w-15h"]?.kind == .other && byID["w-15h"]?.label == "15h", "R3-02 preserves '15h' as .other")
        expect(byID["w-15h-ws"]?.kind == .other && byID["w-15h-ws"]?.label == "15H", "R3-02 preserves trimmed '  15H  ' as .other")
        expect(byID["w-17d"]?.kind == .other && byID["w-17d"]?.label == "17d", "R3-02 preserves '17d' as .other")
        expect(byID["w-17d-ws"]?.kind == .other && byID["w-17d-ws"]?.label == "17D", "R3-02 preserves trimmed '  17D  ' as .other")
        expect(byID["w-empty"]?.kind == .other, "R3-02 empty window stays .other and ignores model name")
        expect(byID["w-space"]?.kind == .other, "R3-02 whitespace window stays .other and ignores description")
        expect(byID["w-missing"]?.kind == .other, "R3-02 missing window stays .other and ignores model name")
        expect(byID["w-unknown"]?.kind == .other && byID["w-unknown"]?.label == "25h", "R3-02 '25h' stays .other")
        expect(byID["w-biweekly"]?.kind == .other && byID["w-biweekly"]?.label == "biweekly", "R3-02 'biweekly' stays .other")
        expect(byID["w-session-word"]?.kind == .other && byID["w-session-word"]?.label == "session", "R3-02 'session' stays .other")
        expect(byID["w-extra"]?.kind == .other && byID["w-extra"]?.label == "5h extra", "R3-02 '5h extra' stays .other")
        expect(byID["w-alias-5h"]?.kind == .session, "R3-02 exact alias 'five_hour' maps to .session")
        expect(byID["w-alias-7d"]?.kind == .weekly, "R3-02 exact alias '7d' maps to .weekly")

        // MARK: - F. R3-03 composite group/bucket/window identity & dedupe

        // 1. Same name, different windows, missing IDs (including distinct .other windows).
        let sameNameDiffWindow = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Gemini Models",
              "buckets": [
                { "name": "Usage", "window": "5h", "remaining_fraction": 0.7 },
                { "name": "Usage", "window": "week", "remaining_fraction": 0.4 },
                { "name": "Usage", "window": "15h", "remaining_fraction": 0.6 },
                { "name": "Usage", "window": "30d", "remaining_fraction": 0.5 }
              ]
            }]
          }
        }
        """#))
        expect(sameNameDiffWindow.limits.count == 4
               && Set(sameNameDiffWindow.limits.map(\.id)).count == 4
               && sameNameDiffWindow.limits.map(\.kind) == [.session, .weekly, .other, .other],
               "R3-03 same name + different windows without IDs are all preserved with distinct IDs")

        // 2. Same name, same window, missing IDs (including case/whitespace variants) with conflicting fractions -> unavailable (R9-04).
        let sameNameSameWindow = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Gemini Models",
              "buckets": [
                { "name": "Usage", "window": "5h", "remaining_fraction": 0.8 },
                { "name": " usage ", "window": " 5H ", "remaining_fraction": 0.2 }
              ]
            }]
          }
        }
        """#))
        expect(sameNameSameWindow.limits.count == 1
               && sameNameSameWindow.limits[0].usedFraction == nil
               && sameNameSameWindow.limits[0].resetAt == nil,
               "R3-03/R9-04 duplicate name + window with conflicting fractions marks bucket unavailable")

        // 3. Different names, same window, missing IDs -> both preserved.
        let diffNameSameWindow = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Gemini Models",
              "buckets": [
                { "name": "Alpha", "window": "5h", "remaining_fraction": 0.9 },
                { "name": "Beta", "window": "5h", "remaining_fraction": 0.3 }
              ]
            }]
          }
        }
        """#))
        expect(diffNameSameWindow.limits.count == 2
               && Set(diffNameSameWindow.limits.map(\.id)).count == 2,
               "R3-03 different names + same window without IDs are both preserved")

        // 4. Same explicit ID + same window repeated -> deduped; same explicit ID + different windows -> both preserved.
        let explicitIDWindows = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Gemini Models",
              "buckets": [
                { "id": "shared-quota", "name": "Quota", "window": "5h", "remaining_fraction": 0.75 },
                { "id": "shared-quota", "name": "Quota", "window": " 5H ", "remaining_fraction": 0.1 },
                { "id": "shared-quota", "name": "Quota", "window": "week", "remaining_fraction": 0.5 },
                { "id": "unique-5h", "window": "5h", "remaining_fraction": 0.6 },
                { "id": "unique-5h", "window": "5h", "remaining_fraction": 0.2 }
              ]
            }]
          }
        }
        """#))
        expect(explicitIDWindows.limits.count == 3
               && Set(explicitIDWindows.limits.map(\.id)).count == 3,
               "R3-03 same explicit ID keeps distinct windows and deduplicates identical ID+window")
        expect(explicitIDWindows.limits.contains(where: { $0.id == "id-window:id=unique-5h&window=5h" && $0.usedFraction == nil && $0.resetAt == nil }),
               "R3-03/R9-04 explicit ID uses canonical id-window identity and marks conflicting fractions unavailable")

        // 5 & 6. Same bucket name across different groups (by name and by group.id).
        let crossGroup = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              { "name": "Gemini Models", "buckets": [{ "name": "Usage", "window": "5h", "remaining_fraction": 0.9 }] },
              { "name": "Claude Models", "buckets": [{ "name": "Usage", "window": "5h", "remaining_fraction": 0.8 }] },
              { "id": "team-a", "name": "Shared Group", "buckets": [{ "name": "Usage", "window": "5h", "remaining_fraction": 0.7 }] },
              { "id": "team-b", "name": "Shared Group", "buckets": [{ "name": "Usage", "window": "5h", "remaining_fraction": 0.6 }] }
            ]
          }
        }
        """#))
        expect(crossGroup.limits.count == 4
               && Set(crossGroup.limits.map(\.groupID)) == ["Gemini Models", "Claude Models", "group-id:team-a", "group-id:team-b"],
               "R3-03 buckets with same name in distinct groups (by name or namespaced group.id) are all preserved")

        // 7. Mixed explicit ID and missing ID in same group + delimiter collision safety.
        let mixedIDs = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Mixed",
              "buckets": [
                { "id": "usage-5h", "name": "Usage", "window": "5h", "remaining_fraction": 0.9 },
                { "name": "Usage", "window": "5h", "remaining_fraction": 0.8 },
                { "id": "usage-5h", "name": "Usage", "window": "5h", "remaining_fraction": 0.1 },
                { "name": "Usage", "window": "week", "remaining_fraction": 0.7 },
                { "id": "Usage|5h", "name": "Usage", "window": "5h", "remaining_fraction": 0.6 }
              ]
            }]
          }
        }
        """#))
        expect(mixedIDs.limits.count == 4 && Set(mixedIDs.limits.map(\.id)).count == 4,
               "R3-03 mixed explicit/missing IDs and delimiter characters stay isolated without losing entries")

        // Anonymous buckets without id, name, window, or description remain distinct by index.
        let anonymousBuckets = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Anon",
              "buckets": [
                { "remaining_fraction": 0.9 },
                { "remaining_fraction": 0.4 }
              ]
            }]
          }
        }
        """#))
        expect(anonymousBuckets.limits.count == 2 && Set(anonymousBuckets.limits.map(\.id)).count == 2,
               "R3-03 completely anonymous buckets remain distinct")

        // MARK: - G. R3-04 reset_time single-bucket fault tolerance

        let mixedResetFixture = data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "Reset Matrix",
              "buckets": [
                { "id": "r-valid-z", "window": "5h", "remaining_fraction": 0.9, "reset_time": "2099-06-01T12:00:00Z" },
                { "id": "r-valid-frac", "window": "weekly", "remaining_fraction": 0.85, "reset_time": "2099-06-07T00:00:00.500Z" },
                { "id": "r-valid-tz", "window": "15h", "remaining_fraction": 0.8, "reset_time": "2099-06-01T21:00:00+09:00" },
                { "id": "r-missing", "window": "16h", "remaining_fraction": 0.75 },
                { "id": "r-null", "window": "17h", "remaining_fraction": 0.7, "reset_time": null },
                { "id": "r-empty", "window": "18h", "remaining_fraction": 0.65, "reset_time": "" },
                { "id": "r-space", "window": "19h", "remaining_fraction": 0.6, "reset_time": "   " },
                { "id": "r-bad-str", "window": "20h", "remaining_fraction": 0.55, "reset_time": "not-a-date" },
                { "id": "r-bad-date", "window": "21h", "remaining_fraction": 0.5, "reset_time": "2099-13-45T99:99:99Z" },
                { "id": "r-epoch0", "window": "22h", "remaining_fraction": 0.45, "reset_time": "1970-01-01T00:00:00Z" },
                { "id": "r-num-int", "window": "23h", "remaining_fraction": 0.4, "reset_time": 1735689600 },
                { "id": "r-num-float", "window": "24h", "remaining_fraction": 0.35, "reset_time": 12.5 },
                { "id": "r-bool-true", "window": "25h", "remaining_fraction": 0.3, "reset_time": true },
                { "id": "r-bool-false", "window": "26h", "remaining_fraction": 0.25, "reset_time": false },
                { "id": "r-obj", "window": "27h", "remaining_fraction": 0.2, "reset_time": { "seconds": 123 } },
                { "id": "r-arr", "window": "28h", "remaining_fraction": 0.15, "reset_time": [1, 2, 3] },
                { "id": "r-disabled-bad", "window": "29h", "disabled": true, "remaining_fraction": 0.9, "reset_time": 999 }
              ]
            }]
          }
        }
        """#)
        let mixedReset = try AntigravityConnection.parse(mixedResetFixture)
        let resetByID: [String: ConnectedLimit] = Dictionary(uniqueKeysWithValues: mixedReset.limits.map { limit in
            let rawID = limit.id
                .split(separator: "&").first
                .map { String($0.dropFirst("id-window:id=".count)) } ?? limit.id
            return (rawID, limit)
        })
        expect(mixedReset.limits.count == 16, "R3-04 malformed reset_time values never drop valid sibling buckets (disabled excluded)")
        expect(resetByID["r-valid-z"]?.resetAt != nil && resetByID["r-valid-frac"]?.resetAt != nil && resetByID["r-valid-tz"]?.resetAt != nil,
               "R3-04 valid ISO8601 reset_time strings (Z, fractional seconds, timezone offset) parse properly")
        expect(resetByID["r-valid-z"]?.resetAt == resetByID["r-valid-tz"]?.resetAt,
               "R3-04 timezone offset ISO8601 parses to the same instant as UTC")
        for nilID in ["r-missing", "r-null", "r-empty", "r-space", "r-bad-str", "r-bad-date", "r-epoch0", "r-num-int", "r-num-float", "r-bool-true", "r-bool-false", "r-obj", "r-arr"] {
            expect(resetByID[nilID] != nil && resetByID[nilID]?.resetAt == nil,
                   "R3-04 '\(nilID)' keeps valid quota with resetAt == nil")
        }

        // All buckets have malformed reset_time values but valid remaining_fraction -> parse still succeeds.
        let allBadReset = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [{
              "name": "All Bad Reset",
              "buckets": [
                { "id": "b1", "window": "5h", "remaining_fraction": 0.7, "reset_time": 12345 },
                { "id": "b2", "window": "week", "remaining_fraction": 0.4, "reset_time": true },
                { "id": "b3", "window": "15h", "remaining_fraction": 0.2, "reset_time": "invalid" }
              ]
            }]
          }
        }
        """#))
        expect(allBadReset.limits.count == 3 && allBadReset.limits.allSatisfy { $0.resetAt == nil },
               "R3-04 all invalid reset_time values still return all valid quota buckets with nil resetAt")

        // MARK: - H. R3-R1-01 nested error + top-level network message & transport error codes

        let p101Payloads: [(name: String, json: String)] = [
            ("status=ERROR nested UNAUTHENTICATED + top message",
             #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED","code":"UNAUTHENTICATED"},"message":"network unreachable"}"#),
            ("status=UNAUTHENTICATED nested code + top message",
             #"{"status":"UNAUTHENTICATED","error":{"code":"UNAUTHENTICATED"},"message":"network unreachable"}"#),
            ("string error + top message network",
             #"{"status":"ERROR","error":"Not signed in","message":"dial tcp: connection refused"}"#),
            ("nested details array network",
             #"{"status":"UNAUTHENTICATED","error":{"code":"UNAUTHENTICATED","details":[{"reason":"ECONNRESET"}]}}"#),
            ("top-level ETIMEDOUT",
             #"{"status":"UNAUTHENTICATED","error":{"code":"UNAUTHENTICATED"},"message":"ETIMEDOUT"}"#),
            ("nested ECONNREFUSED",
             #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED","message":"ECONNREFUSED"}}"#),
            ("top-level broken pipe",
             #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED"},"message":"write: broken pipe"}"#)
        ]
        for (name, json) in p101Payloads {
            for code: Int32 in [0, 1] {
                let out = AntigravityConnection.CLIOutput(exitCode: code, stdout: data(json), stderr: Data())
                do {
                    _ = try AntigravityConnection.processOutput(out)
                    expect(false, "R3-R1-01 \(name) exit=\(code) classifies as networkFailure")
                } catch AntigravityConnection.CLIError.networkFailure {
                    let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.networkFailure)
                    expect(!preserved.needsLogin && preserved.refreshFailed
                           && preserved.limits.count == parsed.limits.count
                           && preserved.updatedAt == parsed.updatedAt,
                           "R3-R1-01 \(name) exit=\(code) preserves previous snapshot")
                }
            }
        }
        // POSIX transport codes in stderr alongside UNAUTHENTICATED status.
        for transport in ["ECONNRESET", "ETIMEDOUT", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH"] {
            let out = AntigravityConnection.CLIOutput(
                exitCode: 1,
                stdout: data(#"{"status":"UNAUTHENTICATED"}"#),
                stderr: data(transport)
            )
            do {
                _ = try AntigravityConnection.processOutput(out)
                expect(false, "R3-R1-01 stderr \(transport) classifies as networkFailure")
            } catch AntigravityConnection.CLIError.networkFailure {
                let preserved = AntigravityConnection.failedSnapshot(previous: parsed, error: AntigravityConnection.CLIError.networkFailure)
                expect(!preserved.needsLogin && preserved.refreshFailed && preserved.limits.count == parsed.limits.count,
                       "R3-R1-01 stderr \(transport) preserves previous snapshot")
            }
        }

        // MARK: - I. R3-R1-02 sibling-independent canonical IDs & collision safety

        let p102Only5h = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8}]}]}}"#))
        let p102Both = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8},{"id":"quota-A","window":"week","remaining_fraction":0.2}]}]}}"#))
        let p102Reversed = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"week","remaining_fraction":0.2},{"id":"quota-A","window":"5h","remaining_fraction":0.8}]}]}}"#))
        let p102OnlyWeek = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"week","remaining_fraction":0.2}]}]}}"#))
        let p102SiblingBad = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8},{"id":"quota-A","window":"week","remaining_fraction":1.1}]}]}}"#))
        let p102SiblingDisabled = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8},{"id":"quota-A","window":"week","disabled":true,"remaining_fraction":0.2}]}]}}"#))

        let id5h = p102Only5h.limits[0].id
        expect(id5h == "id-window:id=quota-A&window=5h", "R3-R1-02 P1-02 canonical 5h ID")
        expect(p102Both.limits.count == 2
               && p102Both.limits.first(where: { $0.kind == .session })?.id == id5h
               && p102Both.limits.first(where: { $0.kind == .weekly })?.id == "id-window:id=quota-A&window=week",
               "R3-R1-02 P1-02 adding week sibling preserves 5h ID and creates distinct week ID")
        expect(p102Reversed.limits.first(where: { $0.kind == .session })?.id == id5h
               && p102Reversed.limits.first(where: { $0.kind == .weekly })?.id == "id-window:id=quota-A&window=week",
               "R3-R1-02 P1-02 reversing order preserves both canonical IDs")
        expect(p102OnlyWeek.limits.count == 1 && p102OnlyWeek.limits[0].id != id5h,
               "R3-R1-02 P1-02 lone week sibling never reuses 5h ID")
        expect(p102SiblingBad.limits[0].id == id5h && p102SiblingDisabled.limits[0].id == id5h,
               "R3-R1-02 disabling or corrupting sibling never mutates 5h ID")

        // I05: week vs 7d and 5h vs 18000s keep distinct raw normalized window keys.
        let aliasDistinct = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.8},{"id":"x","window":"7d","remaining_fraction":0.4},{"id":"y","window":"5h","remaining_fraction":0.7},{"id":"y","window":"18000s","remaining_fraction":0.3}]}]}}"#))
        expect(aliasDistinct.limits.count == 4 && Set(aliasDistinct.limits.map(\.id)).count == 4,
               "R3-R1-02 I05 distinct raw window aliases remain distinct under same official ID")

        // I11: official group.id "G" cannot collide with unnamed-ID group named "G".
        let groupNamespace = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"A","buckets":[{"id":"x","window":"5h","remaining_fraction":0.8}]},{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.2}]}]}}"#))
        expect(groupNamespace.limits.count == 2 && Set(groupNamespace.limits.map(\.groupID)) == ["group-id:G", "G"],
               "R3-R1-02 I11 namespaced group.id does not collide with group name")

        // I12: official id literally equal to legacy fallback format stays disjoint from missing-ID bucket.
        let literalFallbackID = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"fallback:name=q&window=5h","window":"5h","remaining_fraction":0.8},{"name":"Q","window":"5h","remaining_fraction":0.2}]}]}}"#))
        expect(literalFallbackID.limits.count == 2 && Set(literalFallbackID.limits.map(\.id)).count == 2,
               "R3-R1-02 I12 official id matching fallback format stays disjoint from missing-ID bucket")

        // I14: missing id and name with same window but distinct descriptions stay distinct.
        let descDisambig = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"description":"Alpha","window":"5h","remaining_fraction":0.9},{"description":"Beta","window":"5h","remaining_fraction":0.3}]}]}}"#))
        expect(descDisambig.limits.count == 2 && Set(descDisambig.limits.map(\.id)).count == 2,
               "R3-R1-02 I14 missing id/name with distinct descriptions stay distinct")

        // I17: ASCII pipe '|' in group and bucket IDs cannot collide in ConnectedUsage.historyKey.
        let pipeA = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a|b","name":"G1","buckets":[{"id":"c","window":"5h","remaining_fraction":0.8}]}]}}"#))
        let pipeB = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G2","buckets":[{"id":"b|c","window":"5h","remaining_fraction":0.2}]}]}}"#))
        expect(pipeA.historyKey(provider: .antigravity, limit: pipeA.limits[0]) !=
               pipeB.historyKey(provider: .antigravity, limit: pipeB.limits[0]),
               "R3-R1-02 I17 pipe characters in group/bucket IDs produce distinct historyKeys")

        // Fallback IDs include group info and stay stable across reordering.
        let fbForward = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"name":"Usage","window":"15h","remaining_fraction":0.7},{"name":"Usage","window":"17d","remaining_fraction":0.5},{"name":"Usage","window":"30d","remaining_fraction":0.3}]}]}}"#))
        let fbReverse = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"name":"Usage","window":"30d","remaining_fraction":0.3},{"name":"Usage","window":"17d","remaining_fraction":0.5},{"name":"Usage","window":"15h","remaining_fraction":0.7}]}]}}"#))
        let mapFwd = Dictionary(uniqueKeysWithValues: fbForward.limits.map { ($0.label, $0.id) })
        let mapRev = Dictionary(uniqueKeysWithValues: fbReverse.limits.map { ($0.label, $0.id) })
        expect(mapFwd == mapRev && mapFwd.values.allSatisfy { $0.hasPrefix("fallback:group=") },
               "R3-R1-02 I04 fallback IDs include group info and are order-independent")

        // R3-R1-04 extra: duplicate bucket valid vs invalid reset_time ordering & real zero vs full usage.
        let zeroAndFull = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"z0","window":"5h","remaining_fraction":0,"reset_time":123},{"id":"z1","window":"week","remaining_fraction":1,"reset_time":{"bad":true}}]}]}}"#))
        expect(zeroAndFull.limits.count == 2
               && zeroAndFull.limits[0].usedFraction == 1.0 && zeroAndFull.limits[0].resetAt == nil
               && zeroAndFull.limits[1].usedFraction == 0.0 && zeroAndFull.limits[1].resetAt == nil,
               "R3-R1-04 R05 real 0% and 100% preserved with nil resetAt on invalid types")

        // MARK: - J. R7-02 strict calendar validation for reset_time
        let invalidDates = [
            "2099-02-30T00:00:00Z",
            "2099-02-29T00:00:00Z",
            "2100-02-29T00:00:00Z",
            "2099-04-31T00:00:00Z",
            "2099-13-01T00:00:00Z",
            "2099-01-01T24:00:00Z",
            "2099-01-01T23:59:60Z",
            "2099-01-01T00:00:00+24:00",
            "2099-01-01T00:00:00+00:60",
            "2099-01-01T00:00:00",
            "1970-01-01T00:00:00Z"
        ]
        for bad in invalidDates {
            let payload = #"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"bad","window":"5h","remaining_fraction":0.5,"reset_time":"\#(bad)"},{"id":"good","window":"week","remaining_fraction":0.2,"reset_time":"2024-02-29T12:34:56.500+09:00"}]}]}}"#
            let u = try AntigravityConnection.parse(data(payload))
            let badLimit = u.limits.first { $0.kind == .session }
            let goodLimit = u.limits.first { $0.kind == .weekly }
            expect(badLimit?.resetAt == nil && abs((badLimit?.usedFraction ?? -1) - 0.5) < 0.0001
                   && goodLimit?.resetAt == ProviderPayload.date("2024-02-29T03:34:56.500Z"),
                   "R7-02 invalid reset_time '\(bad)' becomes nil without affecting valid sibling")
        }
        let centuryLeap = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"leap","window":"5h","remaining_fraction":0.5,"reset_time":"2000-02-29T00:00:00Z"},{"id":"frac","window":"week","remaining_fraction":0.5,"reset_time":"2099-01-01T00:00:00.250Z"}]}]}}"#))
        expect(centuryLeap.limits[0].resetAt == ProviderPayload.date("2000-02-29T00:00:00Z")
               && centuryLeap.limits[1].resetAt == ProviderPayload.date("2099-01-01T00:00:00.250Z"),
               "R7-02 valid leap day (2000-02-29) and fractional seconds remain exact")

        // MARK: - K. R7-04 negated auth wording & R7-05 proxy description vs proxy failure
        let r7AuthCases: [(String, Int32, String, String, AntigravityConnection.CLIError)] = [
            ("do not reauthenticate", 7, "", "internal error; do not reauthenticate", .nonZeroExit(7)),
            ("no need to sign in", 7, "", "ok; no need to sign in", .nonZeroExit(7)),
            ("no credentials required", 1, "", "no credentials required", .nonZeroExit(1)),
            ("no authentication required", 7, "", "no authentication required for probe", .nonZeroExit(7)),
            ("not an authentication error", 7, "", "not an authentication error", .nonZeroExit(7)),
            ("not authenticated due to network", 1, "", "not authenticated due to network", .networkFailure),
            ("negated + invalid_grant", 1, "", "no credentials required; error: invalid_grant", .signInRequired),
            ("negated + UNAUTHENTICATED", 1, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"}}"#, "do not reauthenticate", .signInRequired),
            ("explicit UNAUTHENTICATED", 1, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"}}"#, "", .signInRequired),
            ("explicit invalid_grant", 1, "", "invalid_grant", .signInRequired),
            ("invalid_grant; proxy enabled", 1, "", "invalid_grant; proxy enabled", .signInRequired),
            ("proxy enabled alone", 7, "", "internal error; proxy enabled", .nonZeroExit(7)),
            ("using proxy config", 7, "", "using proxy http://127.0.0.1:7890", .nonZeroExit(7)),
            ("proxy authentication required", 1, "", "proxy authentication required", .networkFailure),
            ("proxy error", 1, "", "proxy error", .networkFailure),
            ("failed to connect to proxy", 1, "", "failed to connect to proxy", .networkFailure),
            ("UNAUTHENTICATED + proxy connection refused", 1, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"}}"#, "proxy connection refused", .networkFailure),
            ("invalid_grant + proxy timed out", 1, "", "invalid_grant; proxy timed out", .networkFailure)
        ]
        for (name, code, out, err, expectedError) in r7AuthCases {
            do {
                _ = try AntigravityConnection.processOutput(.init(exitCode: code, stdout: data(out), stderr: data(err)))
                expect(false, "R7-04/05 \(name) throws \(expectedError)")
            } catch let actual as AntigravityConnection.CLIError {
                expect(actual == expectedError, "R7-04/05 \(name) classifies as \(expectedError) (got \(actual))")
            }
        }

        // MARK: - L. R7-06 malformed non-string group.id isolation
        let mixedGroupIDs = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              { "id": 42, "name": "Good", "buckets": [{ "id": "bad-num", "window": "5h", "remaining_fraction": 0.1 }] },
              { "id": true, "name": "BoolGroup", "buckets": [{ "id": "bad-bool", "window": "5h", "remaining_fraction": 0.2 }] },
              { "id": {}, "name": "ObjGroup", "buckets": [{ "id": "bad-obj", "window": "5h", "remaining_fraction": 0.3 }] },
              { "id": [], "name": "ArrGroup", "buckets": [{ "id": "bad-arr", "window": "5h", "remaining_fraction": 0.4 }] },
              { "id": "good-id", "name": "Good", "buckets": [{ "id": "g1", "window": "week", "remaining_fraction": 0.8 }] },
              { "name": "UnnamedID", "buckets": [{ "id": "u1", "window": "5h", "remaining_fraction": 0.6 }] }
            ]
          }
        }
        """#))
        expect(mixedGroupIDs.limits.count == 2
               && Set(mixedGroupIDs.limits.map(\.groupID)) == ["group-id:good-id", "UnnamedID"],
               "R7-06 invalid non-string group.id groups are isolated without merging or failing valid groups")
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":42,"name":"OnlyBad","buckets":[{"id":"b1","window":"5h","remaining_fraction":0.5}]}]}}"#))
            expect(false, "R7-06 all-invalid group.id response yields noValidBuckets")
        } catch AntigravityConnection.CLIError.noValidBuckets {
            expect(true, "R7-06 all-invalid group.id response yields noValidBuckets")
        }

        // MARK: - M. R7-07 order-independent duplicate bucket reset_time merging
        let dupBadThenGood = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"bad"},{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"}]}]}}"#))
        let dupGoodThenBad = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"},{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"bad"}]}]}}"#))
        let expectedDupDate = ProviderPayload.date("2099-01-01T05:00:00Z")
        expect(dupBadThenGood.limits.count == 1 && dupBadThenGood.limits[0].resetAt == expectedDupDate
               && dupGoodThenBad.limits.count == 1 && dupGoodThenBad.limits[0].resetAt == expectedDupDate,
               "R7-07 duplicate bucket keeps single valid reset_time regardless of order")
        let dupEquivTZ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"},{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T14:00:00+09:00"}]}]}}"#))
        expect(dupEquivTZ.limits.count == 1 && dupEquivTZ.limits[0].resetAt == expectedDupDate,
               "R7-07 duplicate bucket deduplicates equivalent timestamps across time zones")
        let dupConflict1 = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"},{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-02T05:00:00Z"}]}]}}"#))
        let dupConflict2 = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-02T05:00:00Z"},{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-01T05:00:00Z"}]}]}}"#))
        expect(dupConflict1.limits.count == 1 && dupConflict1.limits[0].resetAt == nil
               && dupConflict2.limits.count == 1 && dupConflict2.limits[0].resetAt == nil,
               "R7-07 conflicting valid reset_time values conservatively yield nil regardless of order")

        // MARK: - N. R9-02 systematic negated auth wording & TLS/SSL config vs failure
        let r9AuthCases: [(String, Int32, String, String, AntigravityConnection.CLIError)] = [
            // Negated auth phrasing (R8 repro & systematic variants)
            ("not necessary to reauthenticate", 1, "", "not necessary to reauthenticate", .nonZeroExit(1)),
            ("Not necessary to re-authenticate!", 1, "", "Not necessary to re-authenticate!", .nonZeroExit(1)),
            ("It's unnecessary to reauthenticate.", 1, "", "It’s unnecessary to reauthenticate.", .nonZeroExit(1)),
            ("not needed to sign in", 7, "", "not needed to sign in", .nonZeroExit(7)),
            ("not required to log in", 7, "", "not required to log in", .nonZeroExit(7)),
            ("need not reauthenticate", 7, "", "need not reauthenticate", .nonZeroExit(7)),
            ("needn't sign in", 7, "", "needn't sign in", .nonZeroExit(7)),
            ("no need to provide credentials", 7, "", "no need to provide credentials", .nonZeroExit(7)),
            ("no need to supply credentials", 7, "", "no need to supply credentials", .nonZeroExit(7)),
            ("without providing credentials", 7, "", "without providing credentials", .nonZeroExit(7)),
            ("without reauthenticating", 7, "", "without reauthenticating", .nonZeroExit(7)),
            ("does not require reauthentication", 7, "", "does not require reauthentication", .nonZeroExit(7)),
            ("not requiring credentials", 7, "", "not requiring credentials", .nonZeroExit(7)),
            ("reauthentication is not required", 7, "", "reauthentication is not required", .nonZeroExit(7)),
            ("login is not necessary", 7, "", "login is not necessary", .nonZeroExit(7)),
            ("no login necessary", 7, "", "no login necessary", .nonZeroExit(7)),
            ("credentials are not required", 7, "", "credentials are not required", .nonZeroExit(7)),
            ("no credentials needed", 7, "", "no credentials needed", .nonZeroExit(7)),
            ("not necessary to be signed in", 7, "", "not necessary to be signed in", .nonZeroExit(7)),
            ("skipping authentication", 7, "", "skipping authentication", .nonZeroExit(7)),
            ("authentication required: false", 7, "", "authentication required: false", .nonZeroExit(7)),
            ("sign_in_required=false", 7, "", "sign_in_required=false", .nonZeroExit(7)),
            ("auth config loaded", 7, "", "auth config loaded; mode=local", .nonZeroExit(7)),
            ("TLS enabled alone", 7, "", "TLS enabled", .nonZeroExit(7)),
            ("SSL 1.3 enabled alone", 7, "", "SSL 1.3 enabled", .nonZeroExit(7)),
            // Negated phrase must NOT mask independent positive auth failure evidence
            ("negated + invalid_grant", 1, "", "not necessary to reauthenticate; error: invalid_grant", .signInRequired),
            // R11-02 formal rule change: quoted/referenced login command suggestion alone is not auth failure evidence.
            ("negated + agy login suggestion (R11-02)", 1, "", "not necessary to reauthenticate. Please run agy login.", .nonZeroExit(1)),
            ("negated + session expired", 1, "", "no credentials needed, because session expired", .signInRequired),
            ("nested UNAUTHENTICATED + top negated", 1, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"},"message":"not necessary to reauthenticate"}"#, "", .signInRequired),
            // Bare "no credentials" / "no credentials found" remain positive auth failures
            ("no credentials found", 1, "", "no credentials found", .signInRequired),
            ("no credentials available", 1, "", "no credentials available", .signInRequired),
            ("no credentials configured", 1, "", "no credentials configured", .signInRequired),
            // Config wording must NOT mask real auth failure
            ("invalid_grant; TLS enabled", 1, "", "invalid_grant; TLS enabled", .signInRequired),
            ("invalid_grant; SSL 1.3 enabled", 1, "", "invalid_grant; SSL 1.3 enabled", .signInRequired),
            ("invalid_grant; proxy enabled", 1, "", "invalid_grant; proxy enabled", .signInRequired),
            // Real TLS/SSL/network transport failures take precedence over auth wording
            ("invalid_grant + tls handshake timeout", 1, "", "invalid_grant; tls handshake timeout", .networkFailure),
            ("UNAUTHENTICATED + ssl certificate verify failed", 1, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"}}"#, "ssl certificate verify failed", .networkFailure),
            ("nested error tls_error", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"tls_error"}}"#, "", .networkFailure),
            ("nested negated error only", 1, #"{"status":"ERROR","error":{"message":"not necessary to reauthenticate"}}"#, "", .nonSuccessStatus("ERROR")),
            ("stdout+stderr mixed negated and network", 1, "not necessary to reauthenticate", "connection reset", .networkFailure),
            ("stdout+stderr mixed negated and auth", 1, "not necessary to reauthenticate", "token expired", .signInRequired)
        ]
        for (name, code, out, err, expectedError) in r9AuthCases {
            do {
                _ = try AntigravityConnection.processOutput(.init(exitCode: code, stdout: data(out), stderr: data(err)))
                expect(false, "R9-02 \(name) throws \(expectedError)")
            } catch let actual as AntigravityConnection.CLIError {
                expect(actual == expectedError, "R9-02 \(name) classifies as \(expectedError) (got \(actual))")
            }
        }

        // MARK: - O. R9-03 group ID namespace isolation & stability
        let r9ColFwd = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"Official","buckets":[{"id":"x","window":"5h","remaining_fraction":0.8}]},{"name":"group-id:a","buckets":[{"id":"x","window":"5h","remaining_fraction":0.2}]}]}}"#))
        let r9ColRev = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"group-id:a","buckets":[{"id":"x","window":"5h","remaining_fraction":0.2}]},{"id":"a","name":"Official","buckets":[{"id":"x","window":"5h","remaining_fraction":0.8}]}]}}"#))
        expect(r9ColFwd.limits.count == 2 && r9ColRev.limits.count == 2
               && Set(r9ColFwd.limits.map(\.groupID)) == ["group-id:a", "group-name:group-id%3Aa"]
               && Set(r9ColFwd.limits.map(\.groupID)) == Set(r9ColRev.limits.map(\.groupID)),
               "R9-03 official id='a' and missing-id name='group-id:a' stay disjoint regardless of order")

        let r9ReservedMatrix = try AntigravityConnection.parse(data(#"""
        {
          "status": "SUCCESS",
          "usage_data": {
            "groups": [
              { "id": "group-id:a", "name": "OfficialPrefixed", "buckets": [{ "id": "k", "window": "5h", "remaining_fraction": 0.9 }] },
              { "name": "group-name:foo", "buckets": [{ "id": "k", "window": "5h", "remaining_fraction": 0.8 }] },
              { "description": "group-id:a", "buckets": [{ "id": "k", "window": "5h", "remaining_fraction": 0.7 }] },
              { "name": "a=b&c%3Ad|e", "buckets": [{ "window": "5h", "remaining_fraction": 0.6 }] },
              { "name": "模型组-αβγ", "buckets": [{ "window": "5h", "remaining_fraction": 0.5 }] },
              { "name": "Foo", "buckets": [{ "id": "k", "window": "5h", "remaining_fraction": 0.4 }] },
              { "description": "Foo", "buckets": [{ "id": "k", "window": "5h", "remaining_fraction": 0.3 }] },
              { "id": null, "name": "", "description": "  ", "buckets": [{ "id": "empty-grp", "window": "5h", "remaining_fraction": 0.2 }] },
              { "id": 123, "name": "InvalidType", "buckets": [{ "id": "bad", "window": "5h", "remaining_fraction": 0.1 }] }
            ]
          }
        }
        """#))
        expect(r9ReservedMatrix.limits.count == 8
               && Set(r9ReservedMatrix.limits.map(\.groupID)).count == 8
               && r9ReservedMatrix.limits.contains { $0.groupID == "group-id:group-id%3Aa" }
               && r9ReservedMatrix.limits.contains { $0.groupID == "group-name:group-name%3Afoo" }
               && r9ReservedMatrix.limits.contains { $0.groupID == "group-desc:group-id%3Aa" }
               && r9ReservedMatrix.limits.contains { $0.groupID == "group-desc:Foo" }
               && r9ReservedMatrix.limits.contains { $0.groupID == "Foo" }
               && r9ReservedMatrix.limits.contains { $0.groupID == "group-empty:" },
               "R9-03 reserved prefixes, delimiters, Unicode, null/empty/invalid groups remain disjoint")

        // Empty-identity group must not depend on array index when sibling groups are inserted before it.
        let r9EmptyFirst = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"buckets":[{"id":"e","window":"5h","remaining_fraction":0.5}]},{"id":"other","name":"Other","buckets":[{"id":"o","window":"5h","remaining_fraction":0.7}]}]}}"#))
        let r9EmptySecond = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"other","name":"Other","buckets":[{"id":"o","window":"5h","remaining_fraction":0.7}]},{"buckets":[{"id":"e","window":"5h","remaining_fraction":0.5}]}]}}"#))
        expect(r9EmptyFirst.limits.first(where: { $0.id.contains("id=e&") })?.groupID == "group-empty:"
               && r9EmptySecond.limits.first(where: { $0.id.contains("id=e&") })?.groupID == "group-empty:",
               "R9-03 completely unnamed group identity does not depend on array index")

        // MARK: - P. R9-04 duplicate bucket fraction conflict & permutation invariance
        func parseBucketItems(_ items: [String]) throws -> ConnectedUsage {
            let joined = items.joined(separator: ",")
            let payload = #"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[\#(joined),{"id":"ok-week","window":"week","remaining_fraction":0.4,"reset_time":"2099-01-08T00:00:00Z"}]}]}}"#
            return try AntigravityConnection.parse(data(payload))
        }
        func permutations<T>(_ array: [T]) -> [[T]] {
            guard array.count > 1 else { return [array] }
            var out: [[T]] = []
            for i in array.indices {
                var rest = array
                let elem = rest.remove(at: i)
                for p in permutations(rest) {
                    out.append([elem] + p)
                }
            }
            return out
        }

        // 1. Identical fraction merges cleanly and keeps R7 reset_time rules.
        let r9SameFrac = [
            #"{"id":"x","window":"5h","remaining_fraction":0.2,"reset_time":"2099-01-01T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":0.2,"reset_time":"bad"}"#
        ]
        for perm in permutations(r9SameFrac) {
            let u = try parseBucketItems(perm)
            let x = u.limits.first { $0.id == "id-window:id=x&window=5h" }
            let w = u.limits.first { $0.id == "id-window:id=ok-week&window=week" }
            expect(abs((x?.usedFraction ?? -1) - 0.8) < 0.0001
                   && x?.resetAt == ProviderPayload.date("2099-01-01T00:00:00Z")
                   && abs((w?.usedFraction ?? -1) - 0.6) < 0.0001,
                   "R9-04 identical fractions merge cleanly keeping valid reset_time across permutations")
        }

        // 2. Conflicting fractions (R8 repro) -> unavailable, no cross-record reset_time stitching, sibling unaffected.
        let r9Conflict2 = [
            #"{"id":"x","window":"5h","remaining_fraction":0.2,"reset_time":"2099-01-01T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":0.9,"reset_time":"bad"}"#
        ]
        for perm in permutations(r9Conflict2) {
            let u = try parseBucketItems(perm)
            let x = u.limits.first { $0.id == "id-window:id=x&window=5h" }
            let w = u.limits.first { $0.id == "id-window:id=ok-week&window=week" }
            expect(x != nil && x?.usedFraction == nil && x?.resetAt == nil
                   && x?.window.hasPercentageReading == false
                   && abs((w?.usedFraction ?? -1) - 0.6) < 0.0001,
                   "R9-04 conflicting fractions yield unavailable with nil resetAt and keep sibling valid")
        }

        // 3. 3 conflicting fractions (6 perms) + 4 records with invalid fraction (24 perms).
        let r9Conflict3 = [
            #"{"id":"x","window":"5h","remaining_fraction":0.1,"reset_time":"2099-01-01T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":0.5,"reset_time":"2099-01-02T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":0.9,"reset_time":"bad"}"#
        ]
        var r9Conflict3OK = true
        for perm in permutations(r9Conflict3) {
            let u = try parseBucketItems(perm)
            let x = u.limits.first { $0.id == "id-window:id=x&window=5h" }
            if x?.usedFraction != nil || x?.resetAt != nil { r9Conflict3OK = false }
        }
        expect(r9Conflict3OK, "R9-04 3 conflicting fractions yield unavailable across all 6 permutations")

        let r9Conflict3PlusBad = r9Conflict3 + [#"{"id":"x","window":"5h","remaining_fraction":1.5,"reset_time":"2099-01-03T00:00:00Z"}"#]
        var r9Conflict4OK = true
        for perm in permutations(r9Conflict3PlusBad) {
            let u = try parseBucketItems(perm)
            let x = u.limits.first { $0.id == "id-window:id=x&window=5h" }
            let w = u.limits.first { $0.id == "id-window:id=ok-week&window=week" }
            if x?.usedFraction != nil || x?.resetAt != nil || abs((w?.usedFraction ?? -1) - 0.6) >= 0.0001 {
                r9Conflict4OK = false
            }
        }
        expect(r9Conflict4OK, "R9-04 3 conflicting fractions + invalid fraction yield unavailable across all 24 permutations")

        // 4. Valid fraction mixed with invalid fraction -> keeps valid fraction (not a conflict).
        let r9ValidAndInvalid = [
            #"{"id":"x","window":"5h","remaining_fraction":0.25,"reset_time":"2099-01-01T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":1.5,"reset_time":"2099-01-02T00:00:00Z"}"#,
            #"{"id":"x","window":"5h","remaining_fraction":"bad"}"#
        ]
        var r9MixedValidOK = true
        for perm in permutations(r9ValidAndInvalid) {
            let u = try parseBucketItems(perm)
            let x = u.limits.first { $0.id == "id-window:id=x&window=5h" }
            if abs((x?.usedFraction ?? -1) - 0.75) >= 0.0001
                || x?.resetAt != ProviderPayload.date("2099-01-01T00:00:00Z") {
                r9MixedValidOK = false
            }
        }
        expect(r9MixedValidOK, "R9-04 valid + invalid fraction keeps valid fraction and its resetAt across all 6 permutations")

        // 5. Recovery after conflict disappears.
        let r9Recovered = try parseBucketItems([
            #"{"id":"x","window":"5h","remaining_fraction":0.25,"reset_time":"2099-01-01T00:00:00Z"}"#
        ])
        let r9RecX = r9Recovered.limits.first { $0.id == "id-window:id=x&window=5h" }
        expect(abs((r9RecX?.usedFraction ?? -1) - 0.75) < 0.0001
               && r9RecX?.resetAt == ProviderPayload.date("2099-01-01T00:00:00Z"),
               "R9-04 bucket recovers cleanly once conflict disappears")

        // MARK: - Q. R11-02 clause-based auth classification, quoted commands & TLS config vs failure
        let r11AuthCases: [(String, Int32, String, String, AntigravityConnection.CLIError)] = [
            // R10 P1 failures: quoted login commands and parenthetical negations must preserve snapshot.
            ("curly quoted agy login", 2, "", "Do not run \u{2018}agy login\u{2019}.", .nonZeroExit(2)),
            ("ascii quoted agy login", 2, "", "There is no need to run 'agy login'.", .nonZeroExit(2)),
            ("backtick agy login", 2, "", "You do not need to run `agy login`.", .nonZeroExit(2)),
            ("plain agy login negated", 2, "", "Please do not run agy login.", .nonZeroExit(2)),
            ("parenthetical do not reauthenticate", 2, "", "Do NOT, under any circumstances, reauthenticate.", .nonZeroExit(2)),
            ("passive reauthenticate not required", 2, "", "reauthenticate is not required", .nonZeroExit(2)),
            ("conditional reauthenticate + no login", 2, "", "Reauthenticate only if prompted. No login required.", .nonZeroExit(2)),
            ("no credentials required + do not run agy login", 2, "", "No credentials are required. Do not run agy login.", .nonZeroExit(2)),
            ("login required: false", 2, "", "login required: false", .nonZeroExit(2)),
            ("login required: no", 2, "", "login required: no", .nonZeroExit(2)),
            ("login required: no, cached", 2, "", "login required: no, using cached state", .nonZeroExit(2)),
            ("unclassified command mention", 2, "", "See documentation for 'agy login' flags.", .nonZeroExit(2)),
            ("fullwidth quotes command mention", 2, "", "Do not run \u{FF07}agy login\u{FF07}.", .nonZeroExit(2)),
            ("zero-width and nbsp negated", 2, "", "not\u{00A0}necessary\u{200B} to reauthenticate", .nonZeroExit(2)),
            // R10 P2 failures: real auth failures must NOT be swallowed by boolean-false or TLS config wording.
            ("login required: no valid credentials", 2, "", "Login required: no valid credentials", .signInRequired),
            ("negated + authentication required: no credentials found", 2, "", "Not necessary to reauthenticate. Authentication required: no credentials found.", .signInRequired),
            ("authentication required: no credentials", 2, "", "authentication required: no credentials", .signInRequired),
            ("invalid_grant bare", 2, "", "invalid_grant", .signInRequired),
            ("UNAUTHENTICATED bare", 2, "", "UNAUTHENTICATED", .signInRequired),
            ("no credentials found bare", 2, "", "no credentials found", .signInRequired),
            ("ssl verification enabled + invalid_grant", 2, "", "SSL verification enabled; invalid_grant", .signInRequired),
            ("ssl cert verification enabled + invalid_grant", 2, "", "SSL certificate verification enabled; invalid_grant", .signInRequired),
            ("unauthenticated + tls handshake enabled", 2, "", "UNAUTHENTICATED; TLS handshake enabled", .signInRequired),
            ("negated + em-dash AUTH_REQUIRED", 2, "", "not necessary to reauthenticate \u{2014} AUTH_REQUIRED", .signInRequired),
            ("do not reauthenticate + please sign in first", 2, "", "do not reauthenticate. Please sign in first.", .signInRequired),
            ("multiline please sign in", 2, "", "please sign in\nfirst", .signInRequired),
            ("structured UNAUTHENTICATED + negated message", 2, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED"},"message":"Do not run 'agy login'."}"#, "", .signInRequired),
            ("stdout negated + stderr no valid credentials", 2, "There is no need to run 'agy login'.", "no valid credentials", .signInRequired),
            // Priority 1: concrete network/TLS/proxy failures always override auth wording.
            ("structured UNAUTHENTICATED + network unreachable", 0, #"{"status":"ERROR","error":{"status":"UNAUTHENTICATED"},"message":"network unreachable"}"#, "", .networkFailure),
            ("structured UNAUTHENTICATED + SSL handshake failed", 1, #"{"status":"UNAUTHENTICATED"}"#, "SSL handshake failed", .networkFailure),
            ("TLS handshake timed out + invalid_grant", 1, "", "TLS handshake timed out; invalid_grant", .networkFailure),
            ("x509 unknown authority + invalid_grant", 1, "", "x509: certificate signed by unknown authority; invalid_grant", .networkFailure),
            ("proxy connection refused + UNAUTHENTICATED", 1, "", "UNAUTHENTICATED proxy connection refused", .networkFailure)
        ]
        for (name, code, out, err, expectedError) in r11AuthCases {
            do {
                _ = try AntigravityConnection.processOutput(.init(exitCode: code, stdout: data(out), stderr: data(err)))
                expect(false, "R11-02 \(name) throws \(expectedError)")
            } catch let actual as AntigravityConnection.CLIError {
                expect(actual == expectedError, "R11-02 \(name) classifies as \(expectedError) (got \(actual))")
            }
        }

        // MARK: - R. R13-02 (F2) network config prose vs structured auth errors & R13-03 (F3) negated credential requirement
        let r13AuthCases: [(String, Int32, String, String, AntigravityConnection.CLIError)] = [
            // R13-02 (F2): benign network/timeout/dns/socket/proxy/TLS/SSL configuration descriptions must NOT mask structured auth errors.
            ("F2 UNAUTHENTICATED + network configuration loaded", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"network configuration loaded"}}"#, "", .signInRequired),
            ("F2 INVALID_GRANT + request timeout configured: 30s", 1, #"{"status":"ERROR","error":{"code":"INVALID_GRANT","message":"request timeout configured: 30s"}}"#, "", .signInRequired),
            ("F2 AUTH_REQUIRED + network timeout configured: 30s", 1, #"{"status":"ERROR","error":{"code":"AUTH_REQUIRED","message":"network timeout configured: 30s"}}"#, "", .signInRequired),
            ("F2 AUTH_REQUIRED + proxy timeout configured: 30s", 1, #"{"status":"ERROR","error":{"code":"AUTH_REQUIRED","message":"proxy timeout configured: 30s"}}"#, "", .signInRequired),
            ("F2 AUTH_REQUIRED + TLS handshake timeout configured: 30s", 1, #"{"status":"ERROR","error":{"code":"AUTH_REQUIRED","message":"TLS handshake timeout configured: 30s"}}"#, "", .signInRequired),
            ("F2 UNAUTHENTICATED + dns server configured", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"dns server configured: 8.8.8.8"}}"#, "", .signInRequired),
            ("F2 TOKEN_EXPIRED + socket path configured", 1, #"{"status":"ERROR","error":{"code":"TOKEN_EXPIRED","message":"socket path configured: /tmp/agy.sock"}}"#, "", .signInRequired),
            ("F2 UNAUTHENTICATED + proxy/TLS/SSL config stdout+stderr", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"proxy enabled; TLS enabled"}}"#, "SSL verification enabled; network settings loaded", .signInRequired),
            ("F2 structured code with benign description field", 1, #"{"status":"ERROR","error":{"code":"INVALID_GRANT"},"message":"default request timeout = 30s; network mode online"}"#, "", .signInRequired),
            // R13-02 (F2): genuine transport failures MUST still outrank auth errors and preserve snapshot.
            ("F2 real network unreachable + UNAUTHENTICATED", 0, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED"},"message":"network unreachable"}"#, "", .networkFailure),
            ("F2 real DNS lookup failed + INVALID_GRANT", 1, #"{"status":"ERROR","error":{"code":"INVALID_GRANT"}}"#, "DNS lookup failed", .networkFailure),
            ("F2 real TLS handshake failed + AUTH_REQUIRED", 0, #"{"status":"ERROR","error":{"code":"AUTH_REQUIRED","message":"TLS handshake failed"}}"#, "", .networkFailure),
            ("F2 real request timeout exceeded + UNAUTHENTICATED", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"request timeout exceeded"}}"#, "", .networkFailure),
            ("F2 real socket hang up + TOKEN_EXPIRED", 1, #"{"status":"ERROR","error":{"code":"TOKEN_EXPIRED"}}"#, "socket hang up", .networkFailure),
            ("F2 real network error in stderr + structured auth", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED","message":"network configuration loaded"}}"#, "connection reset by peer", .networkFailure),
            ("F2 real proxy connection refused + INVALID_GRANT", 1, #"{"status":"ERROR","error":{"code":"INVALID_GRANT"}}"#, "proxy connection refused", .networkFailure),
            ("F2 real error: timeout + AUTH_REQUIRED", 1, #"{"status":"ERROR","error":{"code":"AUTH_REQUIRED"}}"#, "error: timeout", .networkFailure),
            ("F2 real proxy timeout + UNAUTHENTICATED", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED"}}"#, "proxy timeout", .networkFailure),
            // R13-03 (F3): negated credential requirement vs missing credentials vs explicit auth errors.
            ("F3 No valid credentials required", 1, "{}", "No valid credentials required", .nonZeroExit(1)),
            ("F3 NO VALID CREDENTIALS REQUIRED uppercase", 1, "{}", "NO VALID CREDENTIALS REQUIRED.", .nonZeroExit(1)),
            ("F3 quoted No valid credentials required", 1, "{}", "\"No valid credentials required\"", .nonZeroExit(1)),
            ("F3 No valid credentials are not required", 1, "{}", "No valid credentials are not required.", .nonZeroExit(1)),
            ("F3 No valid credentials needed", 1, "{}", "No valid credentials needed for local status.", .nonZeroExit(1)),
            ("F3 No valid credentials necessary", 1, "{}", "No valid credentials necessary", .nonZeroExit(1)),
            ("F3 Do not run 'agy login'.", 1, "{}", "Do not run 'agy login'.", .nonZeroExit(1)),
            ("F3 There is no need to run 'agy login'.", 1, "{}", "There is no need to run 'agy login'.", .nonZeroExit(1)),
            ("F3 not necessary to reauthenticate", 1, "{}", "not necessary to reauthenticate", .nonZeroExit(1)),
            ("F3 No valid credentials found", 1, "{}", "No valid credentials found", .signInRequired),
            ("F3 no valid credentials available", 1, "{}", "no valid credentials available", .signInRequired),
            ("F3 Login required: no valid credentials", 1, "{}", "Login required: no valid credentials", .signInRequired),
            ("F3 Authentication required: no credentials found", 1, "{}", "Authentication required: no credentials found", .signInRequired),
            ("F3 negated requirement + independent invalid_grant", 1, "{}", "No valid credentials required; invalid_grant", .signInRequired),
            ("F3 negated requirement + independent token expired", 1, "{}", "No valid credentials required. Token expired.", .signInRequired),
            ("F3 negated requirement + structured UNAUTHENTICATED", 1, #"{"status":"ERROR","error":{"code":"UNAUTHENTICATED"}}"#, "No valid credentials required", .signInRequired),
            ("F3 stdout negated + stderr no valid credentials found", 1, "No valid credentials required", "No valid credentials found", .signInRequired),
            ("F3 contradictory Login required: no valid credentials required", 1, "{}", "Login required: no valid credentials required", .signInRequired)
        ]
        for (name, code, out, err, expectedError) in r13AuthCases {
            do {
                _ = try AntigravityConnection.processOutput(.init(exitCode: code, stdout: data(out), stderr: data(err)))
                expect(false, "R13 \(name) throws \(expectedError)")
            } catch let actual as AntigravityConnection.CLIError {
                expect(actual == expectedError, "R13 \(name) classifies as \(expectedError) (got \(actual))")
            }
        }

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
