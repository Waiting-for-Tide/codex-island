import CFNetwork
import Darwin
import Foundation

enum AntigravityConnection {
    static let defaultTimeout: TimeInterval = 30
    static let maxStdoutBytes = 2_097_152
    static let maxStderrBytes = 65_536

    enum CLIError: Error, Equatable {
        case cliNotFound
        case timeout
        case signInRequired
        case networkFailure
        case nonZeroExit(Int32)
        case emptyOutput
        case invalidJSON
        case nonSuccessStatus(String)
        case usageDataMissing
        case noValidBuckets
    }

    struct CLIOutput: Equatable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    typealias CLIRunner = @Sendable (
        _ executable: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ timeout: TimeInterval
    ) async throws -> CLIOutput

    static func locateCLI(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        isExecutable: (String) -> Bool = isExecutableFile
    ) -> String? {
        var candidates: [String] = []
        if let pathValue = environment["PATH"] {
            for entry in pathValue.split(separator: ":") {
                let dir = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !dir.isEmpty else { continue }
                let trimmed = dir == "/" ? "/" : dir.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
                candidates.append(trimmed == "/" ? "/agy" : "\(trimmed)/agy")
            }
        }
        let home = homeDirectory.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        if !home.isEmpty {
            candidates.append("\(home)/.local/bin/agy")
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/opt/local/bin/agy"
        ])

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if isExecutable(candidate) {
                return candidate
            }
        }
        return nil
    }

    static func isExecutableFile(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    static func fetch() async throws -> ConnectedUsage {
        try await fetch(
            locate: { locateCLI() },
            environment: resolvedEnvironment(),
            timeout: defaultTimeout,
            now: Date(),
            run: runProcess
        )
    }

    static func fetch(
        locate: () -> String?,
        environment: [String: String] = [:],
        timeout: TimeInterval = defaultTimeout,
        now: Date = Date(),
        run: CLIRunner
    ) async throws -> ConnectedUsage {
        guard let executable = locate() else {
            throw CLIError.cliNotFound
        }
        try Task.checkCancellation()
        let output = try await run(executable, ["usage", "--json"], environment, timeout)
        try Task.checkCancellation()
        return try processOutput(output, now: now)
    }

    static func processOutput(_ output: CLIOutput, now: Date = Date()) throws -> ConnectedUsage {
        guard output.exitCode == 0 else {
            throw classifyFailure(exitCode: output.exitCode, stdout: output.stdout, stderr: output.stderr)
        }
        let trimmed = trimWhitespace(output.stdout)
        guard !trimmed.isEmpty else {
            throw CLIError.emptyOutput
        }
        return try parse(output.stdout, now: now, stderr: output.stderr)
    }

    // agy owns authentication, Keychain storage, and token refresh.
    // Never read, store, or refresh OAuth credentials directly here.
    static func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String] = resolvedEnvironment(),
        timeout: TimeInterval = defaultTimeout
    ) async throws -> CLIOutput {
        try Task.checkCancellation()
        let state = ProcessExecutionState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    process.environment = environment
                    process.currentDirectoryURL = FileManager.default.temporaryDirectory

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    let stdoutHandle = stdoutPipe.fileHandleForReading
                    let stderrHandle = stderrPipe.fileHandleForReading
                    let stdoutCollector = BoundedDataCollector(limit: maxStdoutBytes)
                    let stderrCollector = BoundedDataCollector(limit: maxStderrBytes)
                    let ioGroup = DispatchGroup()

                    do {
                        try process.run()
                    } catch {
                        try? stdoutHandle.close()
                        try? stderrHandle.close()
                        continuation.resume(throwing: classifySpawnError(error))
                        return
                    }

                    state.attach(process)

                    if state.wasCancelled {
                        state.terminateRunningProcess()
                    }

                    ioGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stdoutCollector.readAll(from: stdoutHandle)
                        ioGroup.leave()
                    }
                    ioGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stderrCollector.readAll(from: stderrHandle)
                        ioGroup.leave()
                    }

                    let timeoutItem = DispatchWorkItem {
                        guard state.markTimedOut() else { return }
                        state.terminateRunningProcess()
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + max(0.05, timeout),
                        execute: timeoutItem
                    )

                    process.waitUntilExit()
                    timeoutItem.cancel()
                    state.detach()

                    // Wait briefly for pipe readers to observe EOF after termination.
                    _ = ioGroup.wait(timeout: .now() + 2)

                    if state.wasCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if state.didTimeout {
                        continuation.resume(throwing: CLIError.timeout)
                        return
                    }
                    if stdoutCollector.didOverflow {
                        continuation.resume(throwing: CLIError.invalidJSON)
                        return
                    }
                    let exitCode = process.terminationReason == .exit
                        ? process.terminationStatus
                        : (128 + process.terminationStatus)
                    continuation.resume(returning: CLIOutput(
                        exitCode: exitCode,
                        stdout: stdoutCollector.data,
                        stderr: stderrCollector.data
                    ))
                }
            }
        } onCancel: {
            state.cancelAndTerminate()
        }
    }

    static func resolvedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        guard let url = URL(string: "https://oauth2.googleapis.com/token"),
              let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings)
                  .takeRetainedValue() as? [[String: Any]] else {
            return base
        }
        return ProviderSessionRecovery.proxyEnvironment(base, proxies: proxies)
    }

    static func parse(_ data: Data, now: Date = Date(), stderr: Data = Data()) throws -> ConnectedUsage {
        guard data.count <= maxStdoutBytes else { throw CLIError.invalidJSON }
        let trimmed = trimWhitespace(data)
        guard !trimmed.isEmpty else { throw CLIError.emptyOutput }

        let root: CLIResponse
        do {
            root = try JSONDecoder().decode(CLIResponse.self, from: trimmed)
        } catch {
            throw CLIError.invalidJSON
        }

        guard let status = trimmedNonEmpty(root.status) else {
            throw CLIError.invalidJSON
        }
        guard status == "SUCCESS" else {
            let structuredCodes = extractStructuredCodes(from: trimmed)
            let errorDetail = extractErrorText(from: trimmed) ?? ""
            let stderrText = String(data: stderr, encoding: .utf8) ?? ""
            let combined = "\(status) \(errorDetail) \(stderrText)"
            if let classified = classifyFailureSignals(structuredCodes: structuredCodes, text: combined) {
                throw classified
            }
            throw CLIError.nonSuccessStatus(status)
        }

        var usage = root.usage_data
        if usage == nil,
           let envelope = try? JSONDecoder().decode(CommandResponse.self, from: trimmed),
           envelope.command.name == "usage" {
            usage = envelope.command.data
        }
        guard let groups = usage?.groups, !groups.isEmpty else {
            throw CLIError.usageDataMissing
        }

        var candidates: [ParsedBucketCandidate] = []

        for (groupIndex, group) in groups.enumerated() {
            let groupName = trimmedNonEmpty(group.name)
            let groupDescription = trimmedNonEmpty(group.description)
            // R9-03: keep official group.id and fallback group identities in disjoint namespaces,
            // and never depend on array indices for fallback stability.
            let groupID: String
            switch group.id {
            case .some(.string(let rawGroupID)):
                if let officialGroupID = trimmedNonEmpty(rawGroupID) {
                    groupID = "group-id:\(encodeIDComponent(officialGroupID))"
                } else {
                    groupID = fallbackGroupID(name: groupName, description: groupDescription)
                }
            case .some(.invalid):
                // R7-06: isolate a group whose explicit id has an unsupported JSON type
                // instead of failing the entire response or fabricating/merging its identity.
                NSLog("CodexIsland: skipping Antigravity group at index %d due to unsupported non-string group.id", groupIndex)
                continue
            case .some(.missing), .none:
                groupID = fallbackGroupID(name: groupName, description: groupDescription)
            }
            let groupLabel = groupName ?? groupDescription

            for (bucketIndex, bucket) in (group.buckets ?? []).enumerated() where bucket.disabled != true {
                guard let remaining = bucket.remaining_fraction.flatMap({ ProviderPayload.fraction($0.value) }) else {
                    continue
                }
                let rawID = trimmedNonEmpty(bucket.id)
                let normName = trimmedNonEmpty(bucket.name)?.lowercased()
                let normWindow = trimmedNonEmpty(bucket.window)?.lowercased()
                let normDesc = (normName == nil)
                    ? trimmedNonEmpty(bucket.description)?.lowercased()
                    : nil
                let emptyIndex = (rawID == nil && normName == nil && normWindow == nil && normDesc == nil)
                    ? bucketIndex
                    : nil

                let dedupeKey: DedupeKey
                if let rawID {
                    dedupeKey = DedupeKey(groupID: groupID, bucket: .explicitID(id: rawID, window: normWindow))
                } else {
                    dedupeKey = DedupeKey(
                        groupID: groupID,
                        bucket: .fallback(name: normName, window: normWindow, description: normDesc, emptyIndex: emptyIndex)
                    )
                }

                candidates.append(ParsedBucketCandidate(
                    groupID: groupID,
                    groupLabel: groupLabel,
                    rawID: rawID,
                    normName: normName,
                    normWindow: normWindow,
                    normDesc: normDesc,
                    bucketIndex: bucketIndex,
                    dedupeKey: dedupeKey,
                    bucket: bucket,
                    usedFraction: 1 - remaining,
                    resetAt: validResetDate(bucket.reset_time?.value)
                ))
            }
        }

        // R7-07: group duplicate candidates by identity so reset_time resolution is order-independent.
        var groupedByKey: [DedupeKey: [ParsedBucketCandidate]] = [:]
        var orderedKeys: [DedupeKey] = []
        for candidate in candidates {
            if groupedByKey[candidate.dedupeKey] == nil {
                orderedKeys.append(candidate.dedupeKey)
                groupedByKey[candidate.dedupeKey] = [candidate]
            } else {
                groupedByKey[candidate.dedupeKey]?.append(candidate)
            }
        }

        var limits: [ConnectedLimit] = []

        for key in orderedKeys {
            guard let group = groupedByKey[key], let first = group.first else { continue }

            // Scheme C: bucket ID is a pure function of this bucket alone (never depends on siblings or ordering).
            let limitID: String
            if let rawID = first.rawID {
                limitID = canonicalExplicitID(rawID, window: first.normWindow)
            } else {
                limitID = fallbackBucketID(
                    groupID: first.groupID,
                    name: first.normName,
                    window: first.normWindow,
                    description: first.normDesc,
                    bucketIndex: first.bucketIndex
                )
            }

            let kind = limitKind(window: first.bucket.window)
            let bucketKindLabel = first.rawID != nil ? "explicit-id" : "fallback"
            let deterministicWindow = group.compactMap { trimmedNonEmpty($0.bucket.window) }.sorted().first
            let deterministicName = group.compactMap { trimmedNonEmpty($0.bucket.name) }.sorted().first
            let deterministicGroupLabel = group.compactMap(\.groupLabel).sorted().first
            let label = shortLabel(kind: kind, window: deterministicWindow, name: deterministicName, id: limitID)

            // R9-04: permutation-invariant duplicate bucket resolution.
            // - Equal usedFraction (within floating-point noise) merges cleanly with R7 reset_time rules.
            // - Conflicting usedFraction values never pick first/last/min/max or stitch reset_time;
            //   instead the bucket is conservatively marked unavailable (nil fraction, nil resetAt).
            let resolvedFraction: Double?
            let resolvedResetAt: Date?
            let fractions = group.map(\.usedFraction).sorted()
            if let minFraction = fractions.first, let maxFraction = fractions.last,
               maxFraction - minFraction > fractionTolerance {
                let distinctCount = countDistinctFractions(sortedFractions: fractions)
                NSLog("CodexIsland: conflicting remaining_fraction values (%d distinct) for Antigravity %@ bucket; marking bucket unavailable",
                      distinctCount, bucketKindLabel)
                resolvedFraction = nil
                resolvedResetAt = nil
            } else {
                resolvedFraction = fractions.first
                resolvedResetAt = mergeResetDates(group.map(\.resetAt), bucketKindLabel: bucketKindLabel)
            }

            limits.append(ConnectedLimit(
                id: limitID,
                label: label,
                usedFraction: resolvedFraction,
                resetAt: resolvedResetAt,
                groupID: first.groupID,
                groupLabel: deterministicGroupLabel,
                kind: kind
            ))
        }

        guard !limits.isEmpty else {
            throw CLIError.noValidBuckets
        }
        return ConnectedUsage(limits: limits, updatedAt: now)
    }

    static func failedSnapshot(previous: ConnectedUsage?, error: Error) -> ConnectedUsage {
        let (message, needsLogin) = describe(error)
        if !needsLogin, var previous, !previous.limits.isEmpty, previous.updatedAt != nil {
            previous.message = message
            previous.needsLogin = false
            previous.refreshFailed = true
            return previous
        }
        return ConnectedUsage(message: message, needsLogin: needsLogin)
    }

    static func describe(_ error: Error) -> (message: String, needsLogin: Bool) {
        switch error {
        case CLIError.cliNotFound:
            return ("agy CLI was not found. Install it or add it to PATH, then refresh.", false)
        case CLIError.timeout:
            return ("Antigravity usage query timed out. Try refreshing again.", false)
        case CLIError.signInRequired:
            return ("Open agy CLI to restore your session, then refresh the connection.", true)
        case CLIError.networkFailure:
            return ("Could not connect to Antigravity. Check your network, then refresh.", false)
        case CLIError.emptyOutput:
            return ("agy CLI returned no usage data. Try refreshing again.", false)
        case CLIError.invalidJSON:
            return ("Could not parse Antigravity usage data from agy CLI.", false)
        case CLIError.nonSuccessStatus:
            return ("Antigravity usage query failed. Try refreshing again.", false)
        case CLIError.usageDataMissing, CLIError.noValidBuckets:
            return ("Antigravity usage data is unavailable from agy CLI.", false)
        case CLIError.nonZeroExit:
            return ("Could not query Antigravity usage from agy CLI. Check your CLI setup, then refresh.", false)
        default:
            return ("Could not read Antigravity usage. Try refreshing the connection.", false)
        }
    }

    private static func classifyFailure(exitCode: Int32, stdout: Data, stderr: Data) -> CLIError {
        if let jsonStatus = extractStatus(from: stdout), jsonStatus != "SUCCESS" {
            let structuredCodes = extractStructuredCodes(from: stdout)
            let errorDetail = extractErrorText(from: stdout) ?? ""
            let stderrText = String(data: stderr, encoding: .utf8) ?? ""
            if let classified = classifyFailureSignals(
                structuredCodes: structuredCodes,
                text: "\(jsonStatus) \(errorDetail) \(stderrText)"
            ) {
                return classified
            }
            return .nonSuccessStatus(jsonStatus)
        }
        let combined = [
            String(data: stderr, encoding: .utf8) ?? "",
            String(data: stdout, encoding: .utf8) ?? ""
        ].joined(separator: "\n")
        if let classified = classifyFailureSignals(structuredCodes: [], text: combined) {
            return classified
        }
        return .nonZeroExit(exitCode)
    }

    private static let networkPhrases = [
        "connection refused", "connection reset", "connection closed",
        "connection aborted", "connection timed out", "no such host",
        "could not resolve", "unable to resolve", "name resolution",
        "network unreachable", "host unreachable", "server unreachable",
        "timed out", "i/o timeout", "dial tcp", "network is down",
        "network error", "proxy authentication required", "proxy auth failed",
        "proxy authentication failed", "proxy error", "proxy failed",
        "proxy unreachable", "proxy connection refused", "proxy connection failed",
        "proxy connection reset", "proxy timed out",
        "failed to connect to proxy", "unable to connect to proxy",
        "bad proxy", "broken pipe"
    ]

    // R7-05 / R9-02 / R11-02 / R13-02: require explicit transport failure semantics so benign
    // configuration/status prose (e.g. "network configuration loaded", "request timeout configured: 30s",
    // "TLS enabled", "SSL verification enabled") cannot override structured authentication errors.
    private static let networkWordPattern =
        #"(?<![a-z])(?:offline|eof|unreachable|econnreset|etimedout|econnrefused|enotfound|ehostunreach|enetunreach|epipe)(?![a-z])"#

    private static let transportFailurePredicate =
        #"(?:error|fail\w*|unreachable|unavailable|down|lost|drop(?:ped|ping)?|disconnect\w*|reset|refused|closed|aborted|interrupted|broken|hang[\s_-]*up|timed[\s_-]+out|exceed\w*|expired|reached|issue|problem|fault|denied|reject\w*|not[\s_-]+(?:found|resolved|resolvable|reachable|available|connected)|cannot[\s_-]+(?:connect|reach|resolve)|unable[\s_-]+to[\s_-]+(?:connect|reach|resolve))"#

    private static let timeoutConfigSuffixGuard =
        #"(?![\s_-]*(?:config\w*|setting\w*|set\b|enabled|disabled|value|limit|option|param\w*|default|is\b|=|:))"#

    private static let networkTransportFailurePattern =
        #"(?<![a-z])(?:"#
        + #"no[\s_-]+network"#
        + #"|network(?:[\s_-]+(?:is|was|has|appears))?(?:[\s_-]+(?:connection|request|call|access|link|interface))?[\s_-]+"# + transportFailurePredicate
        + #"|(?:due[\s_-]+to|check[\s_-]+(?:your)?|bad|poor|lost)[\s_-]+network"#
        + #"|dns(?:[\s_-]+(?:lookup|query|resolution|resolve|request|server|client))?[\s_-]+"# + transportFailurePredicate
        + #"|socket(?:[\s_-]+(?:connection|read|write|connect))?[\s_-]+"# + transportFailurePredicate
        + #"|(?:connection|network|request|dial|read|write|i/o|io|tls|ssl|handshake|proxy|socket|dns|http|rpc|grpc|api|gateway|client|server)[\s_-]+timeout"# + timeoutConfigSuffixGuard
        + #"|(?:connection|network|request|dial|read|write|i/o|io|tls|ssl|handshake|proxy|socket|dns|http|rpc|grpc|api|gateway|client|server)[\s_-]+timeout\s*:\s*(?:error|fail\w*|exceed\w*|expired|reached|after\b|waiting\b)"#
        + #"|timeout[\s_-]+(?:error|exceed\w*|reached|expired|waiting|while|after|during|occurred|connecting|reading|writing|fetching|on\b|for\b)"#
        + #"|context[\s_-]+deadline[\s_-]+exceeded"#
        + #"|(?:error|err|fatal|failed)[\s:_-]+timeout"# + timeoutConfigSuffixGuard
        + #")(?![a-z])"#

    private static let tlsFailurePredicate =
        #"(?:error|fail\w*|timeout"# + timeoutConfigSuffixGuard
        + #"|timed[\s_-]+out|alert|reset|eof|expired|invalid|refused|closed|aborted|untrusted|mismatch|revoked|bad|broken|rejected|unknown[\s_-]+(?:ca|authority))"#

    private static let tlsSslFailurePattern =
        #"(?<![a-z])(?:(?:tls|ssl)(?:[\s_-]+(?:handshake|cert\w*|verify|verification|protocol|connection)){0,2}[\s_-]+"# + tlsFailurePredicate
        + #"|(?:handshake|certificate|cert)(?:[\s_-]+(?:verify|verification))?[\s_-]+"# + tlsFailurePredicate
        + #"|x509(?:[\s:_-]+"# + tlsFailurePredicate + #"|\s*:\s*)|unexpected[\s_-]+eof)(?![a-z])"#

    private static let proxyFailurePattern =
        #"(?<![a-z])(?:proxy\s+(?:error|fail\w*|unreachable|refused|reset|timeout"# + timeoutConfigSuffixGuard
        + #"|timed\s+out|connect\w*\s+(?:fail\w*|refused|reset|timed\s+out)|auth\w*\s+(?:fail\w*|required))|(?:cannot|can't|unable\s+to|failed\s+to)\s+connect\s+(?:to|via|through)\s+(?:the\s+)?proxy)(?![a-z])"#

    // R11-02: explicit structured error codes take priority over unstructured prose.
    private static let structuredAuthCodes: Set<String> = [
        "unauthenticated",
        "auth_required",
        "authentication_required",
        "login_required",
        "sign_in_required",
        "signin_required",
        "invalid_grant",
        "invalid_credentials",
        "not_authenticated",
        "not_signed_in",
        "not_logged_in",
        "token_expired",
        "session_expired",
        "credentials_required",
        "no_credentials"
    ]

    // Strong machine tokens & credential-invalidity phrases that always represent positive
    // authentication failure evidence and must not be swallowed by clause-level negation.
    private static let strongAuthTokenPattern =
        #"(?<![a-z0-9_])(?:unauthenticated|invalid_grant|auth_required|authentication_required|login_required|sign_in_required|signin_required|token_expired|session_expired|invalid_credentials)(?![a-z0-9_])"#

    // R13-03 (F3): "no valid credentials" is classified via bareMissingCredentialsPattern so
    // requirement-negating prose ("No valid credentials required") is never misread as missing credentials.
    private static let credentialInvalidityPhrases = [
        "no credentials found", "no credentials available",
        "no credentials configured", "no credentials present", "no credentials stored",
        "missing credentials", "invalid credentials", "expired credentials",
        "credentials expired", "credentials invalid", "credentials revoked",
        "credentials missing", "token expired", "token invalid", "token revoked",
        "session expired", "session invalid", "session revoked",
        "not signed in", "not logged in"
    ]

    // Matches bare "no ... credentials" only when not followed by a requirement-negating predicate
    // (distinguishing "no credentials found" from "no credentials required").
    private static let bareMissingCredentialsPattern =
        #"\bno\s+(?:(?:new|fresh|additional|extra|valid|user|api|oauth|cli)\s+)*credentials?\b(?!\s+(?:(?:is|are|was|were|will\s+be|be)\s+)?(?:not\s+)?(?:required|needed|necessary|mandatory|essential|expected|requested|demanded|involved)\b)"#

    // Action/requirement statements that require affirmative, non-negated clause context.
    // Quoted/referenced login commands (e.g. "agy login") are intentionally excluded.
    private static let requirementAuthPhrases = [
        "sign in required", "sign-in required", "login required",
        "authentication required", "reauthentication required", "re-authentication required",
        "please sign in", "sign in first", "need to sign in", "must sign in",
        "please log in", "please login", "log in first", "need to log in", "must log in",
        "please reauthenticate", "please re-authenticate"
    ]

    // Boolean config/status fields explicitly disabling auth requirement.
    // End-of-value boundary prevents matching "login required: no valid credentials".
    private static let negatedBooleanAuthFieldPattern =
        #"\b(?:authentication|auth|sign[\s_-]*in|log[\s_-]*in|login|re-?auth(?:entication)?|credentials?)(?:[ _-]?(?:required|needed|necessary))\s*[:=]\s*(?:false|0|no|off|none)(?=\s*(?:$|[.,;\n\r\)\]}]))"#

    // Clause-level negation and conditional/advisory cues applied only to soft requirement/action
    // phrases (never to structured codes, strong machine tokens, or credential invalidity).
    private static let clauseNegationCuePattern =
        #"\b(?:do\s+not|don't|did\s+not|didn't|does\s+not|doesn't|would\s+not|wouldn't|should\s+not|shouldn't|need\s+not|needn't|must\s+not|mustn't|cannot|can't|never|no\s+(?:need|reason|requirement|longer)|not\s+(?:necessary|required|needed|mandatory|essential|expected|supposed|requiring|an?)|unnecessary|without|avoid(?:ing)?|skip(?:ping)?|bypass(?:ing)?|ignore|instead\s+of|only\s+if|no\s+(?:login|sign[\s-]*in|log[\s-]*in|auth(?:entication)?|re-?auth(?:entication)?)\s+(?:(?:is|are|was|were)\s+)?(?:required|needed|necessary|mandatory|essential))\b"#

    private static func normalizeForClassification(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: "[\u{200B}-\u{200D}\u{FEFF}]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[\u{2018}\u{2019}\u{FF07}]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "[\u{201C}\u{201D}\u{FF02}]", with: "\"", options: .regularExpression)
            .replacingOccurrences(of: "[\u{2013}\u{2014}\u{2212}\u{FF0D}]", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "[\u{00A0} \t]+", with: " ", options: .regularExpression)
    }

    private static func splitClauses(_ normalized: String) -> [String] {
        // Preserve periods inside domains/versions and colons inside key-value messages.
        let separated = normalized
            .replacingOccurrences(of: #"\.(?=\s|$)"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"[;\r!?\n|]+"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\s+-{1,2}\s+"#, with: "\n", options: .regularExpression)
        return separated
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func classifyFailureSignals(structuredCodes: [String], text: String) -> CLIError? {
        let lower = normalizeForClassification(text)
        // Priority 1: concrete network/transport failure evidence always wins so transient
        // transport outages never clear a valid historical snapshot.
        if networkPhrases.contains(where: { lower.contains($0) })
            || lower.range(of: networkWordPattern, options: .regularExpression) != nil
            || lower.range(of: networkTransportFailurePattern, options: .regularExpression) != nil
            || lower.range(of: tlsSslFailurePattern, options: .regularExpression) != nil
            || lower.range(of: proxyFailurePattern, options: .regularExpression) != nil {
            return .networkFailure
        }
        // Priority 2: explicit structured authentication error codes.
        if structuredCodes.contains(where: { structuredAuthCodes.contains(normalizeStructuredCode($0)) }) {
            return .signInRequired
        }
        // Priority 3: clause-level unstructured text analysis.
        for clause in splitClauses(lower) {
            let strippedBooleanFalse = clause.replacingOccurrences(
                of: negatedBooleanAuthFieldPattern,
                with: " ",
                options: .regularExpression
            )
            if strippedBooleanFalse.range(of: strongAuthTokenPattern, options: .regularExpression) != nil
                || credentialInvalidityPhrases.contains(where: { strippedBooleanFalse.contains($0) })
                || strippedBooleanFalse.range(of: bareMissingCredentialsPattern, options: .regularExpression) != nil {
                return .signInRequired
            }
            if strippedBooleanFalse.range(of: clauseNegationCuePattern, options: .regularExpression) != nil {
                continue
            }
            if requirementAuthPhrases.contains(where: { strippedBooleanFalse.contains($0) }) {
                return .signInRequired
            }
        }
        return nil
    }

    private static func normalizeStructuredCode(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func classifySpawnError(_ error: Error) -> CLIError {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return .cliNotFound
        }
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError) {
            return .cliNotFound
        }
        return .nonZeroExit(-1)
    }

    private static func limitKind(window: String?) -> ConnectedLimitKind {
        guard let value = trimmedNonEmpty(window)?.lowercased() else {
            return .other
        }
        switch value {
        case "5h", "5_h", "five_hour", "five-hour", "five hour", "fivehour", "18000s":
            return .session
        case "week", "weekly", "7d", "1w", "seven_day", "seven-day", "604800s":
            return .weekly
        default:
            return .other
        }
    }

    private static func shortLabel(kind: ConnectedLimitKind, window: String?, name: String?, id: String) -> String {
        switch kind {
        case .session: return "5h"
        case .weekly: return "week"
        default: return trimmedNonEmpty(window) ?? trimmedNonEmpty(name) ?? id
        }
    }

    private static let strictISO8601Regex = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(?:[Zz]|([+-])(\d{2}):(\d{2}))$"#
    )

    // R7-02: validate real Gregorian calendar dates strictly so impossible dates
    // like 2099-02-30T00:00:00Z become nil instead of normalizing to 2099-03-02.
    private static func validResetDate(_ raw: String?) -> Date? {
        guard let text = trimmedNonEmpty(raw) else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = strictISO8601Regex.firstMatch(in: text, range: fullRange) else {
            return nil
        }

        func intGroup(_ index: Int) -> Int? {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return Int(text[range])
        }

        guard let year = intGroup(1),
              let month = intGroup(2),
              let day = intGroup(3),
              let hour = intGroup(4),
              let minute = intGroup(5),
              let second = intGroup(6) else {
            return nil
        }

        guard (1...12).contains(month),
              (1...daysInGregorianMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second) else {
            return nil
        }

        var fractionalSeconds: TimeInterval = 0
        if let fracRange = Range(match.range(at: 7), in: text) {
            let digits = text[fracRange]
            if let value = Double("0.\(digits)"), value.isFinite {
                fractionalSeconds = value
            } else {
                return nil
            }
        }

        var offsetSeconds = 0
        if let signRange = Range(match.range(at: 8), in: text),
           let tzHour = intGroup(9),
           let tzMinute = intGroup(10) {
            guard (0...23).contains(tzHour), (0...59).contains(tzMinute) else {
                return nil
            }
            let sign = text[signRange] == "-" ? -1 : 1
            offsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        }

        var calendar = Calendar(identifier: .gregorian)
        guard let timeZone = TimeZone(secondsFromGMT: offsetSeconds) else { return nil }
        calendar.timeZone = timeZone

        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second

        guard let baseDate = calendar.date(from: components) else { return nil }
        let verified = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: baseDate)
        guard verified.year == year, verified.month == month, verified.day == day,
              verified.hour == hour, verified.minute == minute, verified.second == second else {
            return nil
        }
        let date = baseDate.addingTimeInterval(fractionalSeconds)
        guard date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    private static func daysInGregorianMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    private static let fractionTolerance = 1e-12

    private static func countDistinctFractions(sortedFractions: [Double]) -> Int {
        guard let first = sortedFractions.first else { return 0 }
        var count = 1
        var anchor = first
        for value in sortedFractions.dropFirst() where value - anchor > fractionTolerance {
            count += 1
            anchor = value
        }
        return count
    }

    // R7-07 / R9-04: order-independent reset_time merging for duplicate buckets sharing identity
    // and consistent remaining_fraction. Log only bucket type and count (no raw identifiers).
    private static func mergeResetDates(_ dates: [Date?], bucketKindLabel: String) -> Date? {
        var uniqueValid: [TimeInterval: Date] = [:]
        for date in dates.compactMap({ $0 }) {
            let timestamp = date.timeIntervalSince1970
            if uniqueValid[timestamp] == nil {
                uniqueValid[timestamp] = date
            }
        }
        if uniqueValid.isEmpty { return nil }
        if uniqueValid.count == 1 { return uniqueValid.values.first }
        NSLog("CodexIsland: conflicting reset_time values (%d distinct) for Antigravity %@ bucket; dropping reset_time conservatively",
              uniqueValid.count, bucketKindLabel)
        return nil
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func trimWhitespace(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        return Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }

    private static func extractStatus(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = object["status"] as? String else { return nil }
        return trimmedNonEmpty(status)
    }

    private static func extractStructuredCodes(from data: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var codes: [String] = []
        if let status = trimmedNonEmpty(object["status"] as? String) {
            codes.append(status)
        }
        if let errorText = trimmedNonEmpty(object["error"] as? String) {
            codes.append(errorText)
        } else if let errorDict = object["error"] as? [String: Any] {
            for key in ["code", "status", "reason"] {
                if let text = trimmedNonEmpty(errorDict[key] as? String) {
                    codes.append(text)
                }
            }
            collectStructuredDetailCodes(from: errorDict["details"], into: &codes)
        }
        collectStructuredDetailCodes(from: object["details"], into: &codes)
        return codes
    }

    private static func collectStructuredDetailCodes(from value: Any?, into codes: inout [String]) {
        if let array = value as? [Any] {
            for item in array {
                collectStructuredDetailCodes(from: item, into: &codes)
            }
        } else if let dict = value as? [String: Any] {
            for key in ["code", "status", "reason"] {
                if let text = trimmedNonEmpty(dict[key] as? String) {
                    codes.append(text)
                }
            }
        }
    }

    private static func extractErrorText(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var parts: [String] = []
        collectErrorFields(from: object["error"], into: &parts)
        for key in ["message", "error_description", "detail", "reason"] {
            if let text = trimmedNonEmpty(object[key] as? String) {
                parts.append(text)
            }
        }
        collectDetailStrings(from: object["details"], into: &parts)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func collectErrorFields(from value: Any?, into parts: inout [String]) {
        if let text = trimmedNonEmpty(value as? String) {
            parts.append(text)
            return
        }
        guard let dict = value as? [String: Any] else { return }
        for key in ["code", "message", "status", "reason", "detail", "error_description"] {
            if let text = trimmedNonEmpty(dict[key] as? String) {
                parts.append(text)
            }
        }
        collectDetailStrings(from: dict["details"], into: &parts)
    }

    private static func collectDetailStrings(from value: Any?, into parts: inout [String]) {
        if let text = trimmedNonEmpty(value as? String) {
            parts.append(text)
            return
        }
        if let array = value as? [Any] {
            for item in array {
                collectErrorFields(from: item, into: &parts)
            }
        } else if let dict = value as? [String: Any] {
            collectErrorFields(from: dict, into: &parts)
        }
    }

    private static let reservedGroupPrefixes = [
        "group-id:",
        "group-name:",
        "group-desc:",
        "group-empty:"
    ]

    private static func hasReservedGroupPrefix(_ value: String) -> Bool {
        let lower = value.lowercased()
        return reservedGroupPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func fallbackGroupID(name: String?, description: String?) -> String {
        if let name {
            return hasReservedGroupPrefix(name) ? "group-name:\(encodeIDComponent(name))" : name
        }
        if let description {
            return "group-desc:\(encodeIDComponent(description))"
        }
        return "group-empty:"
    }

    private static func encodeIDComponent(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func canonicalExplicitID(_ rawID: String, window: String?) -> String {
        let encodedID = encodeIDComponent(rawID)
        let encodedWindow = encodeIDComponent(window ?? "")
        return "id-window:id=\(encodedID)&window=\(encodedWindow)"
    }

    private static func fallbackBucketID(
        groupID: String,
        name: String?,
        window: String?,
        description: String?,
        bucketIndex: Int
    ) -> String {
        let encodedGroup = encodeIDComponent(groupID)
        if name != nil || window != nil {
            if let name {
                return "fallback:group=\(encodedGroup)&name=\(encodeIDComponent(name))&window=\(encodeIDComponent(window ?? ""))"
            }
            if let description {
                return "fallback:group=\(encodedGroup)&desc=\(encodeIDComponent(description))&window=\(encodeIDComponent(window ?? ""))"
            }
            return "fallback:group=\(encodedGroup)&name=&window=\(encodeIDComponent(window ?? ""))"
        }
        if let description {
            return "fallback:group=\(encodedGroup)&desc=\(encodeIDComponent(description))"
        }
        return "fallback:group=\(encodedGroup)&bucket-\(bucketIndex)"
    }

    private enum BucketKey: Hashable {
        case explicitID(id: String, window: String?)
        case fallback(name: String?, window: String?, description: String?, emptyIndex: Int?)
    }

    private struct DedupeKey: Hashable {
        let groupID: String
        let bucket: BucketKey
    }

    private struct ParsedBucketCandidate {
        let groupID: String
        let groupLabel: String?
        let rawID: String?
        let normName: String?
        let normWindow: String?
        let normDesc: String?
        let bucketIndex: Int
        let dedupeKey: DedupeKey
        let bucket: UsageBucket
        let usedFraction: Double
        let resetAt: Date?
    }

    private struct CLIResponse: Decodable {
        let status: String?
        let usage_data: UsageData?
    }

    private struct CommandResponse: Decodable {
        struct Command: Decodable {
            let name: String
            let data: UsageData
        }

        let command: Command
    }

    private struct UsageData: Decodable {
        let groups: [UsageGroup]?
    }

    private struct UsageGroup: Decodable {
        let id: OptionalGroupID?
        let name: String?
        let description: String?
        let buckets: [UsageBucket]?
    }

    private enum OptionalGroupID: Decodable {
        case missing
        case string(String)
        case invalid

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .missing
                return
            }
            if let text = try? container.decode(String.self) {
                self = .string(text)
                return
            }
            self = .invalid
        }
    }

    private struct UsageBucket: Decodable {
        let id: String?
        let name: String?
        let description: String?
        let window: String?
        let remaining_fraction: OptionalNumericFraction?
        let reset_time: OptionalResetTimeString?
        let disabled: Bool?
    }

    private struct OptionalResetTimeString: Decodable {
        let value: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                value = nil
                return
            }
            if let text = try? container.decode(String.self) {
                value = text
                return
            }
            // Ignore unsupported JSON types so a malformed reset_time does not fail valid sibling buckets.
            value = nil
        }
    }

    private struct OptionalNumericFraction: Decodable {
        let value: Double?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                value = nil
                return
            }
            // Reject booleans, strings, arrays, and objects without failing valid sibling buckets.
            if (try? container.decode(Bool.self)) != nil {
                value = nil
                return
            }
            if let number = try? container.decode(Double.self), number.isFinite {
                value = number
                return
            }
            value = nil
        }
    }
}

private final class BoundedDataCollector: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var overflowed = false

    init(limit: Int) {
        self.limit = limit
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    var didOverflow: Bool {
        lock.lock()
        defer { lock.unlock() }
        return overflowed
    }

    func readAll(from handle: FileHandle) {
        defer { try? handle.close() }
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { return }
            lock.lock()
            let remaining = limit - buffer.count
            if remaining > 0 {
                buffer.append(chunk.prefix(remaining))
            }
            if chunk.count > remaining {
                overflowed = true
            }
            lock.unlock()
        }
    }
}

private final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var didTimeout: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        lock.unlock()
    }

    func detach() {
        lock.lock()
        self.process = nil
        lock.unlock()
    }

    func markTimedOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !timedOut else { return false }
        timedOut = true
        return true
    }

    func terminateRunningProcess() {
        lock.lock()
        let runningProcess = process
        lock.unlock()
        guard let runningProcess, runningProcess.isRunning else { return }
        let pid = runningProcess.processIdentifier
        runningProcess.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillAttached = self.process === runningProcess
            self.lock.unlock()
            if stillAttached && runningProcess.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    func cancelAndTerminate() {
        lock.lock()
        cancelled = true
        lock.unlock()
        terminateRunningProcess()
    }
}
