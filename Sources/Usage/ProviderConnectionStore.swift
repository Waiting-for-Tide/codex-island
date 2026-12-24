import AppKit
import Combine

@MainActor
final class ProviderConnectionStore: ObservableObject {
    static let shared = ProviderConnectionStore()
    @Published private(set) var snapshots: [IslandProvider: ConnectedUsage] = [:]
    @Published private(set) var loading: Set<IslandProvider> = []
    private var tasks: [IslandProvider: Task<Void, Never>] = [:]
    private var generations: [IslandProvider: UUID] = [:]
    private var lastAttempt: [IslandProvider: Date] = [:]
    private var cooldown: [IslandProvider: Date] = [:]
    private var selection: AnyCancellable?
    private var selectedProviders = Set(ProviderVisibilityStore.shared.selected)

    private init() {
        selection = ProviderVisibilityStore.shared.$selected
            .dropFirst().receive(on: RunLoop.main).sink { [weak self] selected in
                guard let self else { return }
                let next = Set(selected)
                guard next != self.selectedProviders else { return }
                for provider in self.selectedProviders.subtracting(next) {
                    self.tasks.removeValue(forKey: provider)?.cancel()
                    self.generations.removeValue(forKey: provider)
                    self.loading.remove(provider)
                    self.lastAttempt.removeValue(forKey: provider)
                }
                self.selectedProviders = next
                UsageStore.shared.refreshForSelectionChange()
            }
    }

    func snapshot(_ provider: IslandProvider) -> ConnectedUsage {
        snapshots[provider] ?? ConnectedUsage(message: provider == .muse
            ? "Sign in with Muse Code to connect your subscription."
            : provider == .grok
            ? "Sign in with Grok CLI to connect your subscription."
            : "Sign in with agy CLI to connect your subscription.", needsLogin: true)
    }

    func limits(_ provider: IslandProvider) -> [ConnectedLimit] {
        let usage = snapshot(provider)
        return ProviderQuotaPreferences.resolve(usage,
            selection: ProviderQuotaPreferences.shared.selection(for: usage.storageScope(provider: provider)))
    }

    func primary(_ provider: IslandProvider) -> ConnectedLimit? {
        let usage = snapshot(provider)
        guard !usage.refreshFailed else { return nil }
        return ProviderQuotaPreferences.primary(limits(provider),
            selection: ProviderQuotaPreferences.shared.selection(for: usage.storageScope(provider: provider)))
    }

    func refreshSelected() {
        for provider in ProviderVisibilityStore.shared.selected where !provider.usesLegacyUsage {
            refresh(provider)
        }
    }

