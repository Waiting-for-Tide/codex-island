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
            let errorDetail = extractErrorText(from: trimmed) ?? ""
            let stderrText = String(data: stderr, encoding: .utf8) ?? ""
            let combined = "\(status) \(errorDetail) \(stderrText)"
            if let classified = classifyMessage(combined) {
                throw classified
            }
            throw CLIError.nonSuccessStatus(status)
        }

        guard let groups = root.usage_data?.groups, !groups.isEmpty else {
            throw CLIError.usageDataMissing
        }

        var limits: [ConnectedLimit] = []
        var seen = Set<String>()

        for (groupIndex, group) in groups.enumerated() {
            let groupName = trimmedNonEmpty(group.name)
            let groupDescription = trimmedNonEmpty(group.description)
            let groupID = groupName ?? "group-\(groupIndex)"
            let groupLabel = groupName ?? groupDescription

            for (bucketIndex, bucket) in (group.buckets ?? []).enumerated() where bucket.disabled != true {
                guard let remaining = bucket.remaining_fraction.flatMap({ ProviderPayload.fraction($0.value) }) else {
                    continue
                }
                let used = 1 - remaining
                let bucketID = trimmedNonEmpty(bucket.id)
                    ?? trimmedNonEmpty(bucket.name)
                    ?? trimmedNonEmpty(bucket.window)
                    ?? "bucket-\(bucketIndex)"
                let dedupeKey = "\(groupID)|\(bucketID)"
                guard seen.insert(dedupeKey).inserted else { continue }

                let kind = limitKind(window: bucket.window, fallbackName: bucket.name ?? bucket.description)
                let label = shortLabel(kind: kind, window: bucket.window, name: bucket.name, id: bucketID)
                let resetAt = validResetDate(bucket.reset_time)

                limits.append(ConnectedLimit(
                    id: bucketID,
                    label: label,
                    usedFraction: used,
                    resetAt: resetAt,
                    groupID: groupID,
                    groupLabel: groupLabel,
                    kind: kind
                ))
            }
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
            let errorDetail = extractErrorText(from: stdout) ?? ""
            let stderrText = String(data: stderr, encoding: .utf8) ?? ""
            if let classified = classifyMessage("\(jsonStatus) \(errorDetail) \(stderrText)") {
                return classified
            }
            return .nonSuccessStatus(jsonStatus)
        }
        let combined = [
            String(data: stderr, encoding: .utf8) ?? "",
            String(data: stdout, encoding: .utf8) ?? ""
        ].joined(separator: " ")
        if let classified = classifyMessage(combined) {
            return classified
        }
        return .nonZeroExit(exitCode)
    }

    private static func classifyMessage(_ text: String) -> CLIError? {
        let lower = text.lowercased()
        let authKeywords = [
            "not signed in", "not logged in", "sign in", "login required",
            "authentication required", "unauthenticated", "auth_required",
            "no credentials", "token expired", "invalid_grant", "agy login",
            "please log in", "please login"
        ]
        if authKeywords.contains(where: { lower.contains($0) }) {
            return .signInRequired
        }
        let networkKeywords = [
            "network", "connection refused", "connection reset", "no such host",
            "could not resolve", "dns", "offline", "timed out", "timeout",
            "dial tcp", "tls", "eof", "unreachable", "proxy", "socket"
        ]
        if networkKeywords.contains(where: { lower.contains($0) }) {
            return .networkFailure
        }
        return nil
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

    private static func limitKind(window: String?, fallbackName: String?) -> ConnectedLimitKind {
        if let rawWindow = trimmedNonEmpty(window) {
            let value = rawWindow.lowercased()
            if value == "weekly" || value == "week" || value == "7d" || value == "1w"
                || value == "seven_day" || value == "seven-day" || value == "604800s"
                || value.contains("week") || value.contains("7d") || value.contains("1w") {
                return .weekly
            }
            if value == "5h" || value == "5_h" || value == "five_hour" || value == "five-hour"
                || value == "five hour" || value == "fivehour" || value == "18000s"
                || value.contains("5h") || value.contains("five hour") || value.contains("five_hour")
                || value.contains("five-hour") || value.contains("session") {
                return .session
            }
            return .other
        }
        if let rawName = trimmedNonEmpty(fallbackName) {
            let value = rawName.lowercased()
            if value.contains("week") || value.contains("7d") { return .weekly }
            if value.contains("five") || value.contains("5h") || value.contains("5 hour") { return .session }
        }
        return .other
    }

    private static func shortLabel(kind: ConnectedLimitKind, window: String?, name: String?, id: String) -> String {
        switch kind {
        case .session: return "5h"
        case .weekly: return "week"
        default: return trimmedNonEmpty(window) ?? trimmedNonEmpty(name) ?? id
        }
    }

    private static func validResetDate(_ raw: String?) -> Date? {
        guard let text = trimmedNonEmpty(raw),
              let date = ProviderPayload.date(text),
              date.timeIntervalSince1970 > 0 else {
            return nil
        }
        return date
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

    private static func extractErrorText(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = object["error"] as? String { return error }
        if let errorDict = object["error"] as? [String: Any] {
            return [errorDict["code"], errorDict["message"], errorDict["status"]]
                .compactMap { $0 as? String }
                .joined(separator: " ")
        }
        return object["message"] as? String
    }

    private struct CLIResponse: Decodable {
        let status: String?
        let usage_data: UsageData?
    }

    private struct UsageData: Decodable {
        let groups: [UsageGroup]?
    }

    private struct UsageGroup: Decodable {
        let name: String?
        let description: String?
        let buckets: [UsageBucket]?
    }

    private struct UsageBucket: Decodable {
        let id: String?
        let name: String?
        let description: String?
        let window: String?
        let remaining_fraction: OptionalNumericFraction?
        let reset_time: String?
        let disabled: Bool?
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
