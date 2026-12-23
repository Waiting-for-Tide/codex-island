import Foundation

@main
struct ProviderConnectionTests {
    static var failures = 0
    static func expect(_ value: Bool, _ label: String) {
        if value { print("PASS \(label)") } else { failures += 1; print("FAIL \(label)") }
    }
    static func data(_ text: String) -> Data { Data(text.utf8) }

    @MainActor
    static func main() throws {
        var unsubscribed = ConnectedUsage(limits: [
            ConnectedLimit(id: "credits", label: "Credits", usedFraction: nil, resetAt: Date())
        ], plan: " FREE ", updatedAt: Date())
        expect(unsubscribed.hasNoActiveSubscription, "free account without a reading shows subscription state")
        unsubscribed.limits[0] = ConnectedLimit(id: "credits", label: "Credits", usedFraction: 0, resetAt: nil)
        expect(!unsubscribed.hasNoActiveSubscription, "real zero usage remains visible even on free plans")
        unsubscribed.limits = []
        unsubscribed.plan = "SuperGrok"
        expect(!unsubscribed.hasNoActiveSubscription, "missing paid-plan data is not an inactive subscription")
        unsubscribed.plan = nil
        expect(!unsubscribed.hasNoActiveSubscription, "unknown plans are not treated as unsubscribed")
        unsubscribed.plan = "free"
        unsubscribed.needsLogin = true
        expect(!unsubscribed.hasNoActiveSubscription, "sign-in failures take precedence over subscription state")
        expect(!ConnectedUsage(plan: "free").hasNoActiveSubscription, "subscription state requires a successful fetch")
        let suite = "CodexIsland.ProviderTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Cannot create test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }
        var store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.claude, .codex], "new install preserves the existing two providers")
        store.set(nil, at: 0)
        expect(store.selected.count == 2, "left slot cannot be removed")
        store.set(nil, at: 1)
        store.set(.codex, at: 0)
        expect(store.left == .codex && store.right == nil, "single Codex occupies left slot")
        store.swap()
        expect(store.selected == [.codex], "single provider swap is a no-op")
        store.set(.codex, at: 1)
        expect(store.selected == [.codex], "adding duplicate cannot consume second slot")
        store.set(.antigravity, at: 1)
        store.swap()
        expect(store.selected == [.antigravity, .codex], "swap changes both positions")
        store.set(.grok, at: 1)
        expect(store.selected == [.antigravity, .grok], "replacing a slot keeps the other intact")
        store.set(.grok, at: 0)
        expect(store.selected == [.grok, .antigravity], "choosing occupied provider swaps slots")
        store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.grok, .antigravity], "order survives relaunch")
        for left in IslandProvider.allCases {
            for right in IslandProvider.allCases {
                store.set(left, at: 0)
                store.set(right, at: 1)
                expect((1...2).contains(store.selected.count) && Set(store.selected).count == store.selected.count,
                       "valid selection for \(left) / \(right)")
            }
        }
        defaults.removeObject(forKey: ProviderVisibilityStore.selectionKey)
        defaults.set(false, forKey: "MacIsland.claudeVisible")
        defaults.set(true, forKey: "MacIsland.codexVisible")
        store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.codex], "migrates Codex-only preference to left")
        defaults.removeObject(forKey: ProviderVisibilityStore.selectionKey)
        defaults.set(false, forKey: "MacIsland.codexVisible")
        store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.claude], "migrates both hidden to one provider")
        defaults.set(["unknown", "grok", "grok", "antigravity", "codex"], forKey: ProviderVisibilityStore.selectionKey)
        store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.grok, .antigravity], "repairs invalid, duplicate, and over-capacity preferences")

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let credential = try GrokConnection.credential(from: data(#"{"https://accounts.x.ai/sign-in":{"key":"legacy"},"https://auth.x.ai::test":{"key":"oidc","expires_at":"2099-01-01T00:00:00Z"}}"#), now: now)
        expect(credential.key == "oidc", "prefers SuperGrok OAuth over legacy session")
        do {
            _ = try GrokConnection.credential(from: data(#"{"https://auth.x.ai::test":{"key":"expired","expires_at":"2020-01-01T00:00:00Z"}}"#), now: now)
            expect(false, "expired token rejected")
        } catch ProviderConnectionError.expired { expect(true, "expired token rejected") }
        let zero = try GrokConnection.parse(data(#"{"config":{"creditUsagePercent":0}}"#))
        expect(zero.primary?.usedFraction == 0, "zero credits is a real reading")
        let unknown = try GrokConnection.parse(data(#"{"config":{"currentPeriod":{"end":"2099-01-01T00:00:00Z"}}}"#))
        expect(unknown.primary == nil && unknown.message != nil, "period-only billing does not invent zero")
        let ratio = try GrokConnection.parse(data(#"{"config":{"onDemandUsed":{"val":25},"onDemandCap":{"val":100}}}"#))
        expect(ratio.primary == nil, "extra spending cannot substitute for subscription usage")
        let invalid = try GrokConnection.parse(data(#"{"config":{"creditUsagePercent":-10}}"#))
        expect(invalid.primary == nil, "negative quota is not a reading")

        let summary = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","response":{"ok":true},"usage_data":{"groups":[{"name":"Gemini Models","description":"Gemini quota","buckets":[{"id":"gemini-5h","name":"Five hours","window":"5h","remaining_fraction":0.7,"reset_time":"2099-01-01T05:00:00Z"},{"id":"gemini-weekly","name":"Weekly","window":"weekly","remaining_fraction":0,"reset_time":"2099-01-08T00:00:00Z"},{"id":"disabled-bucket","window":"5h","disabled":true,"remaining_fraction":1}]}]}}"#))
        expect(summary.limits.count == 2, "reads quota groups and excludes disabled buckets")
        expect(abs((summary.primary?.usedFraction ?? 0) - 0.3) < 0.0001, "remaining converts to used")
        expect(summary.limits[1].usedFraction == 1, "zero remaining means fully used")
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini","buckets":[{"id":"gemini-weekly","window":"weekly"}]}]}}"#))
            expect(false, "missing remaining_fraction is rejected instead of synthesizing zero")
        } catch AntigravityConnection.CLIError.noValidBuckets {
            expect(true, "missing remaining_fraction is rejected instead of synthesizing zero")
        }
        let multiGroup = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2099-01-01T00:00:00.000Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":0.25,"reset_time":"2099-01-01T05:00:00Z"}]}]}}"#))
        expect(multiGroup.limits.count == 2 && Set(multiGroup.limits.map(\.groupID)) == ["Gemini Models", "Claude and GPT models"],
               "groups keep distinct identities")
        do {
            _ = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","response":{}}"#))
            expect(false, "missing usage_data rejected")
        } catch AntigravityConnection.CLIError.usageDataMissing {
            expect(true, "missing usage_data rejected")
        }
        let defaultsSelection = QuotaSelection()
        let automatic = ProviderQuotaPreferences.resolve(summary, selection: defaultsSelection)
        expect(automatic.map(\.kind) == [.session, .weekly], "Antigravity defaults order session then week")
        var reordered = summary
        reordered.limits.reverse()
        expect(ProviderQuotaPreferences.resolve(reordered, selection: defaultsSelection).map(\.id) == automatic.map(\.id),
               "API ordering cannot change displayed metrics")
        var withArgon = summary
        withArgon.limits.append(ConnectedLimit(id: "gemini-argon-wtu-weekly", label: "week", usedFraction: 0,
            resetAt: nil, groupID: "Gemini 4 Argon", groupLabel: "Gemini 4 Argon", kind: .weekly))
        expect(ProviderQuotaPreferences.resolve(withArgon, selection: defaultsSelection).map(\.id) == automatic.map(\.id),
               "new Argon group cannot replace the standard Gemini default")
        withArgon.limits.reverse()
        expect(ProviderQuotaPreferences.resolve(withArgon, selection: defaultsSelection).map(\.id) == automatic.map(\.id),
               "standard Gemini stays the default regardless of group ordering")
        let argonSelection = QuotaSelection(groupID: "Gemini 4 Argon")
        let argonLimits = ProviderQuotaPreferences.resolve(withArgon, selection: argonSelection)
        expect(argonLimits.count == 1 && argonLimits[0].kind == .weekly,
               "selecting Argon displays its single real weekly metric")
        expect(ProviderQuotaPreferences.primary(argonLimits, selection: argonSelection)?.id == "gemini-argon-wtu-weekly",
               "Argon peek and alerts use the selected weekly metric")
        let argonOnly = ConnectedUsage(limits: argonLimits)
        expect(ProviderQuotaPreferences.resolve(argonOnly, selection: defaultsSelection).map(\.id) == argonLimits.map(\.id),
               "Argon-only responses still have an automatic default")
        let custom = QuotaSelection(groupID: automatic[0].groupID,
                                    metricIDs: [automatic[1].id, automatic[0].id], primaryID: automatic[1].id)
        let resolved = ProviderQuotaPreferences.resolve(summary, selection: custom)
        expect(resolved.map(\.id) == custom.metricIDs, "custom order is preserved")
        expect(ProviderQuotaPreferences.primary(resolved, selection: custom)?.kind == .weekly,
               "peek and alert select the same custom metric")
        let prefs = ProviderQuotaPreferences(defaults: defaults)
        prefs.save(custom, for: "fixture")
        expect(ProviderQuotaPreferences(defaults: defaults).selection(for: "fixture") == custom,
               "metric preferences survive relaunch")
        expect(ProviderQuotaPreferences.resolve(summary, selection: QuotaSelection(groupID: "removed")).isEmpty,
               "removed pinned group is not silently replaced")
        var otherAccount = summary
        otherAccount.accountID = "another-account"
        expect(summary.historyKey(provider: .antigravity, limit: automatic[0]) !=
               otherAccount.historyKey(provider: .antigravity, limit: automatic[0]), "history is isolated by account")
        expect(ProviderQuotaPreferences.resolve(zero, selection: defaultsSelection).count == 1,
               "Grok gets one real credits metric")
        let tolerant = try GrokConnection.credential(from: data(#"{"unrelated":{"value":true},"https://auth.x.ai::test":{"key":"valid"}}"#))
        expect(tolerant.key == "valid", "unrelated auth entries cannot break Grok session reading")
        if failures > 0 { exit(1) }
    }
}