    func refresh(_ provider: IslandProvider, manually: Bool = false) {
        guard !provider.usesLegacyUsage, !loading.contains(provider) else { return }
        if let until = cooldown[provider], until > Date() { return }
        if !manually, let previous = lastAttempt[provider], Date().timeIntervalSince(previous) < 300 { return }
        if AppEnvironment.isDemo {
            if provider == .muse {
                snapshots[provider] = ConnectedUsage(limits: [
                    ConnectedLimit(id: "session", label: "5h", usedFraction: 0.38,
                        resetAt: Date().addingTimeInterval(7200), kind: .session),
                    ConnectedLimit(id: "weekly", label: "week", usedFraction: 0.62,
                        resetAt: Date().addingTimeInterval(86400), kind: .weekly)
                ], plan: "Power Usage", updatedAt: Date(), subscriptionActive: true)
                return
            }
            snapshots[provider] = ConnectedUsage(limits: [
                ConnectedLimit(id: "demo", label: provider == .grok ? "Credits" : "5h",
                    usedFraction: 0.38, resetAt: Date().addingTimeInterval(7200),
                    groupLabel: provider == .grok ? nil : "Gemini Models",
                    kind: provider == .grok ? .credits : .session)
            ], plan: provider == .grok ? "SuperGrok" : "AI Pro", updatedAt: Date())
            if provider == .antigravity {
                snapshots[provider]?.limits.append(ConnectedLimit(id: "weekly", label: "week",
                    usedFraction: 0.62, resetAt: Date().addingTimeInterval(86400),
                    groupLabel: "Gemini Models", kind: .weekly))
                snapshots[provider]?.limits.append(ConnectedLimit(id: "model", label: "Usage",
                    usedFraction: 0.21, resetAt: Date().addingTimeInterval(14400),
                    groupID: "claude", groupLabel: "Claude Models"))
            }
            return
        }
        loading.insert(provider)
        lastAttempt[provider] = Date()
        let generation = UUID()
        generations[provider] = generation
        tasks[provider] = Task {
            defer {
                if generations[provider] == generation {
                    loading.remove(provider)
                    tasks[provider] = nil
                    generations[provider] = nil
                }
            }
            do {
                let fetched: ConnectedUsage
                if provider == .muse {
                    fetched = try await MuseConnection.fetch()
                } else if provider == .antigravity {
                    fetched = try await AntigravityConnection.fetch()
                } else {
                    fetched = try await ProviderSessionRecovery.fetch {
                        try await GrokConnection.fetch()
                    } renew: {
                        try await ProviderSessionRecovery.renew("grok")
                    }
                }
                guard !Task.isCancelled else { return }
                if provider == .antigravity {
                    ProviderQuotaPreferences.shared.migrateIfNeeded(
                        fetched, for: fetched.storageScope(provider: provider))
                }
                snapshots[provider] = fetched
                if fetched.accountID != nil || fetched.account != nil {
                    for limit in fetched.limits
                    where !(provider == .antigravity && ProviderQuotaPreferences.isUnstableAnonymousBucketID(limit.id)) {
                        UsageHistoryStore.shared.record(key: fetched.historyKey(provider: provider, limit: limit),
                                                        window: limit.window, at: fetched.updatedAt ?? Date())
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                if provider == .antigravity {
                    snapshots[provider] = AntigravityConnection.failedSnapshot(
                        previous: snapshots[provider], error: error)
                    return
                }
                let museFailure = error as? MuseConnection.Failure
                let error = museFailure?.underlying ?? error
                var message: String
                var needsLogin = false
                switch error {
                case ProviderConnectionError.http(403) where provider == .muse:
                    needsLogin = true
                    message = "Open Muse Code and run /login, then refresh the connection."
                case ProviderConnectionError.signIn, ProviderConnectionError.expired,
                     ProviderConnectionError.http(401):
                    needsLogin = true
                    message = provider == .muse ? "Open Muse Code and run /login, then refresh the connection."
                        : "Run grok login, then refresh the connection."
                case ProviderConnectionError.http(429):
                    cooldown[provider] = Date().addingTimeInterval(900)
                    message = "Rate limited. Retrying in 15 minutes."
                default:
                    message = provider == .muse ? "Could not read Muse Code usage. Check your CLI login, then refresh."
                        : "Could not read Grok usage. Try refreshing the connection."
                }
                snapshots[provider] = provider == .muse
                    ? MuseConnection.failedSnapshot(previous: snapshots[provider], failure: museFailure,
                        message: message, needsLogin: needsLogin)
                    : ConnectedUsage(message: message, needsLogin: needsLogin)
            }
        }
    }

    func connect(_ provider: IslandProvider) {
        connect(
            provider,
            writeScript: { content, url in
                try content.write(to: url, atomically: true, encoding: .utf8)
            },
            setPermissions: { attributes, path in
                try FileManager.default.setAttributes(attributes, ofItemAtPath: path)
            },
            openFile: { NSWorkspace.shared.open($0) }
        )
    }

    func connect(
        _ provider: IslandProvider,
        writeScript: (String, URL) throws -> Void,
        setPermissions: ([FileAttributeKey: Any], String) throws -> Void,
        openFile: (URL) -> Bool
    ) {
        guard !provider.usesLegacyUsage else { return }
        let command = provider == .muse ? "muse" : provider == .grok ? "grok" : "agy"
        guard let binary = ProviderSessionRecovery.binary(command) else {
            let installURL = provider == .muse ? "https://dev.meta.ai/docs/muse-code"
                : provider == .grok ? "https://grok.com/build" : "https://antigravity.google/docs/cli/install/"
            if let url = URL(string: installURL) { NSWorkspace.shared.open(url) }
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("CodexIsland-\(command)-\(UUID().uuidString).command")
        let quoted = "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "'"
        do {
            let arguments = provider == .grok ? " login" : ""
            try writeScript("#!/bin/sh\n" + quoted + arguments + "\n", file)
            try setPermissions([.posixPermissions: 0o700], file.path)
        } catch {
            try? FileManager.default.removeItem(at: file)
            recordLocalLaunchFailure(for: provider)
            return
        }
        if !openFile(file) {
            recordLocalLaunchFailure(for: provider)
        }
    }

    // R11-03: local launcher script write, permission, or open failures are not
    // account authentication failures. Preserve any existing successful snapshot.
    private func recordLocalLaunchFailure(for provider: IslandProvider) {
        let message: String
        switch provider {
        case .muse:
            message = "Could not create the Muse Code launcher script. Open Muse Code and run /login, then refresh."
        case .grok:
            message = "Could not create the Grok CLI launcher script. Run grok login in Terminal, then refresh."
        default:
            message = "Could not create the agy CLI launcher script. Open agy CLI in Terminal, then refresh."
        }
        if var previous = snapshots[provider], !previous.limits.isEmpty, previous.updatedAt != nil {
            previous.message = message
            previous.needsLogin = false
            previous.refreshFailed = true
            snapshots[provider] = previous
            return
        }
        snapshots[provider] = ConnectedUsage(
            message: message,
            needsLogin: snapshots[provider]?.needsLogin ?? false
        )
    }
}
