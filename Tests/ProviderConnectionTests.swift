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

        // D1 / R3-R1-02: P1-02 preference stability across sibling add/reorder/remove/restore.
        let p102One = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8}]}]}}"#))
        let p102Target = p102One.limits[0]
        let p102Sel = QuotaSelection(groupID: p102Target.groupID, metricIDs: [p102Target.id], primaryID: p102Target.id)
        let p102Both = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"5h","remaining_fraction":0.8},{"id":"quota-A","window":"week","remaining_fraction":0.2}]}]}}"#))
        let p102Rev = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"week","remaining_fraction":0.2},{"id":"quota-A","window":"5h","remaining_fraction":0.8}]}]}}"#))
        let p102WeekOnly = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"quota-A","window":"week","remaining_fraction":0.2}]}]}}"#))

        let p102ResolvedBoth = ProviderQuotaPreferences.resolve(p102Both, selection: p102Sel)
        let p102ResolvedRev = ProviderQuotaPreferences.resolve(p102Rev, selection: p102Sel)
        let p102ResolvedWeek = ProviderQuotaPreferences.resolve(p102WeekOnly, selection: p102Sel)
        let p102ResolvedBack = ProviderQuotaPreferences.resolve(p102One, selection: p102Sel)
        expect(ProviderQuotaPreferences.primary(p102ResolvedBoth, selection: p102Sel)?.kind == .session
               && abs((ProviderQuotaPreferences.primary(p102ResolvedBoth, selection: p102Sel)?.usedFraction ?? -1) - 0.2) < 0.0001,
               "P1-02 adding week sibling keeps 5h preference pinned to 5h (20%)")
        expect(ProviderQuotaPreferences.primary(p102ResolvedRev, selection: p102Sel)?.kind == .session
               && abs((ProviderQuotaPreferences.primary(p102ResolvedRev, selection: p102Sel)?.usedFraction ?? -1) - 0.2) < 0.0001,
               "P1-02 reversing sibling order keeps 5h preference pinned to 5h (20%)")
        expect(p102ResolvedWeek.count == 1 && p102ResolvedWeek[0].label == "Unavailable"
               && p102ResolvedWeek[0].usedFraction == nil
               && ProviderQuotaPreferences.primary(p102ResolvedWeek, selection: p102Sel)?.usedFraction == nil,
               "P1-02 removing 5h shows Unavailable and never rebinds to week")
        expect(ProviderQuotaPreferences.primary(p102ResolvedBack, selection: p102Sel)?.kind == .session
               && abs((ProviderQuotaPreferences.primary(p102ResolvedBack, selection: p102Sel)?.usedFraction ?? -1) - 0.2) < 0.0001,
               "P1-02 restoring 5h re-matches original preference")

        // M1 / I09 (R11-01 policy update): legacy group name + bare/named bucket IDs lack provable
        // historical identity equivalence, so speculative auto-migration is disabled and they stay Unavailable.
        let m1Usage = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"g","name":"Gemini Models","buckets":[{"name":"Usage","window":"5h","remaining_fraction":0.8},{"id":"w","window":"week","remaining_fraction":0.2}]}]}}"#))
        let m1LegacySel = QuotaSelection(groupID: "Gemini Models", metricIDs: ["w", "Usage"], primaryID: "Usage")
        let m1Resolved = ProviderQuotaPreferences.resolve(m1Usage, selection: m1LegacySel)
        let m1Primary = ProviderQuotaPreferences.primary(m1Resolved, selection: m1LegacySel)
        expect(m1Resolved.isEmpty && m1Primary == nil,
               "M1/I09 (R11-01) legacy group name + bucket IDs stay unavailable instead of speculatively migrating")
        let m1SecondPass = ProviderQuotaPreferences.resolve(m1Usage, selection: m1LegacySel)
        expect(m1SecondPass.map(\.id) == m1Resolved.map(\.id),
               "M1/I09 (R11-01) repeated resolution remains deterministic and idempotent")

        // M3 / I10 (R11-01 update): unverified legacy group name + legacy metric IDs return empty/unavailable without picking first item.
        let m3AmbiguousBucket = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Gemini Models","buckets":[{"name":"Usage","window":"5h","remaining_fraction":0.8},{"name":"Usage","window":"week","remaining_fraction":0.2}]}]}}"#))
        let m3Sel = QuotaSelection(groupID: "Gemini Models", metricIDs: ["Usage"], primaryID: "Usage")
        let m3Resolved = ProviderQuotaPreferences.resolve(m3AmbiguousBucket, selection: m3Sel)
        expect(m3Resolved.isEmpty && ProviderQuotaPreferences.primary(m3Resolved, selection: m3Sel) == nil,
               "M3/I10 (R11-01) ambiguous legacy bucket name stays unavailable without picking first item")
        let m3AmbiguousExplicit = ProviderQuotaPreferences.resolve(p102Both, selection: QuotaSelection(groupID: "Gemini Models", metricIDs: ["quota-A"], primaryID: "quota-A"))
        expect(m3AmbiguousExplicit.isEmpty,
               "M3/I10 (R11-01) ambiguous legacy bare explicit ID stays unavailable without picking first item")
        let m3AmbiguousGroups = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"g1","name":"Gemini Models","buckets":[{"id":"a","window":"5h","remaining_fraction":0.8}]},{"id":"g2","name":"Gemini Models","buckets":[{"id":"b","window":"5h","remaining_fraction":0.2}]}]}}"#))
        expect(ProviderQuotaPreferences.resolve(m3AmbiguousGroups, selection: QuotaSelection(groupID: "Gemini Models", metricIDs: ["a"], primaryID: "a")).isEmpty,
               "M3/I10 ambiguous legacy group name returns empty instead of silently choosing one group")

        // M4 / I15: non-Antigravity (Grok) exact-ID behavior is unaffected.
        let grokCustom = QuotaSelection(groupID: "default", metricIDs: ["missing"], primaryID: "missing")
        let grokRes = ProviderQuotaPreferences.resolve(zero, selection: grokCustom)
        expect(grokRes.count == 1 && grokRes[0].label == "Unavailable" && grokRes[0].usedFraction == nil,
               "Grok unresolved custom metric still returns Unavailable without Antigravity fallback")

        // I12 (R11-01 update): legacy fallback string without group= under unverified group name stays unavailable.
        let i12Usage = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"fallback:name=q&window=5h","window":"5h","remaining_fraction":0.8},{"name":"Q","window":"5h","remaining_fraction":0.2}]}]}}"#))
        let i12Legacy = ProviderQuotaPreferences.resolve(i12Usage, selection: QuotaSelection(groupID: "G", metricIDs: ["fallback:name=q&window=5h"], primaryID: "fallback:name=q&window=5h"))
        expect(i12Legacy.isEmpty,
               "I12 (R11-01) legacy fallback string matching both official ID and missing-ID bucket stays unavailable")
        let i12Pinned = QuotaSelection(groupID: "G", metricIDs: [i12Usage.limits[0].id], primaryID: i12Usage.limits[0].id)
        expect(abs((ProviderQuotaPreferences.primary(ProviderQuotaPreferences.resolve(i12Usage, selection: i12Pinned), selection: i12Pinned)?.usedFraction ?? -1) - 0.2) < 0.0001,
               "I12 canonical ID uniquely selects official bucket")

        // MARK: - R7-01: one-shot legacy migration persistence & anti-rebinding across rounds
        let r7Suite = "CodexIsland.R7PrefsTests.\(UUID().uuidString)"
        guard let r7Defaults = UserDefaults(suiteName: r7Suite) else { fatalError("Cannot create R7 test defaults") }
        defer { r7Defaults.removePersistentDomain(forName: r7Suite) }
        var r7Prefs = ProviderQuotaPreferences(defaults: r7Defaults)

        // Legacy JSON without blockedLegacyMetricIDs must decode cleanly.
        let legacyJSON = #"{"scope-legacy":{"groupID":"G","metricIDs":["x"],"primaryID":"x"}}"#
        r7Defaults.set(Data(legacyJSON.utf8), forKey: "MacIsland.providerQuotaPreferences.v1")
        r7Prefs = ProviderQuotaPreferences(defaults: r7Defaults)
        expect(r7Prefs.selection(for: "scope-legacy").blockedLegacyMetricIDs == nil
               && r7Prefs.selection(for: "scope-legacy").metricIDs == ["x"],
               "R7-01 legacy QuotaSelection JSON without blockedLegacyMetricIDs decodes cleanly")

        let r7Only5h = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"Gemini Models","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r7WeekThen5h = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"Gemini Models","buckets":[{"id":"x","window":"week","remaining_fraction":0.27},{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r75hThenWeek = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"Gemini Models","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81},{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r7OnlyWeek = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"Gemini Models","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r7Neither = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"G","name":"Gemini Models","buckets":[{"id":"other","window":"15h","remaining_fraction":0.5}]}]}}"#))

        let r7Scope = "antigravity.r7-main"
        // R11-01: canonical selections remain pinned across sibling add/remove/reorder/restore.
        let r7CanonicalSel = QuotaSelection(groupID: "group-id:G",
                                            metricIDs: ["id-window:id=x&window=5h"],
                                            primaryID: "id-window:id=x&window=5h")
        r7Prefs.save(r7CanonicalSel, for: r7Scope)
        let migrated1 = r7Prefs.migrateIfNeeded(r7Only5h, for: r7Scope)
        expect(migrated1 == r7CanonicalSel,
               "R7-01 (R11-01) canonical 5h ID selection stays preserved unchanged")
        let reloaded1 = ProviderQuotaPreferences(defaults: r7Defaults)
        expect(reloaded1.selection(for: r7Scope) == migrated1,
               "R7-01 canonical ID persists across relaunch")

        let r7Seq: [(String, ConnectedUsage, String, Double?)] = [
            ("week+5h", r7WeekThen5h, "5h", 0.19),
            ("5h+week", r75hThenWeek, "5h", 0.19),
            ("only-week (5h missing)", r7OnlyWeek, "Unavailable", nil),
            ("both missing", r7Neither, "Unavailable", nil),
            ("only-week again", r7OnlyWeek, "Unavailable", nil),
            ("restore-5h", r7Only5h, "5h", 0.19),
            ("week restored", r7WeekThen5h, "5h", 0.19)
        ]
        for (stage, usage, expectedLabel, expectedUsed) in r7Seq {
            let res = reloaded1.resolve(usage, for: r7Scope)
            let p = reloaded1.primary(res, for: r7Scope)
            let usedOK: Bool
            if let expectedUsed {
                usedOK = abs((res.first?.usedFraction ?? -1) - expectedUsed) < 0.0001 && p?.label == expectedLabel
            } else {
                usedOK = res.first?.usedFraction == nil && (p == nil || p?.usedFraction == nil)
            }
            expect(res.count == 1 && res[0].label == expectedLabel && usedOK,
                   "R7-01 sequence \(stage) yields \(expectedLabel) without rebinding")
        }
        expect(ProviderQuotaPreferences(defaults: r7Defaults).selection(for: r7Scope) == migrated1,
               "R7-01 repeated refreshes remain idempotent and never mutate persisted ID")

        // Ambiguous legacy ID on first sight must block rebinding even after sibling disappears.
        let r7AmbScope = "antigravity.r7-ambiguous"
        r7Prefs.save(QuotaSelection(groupID: "group-id:G", metricIDs: ["x"], primaryID: "x"), for: r7AmbScope)
        let ambFirst = r7Prefs.resolve(r7WeekThen5h, for: r7AmbScope)
        expect(ambFirst.count == 1 && ambFirst[0].label == "Unavailable" && ambFirst[0].usedFraction == nil
               && r7Prefs.selection(for: r7AmbScope).blockedLegacyMetricIDs == ["x"],
               "R7-01 initially ambiguous legacy x stays Unavailable and records block")
        let ambAfterReload = ProviderQuotaPreferences(defaults: r7Defaults)
        let ambOnlyWeek = ambAfterReload.resolve(r7OnlyWeek, for: r7AmbScope)
        let ambOnly5h = ambAfterReload.resolve(r7Only5h, for: r7AmbScope)
        expect(ambOnlyWeek.count == 1 && ambOnlyWeek[0].label == "Unavailable" && ambOnlyWeek[0].usedFraction == nil,
               "R7-01 blocked ambiguous x does not silently bind when only week remains")
        expect(ambOnly5h.count == 1 && ambOnly5h[0].label == "Unavailable" && ambOnly5h[0].usedFraction == nil,
               "R7-01 blocked ambiguous x waits for explicit reselection even if only 5h remains")
        ambAfterReload.save(QuotaSelection(groupID: "group-id:G", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h"), for: r7AmbScope)
        expect(ambAfterReload.selection(for: r7AmbScope).blockedLegacyMetricIDs == nil,
               "R7-01 explicit reselection clears blockedLegacyMetricIDs")

        // Failed / empty snapshots must never trigger migration.
        let r7FailScope = "antigravity.r7-fail"
        let r7InitialFailSel = QuotaSelection(groupID: "Gemini Models", metricIDs: ["x"], primaryID: "x")
        r7Prefs.save(r7InitialFailSel, for: r7FailScope)
        var failedUsage = r7Only5h
        failedUsage.refreshFailed = true
        expect(r7Prefs.migrateIfNeeded(failedUsage, for: r7FailScope) == r7InitialFailSel,
               "R7-01 refreshFailed snapshot never migrates preferences")
        var loginUsage = r7Only5h
        loginUsage.needsLogin = true
        expect(r7Prefs.migrateIfNeeded(loginUsage, for: r7FailScope) == r7InitialFailSel,
               "R7-01 needsLogin snapshot never migrates preferences")
        var noDateUsage = r7Only5h
        noDateUsage.updatedAt = nil
        expect(r7Prefs.migrateIfNeeded(noDateUsage, for: r7FailScope) == r7InitialFailSel,
               "R7-01 snapshot without updatedAt never migrates preferences")
        expect(r7Prefs.migrateIfNeeded(ConnectedUsage(limits: [], updatedAt: now), for: r7FailScope) == r7InitialFailSel,
               "R7-01 empty limits snapshot never migrates preferences")

        // Multi-account & group isolation (R11-01: single-candidate legacy x stays blocked per account).
        var acctA = r7Only5h
        acctA.accountID = "acct-A"
        var acctB = r7OnlyWeek
        acctB.accountID = "acct-B"
        let scopeA = acctA.storageScope(provider: .antigravity)
        let scopeB = acctB.storageScope(provider: .antigravity)
        r7Prefs.save(QuotaSelection(groupID: "group-id:G", metricIDs: ["x"], primaryID: "x"), for: scopeA)
        r7Prefs.save(QuotaSelection(groupID: "group-id:G", metricIDs: ["x"], primaryID: "x"), for: scopeB)
        _ = r7Prefs.migrateIfNeeded(acctA, for: scopeA)
        _ = r7Prefs.migrateIfNeeded(acctB, for: scopeB)
        expect(scopeA != scopeB
               && r7Prefs.selection(for: scopeA).metricIDs == ["x"]
               && r7Prefs.selection(for: scopeA).blockedLegacyMetricIDs == ["x"]
               && r7Prefs.selection(for: scopeB).metricIDs == ["x"]
               && r7Prefs.selection(for: scopeB).blockedLegacyMetricIDs == ["x"],
               "R7-01 (R11-01) single-candidate legacy x stays blocked and isolated per account")

        // Legacy group name with legacy metric must NOT speculatively migrate even when unique.
        let r7GroupScope = "antigravity.r7-group-name"
        r7Prefs.save(QuotaSelection(groupID: "Gemini Models", metricIDs: ["x"], primaryID: "x"), for: r7GroupScope)
        let migratedGroup = r7Prefs.migrateIfNeeded(r7Only5h, for: r7GroupScope)
        expect(migratedGroup.groupID == "Gemini Models"
               && migratedGroup.metricIDs == ["x"]
               && migratedGroup.blockedLegacyGroupIDs == ["Gemini Models"]
               && migratedGroup.blockedLegacyMetricIDs == ["x"],
               "R7-01 (R11-01) unique legacy group name + metric stay preserved and blocked instead of migrating")

        // Non-Antigravity provider (Grok) preferences remain completely untouched.
        let r7GrokScope = zero.storageScope(provider: .grok)
        let r7GrokSel = QuotaSelection(groupID: "default", metricIDs: ["credits"], primaryID: "credits")
        r7Prefs.save(r7GrokSel, for: r7GrokScope)
        expect(r7Prefs.migrateIfNeeded(zero, for: r7GrokScope) == r7GrokSel,
               "R7-01 non-Antigravity Grok preferences are unaffected by migration")

        // MARK: - R7-03 (R11-01 update): legacy window-only IDs never speculatively migrate
        let r7WinOnly = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"window":"week","remaining_fraction":0.25}]}]}}"#))
        let r7WinScope = "antigravity.r7-win-only"
        r7Prefs.save(QuotaSelection(groupID: "G", metricIDs: ["week"], primaryID: "week"), for: r7WinScope)
        let r7WinRes = r7Prefs.resolve(r7WinOnly, for: r7WinScope)
        let r7WinMigrated = r7Prefs.selection(for: r7WinScope)
        expect(r7WinRes.isEmpty
               && r7WinMigrated.groupID == "G"
               && r7WinMigrated.metricIDs == ["week"]
               && r7WinMigrated.blockedLegacyGroupIDs == ["G"]
               && r7WinMigrated.blockedLegacyMetricIDs == ["week"],
               "R7-03 (R11-01) legacy window-only week stays blocked and unmigrated even when unique")
        let r7Only5hNameless = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"window":"5h","remaining_fraction":0.6}]}]}}"#))
        let r7WinMissing = r7Prefs.resolve(r7Only5hNameless, for: r7WinScope)
        expect(r7WinMissing.isEmpty,
               "R7-03 (R11-01) blocked legacy window-only week never drifts to 5h")

        let r7NamedWeek = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"name":"quota","window":"week","remaining_fraction":0.25}]}]}}"#))
        let r7NamedScope = "antigravity.r7-named-week"
        r7Prefs.save(QuotaSelection(groupID: "G", metricIDs: ["week"], primaryID: "week"), for: r7NamedScope)
        let r7NamedRes = r7Prefs.resolve(r7NamedWeek, for: r7NamedScope)
        expect(r7NamedRes.isEmpty,
               "R7-03 (R11-01) legacy window-only ID never matches a bucket that has an explicit name")

        let r7AmbWin = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"week","window":"5h","remaining_fraction":0.8},{"window":"week","remaining_fraction":0.2}]}]}}"#))
        let r7AmbWinScope = "antigravity.r7-amb-win"
        r7Prefs.save(QuotaSelection(groupID: "G", metricIDs: ["week"], primaryID: "week"), for: r7AmbWinScope)
        let r7AmbWinRes = r7Prefs.resolve(r7AmbWin, for: r7AmbWinScope)
        expect(r7AmbWinRes.isEmpty
               && r7Prefs.selection(for: r7AmbWinScope).blockedLegacyMetricIDs == ["week"]
               && r7Prefs.selection(for: r7AmbWinScope).blockedLegacyGroupIDs == ["G"],
               "R7-03 (R11-01) ambiguous window-only vs explicit ID stays unavailable and records block")

        // MARK: - R9-01: group-level ambiguity persistence, pure-window cross-group, implicit-group & isolation
        let r9Suite = "CodexIsland.R9PrefsTests.\(UUID().uuidString)"
        guard let r9Defaults = UserDefaults(suiteName: r9Suite) else { fatalError("Cannot create R9 test defaults") }
        defer { r9Defaults.removePersistentDomain(forName: r9Suite) }
        let r9Prefs = ProviderQuotaPreferences(defaults: r9Defaults)

        // Legacy QuotaSelection JSON without new R9 optional fields must decode cleanly.
        let r9LegacyJSON = #"{"scope-r9-legacy":{"groupID":"G","metricIDs":["x"],"primaryID":"x","blockedLegacyMetricIDs":["x"]}}"#
        r9Defaults.set(Data(r9LegacyJSON.utf8), forKey: "MacIsland.providerQuotaPreferences.v1")
        let r9Decoded = ProviderQuotaPreferences(defaults: r9Defaults).selection(for: "scope-r9-legacy")
        expect(r9Decoded.blockedLegacyGroupIDs == nil && r9Decoded.blockedImplicitGroup == nil
               && r9Decoded.blockedLegacyMetricIDs == ["x"],
               "R9-01 legacy QuotaSelection JSON without R9 fields decodes cleanly")

        let r9Both = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]},{"id":"b","name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9BothRev = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]},{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r9OnlyB = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9OnlyA = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r9Neither = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"c","name":"Other","buckets":[{"id":"y","window":"5h","remaining_fraction":0.5}]}]}}"#))

        // Scenario C: two same-name groups a & b, then a disappears, b disappears, both disappear, both return.
        let r9CScope = "antigravity.r9-c"
        r9Prefs.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r9CScope)
        expect(r9Prefs.resolve(r9Both, for: r9CScope).isEmpty
               && r9Prefs.selection(for: r9CScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 cross-group ambiguity persists blockedLegacyGroupIDs")
        expect(r9Prefs.resolve(r9BothRev, for: r9CScope).isEmpty
               && r9Prefs.selection(for: r9CScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 reversed input order keeps group-level block")
        let r9Reload = ProviderQuotaPreferences(defaults: r9Defaults)
        for (stage, usage) in [
            ("only-b", r9OnlyB),
            ("only-a", r9OnlyA),
            ("both-gone", r9Neither),
            ("both-return", r9Both),
            ("only-b-again", r9OnlyB)
        ] {
            let resolved = r9Reload.resolve(usage, for: r9CScope)
            let sel = r9Reload.selection(for: r9CScope)
            expect(resolved.isEmpty && r9Reload.primary(resolved, for: r9CScope) == nil
                   && sel.groupID == "G" && sel.blockedLegacyGroupIDs == ["G"],
                   "R9-01 cross-group block stays active across \(stage)")
        }
        // Idempotence: repeated migrateIfNeeded leaves selection unchanged.
        let snapBeforeRepeat = r9Reload.selection(for: r9CScope)
        expect(r9Reload.migrateIfNeeded(r9OnlyB, for: r9CScope) == snapBeforeRepeat,
               "R9-01 repeated migration of blocked group is idempotent")

        // User explicit reselection clears group-level ambiguity.
        r9Reload.save(QuotaSelection(groupID: "group-id:a", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h"), for: r9CScope)
        let r9Reselected = r9Reload.resolve(r9Both, for: r9CScope)
        expect(r9Reload.selection(for: r9CScope).blockedLegacyGroupIDs == nil
               && r9Reselected.count == 1 && r9Reselected[0].label == "5h"
               && abs((r9Reselected[0].usedFraction ?? -1) - 0.19) < 0.0001,
               "R9-01 explicit reselection clears blockedLegacyGroupIDs and restores selected metric")

        // Once migrated to canonical group-id:a, disappearing a must never fall back to same-name b.
        let r9LostA = r9Reload.resolve(r9OnlyB, for: r9CScope)
        expect(r9LostA.isEmpty && r9Reload.selection(for: r9CScope).groupID == "group-id:a",
               "R9-01 migrated canonical group-id:a never degrades to same-name group-id:b when a disappears")
        let r9RestoredA = r9Reload.resolve(r9Both, for: r9CScope)
        expect(r9RestoredA.count == 1 && r9RestoredA[0].label == "5h"
               && abs((r9RestoredA[0].usedFraction ?? -1) - 0.19) < 0.0001,
               "R9-01 migrated canonical group-id:a recovers cleanly when a returns")

        // Cross-group ambiguity + only group a actually contains x: must NOT reverse-infer group a.
        let r9OnlyOneHasX = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]},{"id":"b","name":"G","buckets":[{"id":"y","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9NoInferScope = "antigravity.r9-no-infer"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r9NoInferScope)
        expect(r9Reload.resolve(r9OnlyOneHasX, for: r9NoInferScope).isEmpty
               && r9Reload.selection(for: r9NoInferScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 same-name groups never reverse-infer unique metric holder")

        // Same-group metric ambiguity combined with cross-group ambiguity.
        let r9BothAndDup = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81},{"id":"x","window":"week","remaining_fraction":0.5}]},{"id":"b","name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9CombinedScope = "antigravity.r9-combined"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r9CombinedScope)
        expect(r9Reload.resolve(r9BothAndDup, for: r9CombinedScope).isEmpty
               && r9Reload.selection(for: r9CombinedScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 combined metric+group ambiguity persists blockedLegacyGroupIDs")
        expect(r9Reload.resolve(r9OnlyA, for: r9CombinedScope).isEmpty
               && r9Reload.resolve(r9OnlyB, for: r9CombinedScope).isEmpty,
               "R9-01 combined ambiguity stays blocked when either group disappears")

        // Pure window-only legacy ID across two same-name groups.
        let r9PureBoth = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"window":"5h","remaining_fraction":0.81}]},{"id":"b","name":"G","buckets":[{"window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9PureOnlyB = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"window":"week","remaining_fraction":0.27}]}]}}"#))
        let r9PureScope = "antigravity.r9-pure"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["week"], primaryID: "week"), for: r9PureScope)
        expect(r9Reload.resolve(r9PureBoth, for: r9PureScope).isEmpty
               && r9Reload.selection(for: r9PureScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 pure window-only cross-group ambiguity persists block")
        expect(r9Reload.resolve(r9PureOnlyB, for: r9PureScope).isEmpty
               && r9Reload.selection(for: r9PureScope).blockedLegacyGroupIDs == ["G"],
               "R9-01 pure window-only cross-group block prevents silent bind when only b remains")

        // Implicit group (groupID == nil) with legacy metric ID and multiple candidate groups.
        let r9ImplicitScope = "antigravity.r9-implicit"
        let r9MultiGemini = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"Gemini Models","buckets":[{"id":"x","window":"5h","remaining_fraction":0.8}]},{"id":"b","name":"Gemini Models","buckets":[{"id":"x","window":"week","remaining_fraction":0.2}]}]}}"#))
        let r9SingleGeminiB = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"Gemini Models","buckets":[{"id":"x","window":"week","remaining_fraction":0.2}]}]}}"#))
        r9Reload.save(QuotaSelection(groupID: nil, metricIDs: ["x"], primaryID: "x"), for: r9ImplicitScope)
        expect(r9Reload.resolve(r9MultiGemini, for: r9ImplicitScope).isEmpty
               && r9Reload.selection(for: r9ImplicitScope).blockedImplicitGroup == true,
               "R9-01 nil groupID with legacy metric and ambiguous groups persists blockedImplicitGroup")
        expect(r9Reload.resolve(r9SingleGeminiB, for: r9ImplicitScope).isEmpty
               && r9Reload.selection(for: r9ImplicitScope).blockedImplicitGroup == true,
               "R9-01 blockedImplicitGroup prevents rebinding when only one group remains")
        r9Reload.save(QuotaSelection(groupID: "group-id:a", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h"), for: r9ImplicitScope)
        expect(r9Reload.selection(for: r9ImplicitScope).blockedImplicitGroup == nil,
               "R9-01 explicit reselection clears blockedImplicitGroup")

        // Missing group (.none) with legacy metric still records block under R11-01 so later arrival cannot speculatively bind.
        let r9NoneThenUniqueScope = "antigravity.r9-none-then-unique"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r9NoneThenUniqueScope)
        expect(r9Reload.resolve(r9Neither, for: r9NoneThenUniqueScope).isEmpty
               && r9Reload.selection(for: r9NoneThenUniqueScope).blockedLegacyGroupIDs == ["G"]
               && r9Reload.selection(for: r9NoneThenUniqueScope).blockedLegacyMetricIDs == ["x"],
               "R9-01 (R11-01) legacy G/x records block even before matching group appears")
        let r9ResolvedLater = r9Reload.resolve(r9OnlyA, for: r9NoneThenUniqueScope)
        expect(r9ResolvedLater.isEmpty
               && r9Reload.selection(for: r9NoneThenUniqueScope).groupID == "G",
               "R9-01 (R11-01) legacy G/x never speculatively migrates when unique group later appears")

        // Account & Provider isolation.
        var r9AcctOther = r9OnlyA
        r9AcctOther.accountID = "other-acct"
        let r9OtherScope = r9AcctOther.storageScope(provider: .antigravity)
        r9Reload.save(QuotaSelection(groupID: "group-id:a", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h"), for: r9OtherScope)
        let r9OtherRes = r9Reload.resolve(r9AcctOther, for: r9OtherScope)
        expect(r9OtherRes.count == 1 && r9OtherRes[0].label == "5h"
               && r9Reload.selection(for: r9OtherScope).blockedLegacyGroupIDs == nil,
               "R9-01 (R11-01) ambiguity on one account does not block canonical selection on another account")

        // MARK: - R11-01 & R11-04 targeted regression tests
        // 1. R10 P1 mixed ordinary group + official group with same display name.
        let r11Mixed = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]},{"name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r11MixedRev = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]},{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r11MixedScope = "antigravity.r11-mixed"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r11MixedScope)
        expect(r9Reload.resolve(r11Mixed, for: r11MixedScope).isEmpty
               && r9Reload.resolve(r11MixedRev, for: r11MixedScope).isEmpty
               && r9Reload.selection(for: r11MixedScope).blockedLegacyGroupIDs == ["G"]
               && r9Reload.selection(for: r11MixedScope).blockedLegacyMetricIDs == ["x"]
               && r9Reload.selection(for: r11MixedScope).groupID == "G",
               "R11-01 mixed ordinary and official groups with same name stay blocked regardless of order")
        expect(r9Reload.resolve(r9OnlyA, for: r11MixedScope).isEmpty,
               "R11-01 mixed group stays blocked when ordinary group disappears")

        // 2. R10 P1 ordinary group with canonical metric never rewrites groupID to official group-id:b.
        let r11Ordinary = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]}]}}"#))
        let r11OfficialB = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.09}]}]}}"#))
        let r11OrdScope = "antigravity.r11-ordinary"
        let r11OrdSel = QuotaSelection(groupID: "G", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h")
        r9Reload.save(r11OrdSel, for: r11OrdScope)
        let r11OrdMigrated = r9Reload.migrateIfNeeded(r11OfficialB, for: r11OrdScope)
        expect(r11OrdMigrated == r11OrdSel
               && r9Reload.resolve(r11OfficialB, for: r11OrdScope).isEmpty,
               "R11-01 ordinary group G never rewrites to official group-id:b when G disappears")
        let r11OrdRestored = r9Reload.resolve(r11Ordinary, for: r11OrdScope)
        expect(r11OrdRestored.count == 1 && abs((r11OrdRestored[0].usedFraction ?? -1) - 0.19) < 0.0001,
               "R11-01 ordinary group G recovers cleanly when original ordinary group returns")

        // 3. R11-01 single-candidate first migration & implicit Gemini preference must NOT auto-migrate.
        let r11FirstScope = "antigravity.r11-first"
        r9Reload.save(QuotaSelection(groupID: "G", metricIDs: ["x"], primaryID: "x"), for: r11FirstScope)
        expect(r9Reload.resolve(r9OnlyB, for: r11FirstScope).isEmpty
               && r9Reload.selection(for: r11FirstScope).blockedLegacyGroupIDs == ["G"],
               "R11-01 single official candidate cannot prove historical identity for legacy G/x")
        let r11ImplicitGem = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]},{"id":"b","name":"Gemini Models","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r11ImpGemScope = "antigravity.r11-implicit-gem"
        r9Reload.save(QuotaSelection(metricIDs: ["x"], primaryID: "x"), for: r11ImpGemScope)
        expect(r9Reload.resolve(r11ImplicitGem, for: r11ImpGemScope).isEmpty
               && r9Reload.selection(for: r11ImpGemScope).blockedImplicitGroup == true
               && r9Reload.selection(for: r11ImpGemScope).blockedLegacyMetricIDs == ["x"],
               "R11-01 implicit Gemini group preference never proves historical identity for legacy x")

        // 4. R11-01 reserved group prefix with legacy bare metric ID stays blocked.
        let r11Reserved = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81}]},{"name":"group-id:a","buckets":[{"id":"x","window":"week","remaining_fraction":0.27}]}]}}"#))
        let r11ResScope = "antigravity.r11-reserved"
        r9Reload.save(QuotaSelection(groupID: "group-id:a", metricIDs: ["x"], primaryID: "x"), for: r11ResScope)
        let r11ResOut = r9Reload.resolve(r11Reserved, for: r11ResScope)
        expect(r11ResOut.count == 1 && r11ResOut[0].label == "Unavailable" && r11ResOut[0].usedFraction == nil
               && r9Reload.selection(for: r11ResScope).blockedLegacyMetricIDs == ["x"],
               "R11-01 canonical group prefix with legacy bare metric x stays Unavailable and blocked")

        // 5. R11-04 index-only anonymous buckets cannot be pinned as stable long-term metrics or primary.
        let r11Anon1 = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Plain","buckets":[{"remaining_fraction":0.83},{"remaining_fraction":0.09}]}]}}"#))
        let r11Anon2 = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"name":"Plain","buckets":[{"remaining_fraction":0.09},{"remaining_fraction":0.83}]}]}}"#))
        let anonID = r11Anon1.limits[0].id
        let anonSel = QuotaSelection(groupID: "Plain", metricIDs: [anonID], primaryID: anonID)
        expect(ProviderQuotaPreferences.isUnstableAnonymousBucketID(anonID)
               && !ProviderQuotaPreferences.isUnstableAnonymousBucketID("fallback:group=Plain&desc=alpha")
               && !ProviderQuotaPreferences.isUnstableAnonymousBucketID("fallback:group=Plain&name=&window=5h")
               && !ProviderQuotaPreferences.isUnstableAnonymousBucketID("fallback:group=Plain&desc=a%26bucket-0"),
               "R11-04 identifies only index-only anonymous fallback IDs as unstable")
        let anonRes1 = ProviderQuotaPreferences.resolve(r11Anon1, selection: anonSel)
        let anonRes2 = ProviderQuotaPreferences.resolve(r11Anon2, selection: anonSel)
        expect(anonRes1.count == 1 && anonRes1[0].label == "Unavailable" && anonRes1[0].usedFraction == nil
               && anonRes2.count == 1 && anonRes2[0].label == "Unavailable" && anonRes2[0].usedFraction == nil
               && ProviderQuotaPreferences.primary(r11Anon1.limits, selection: anonSel) == nil
               && ProviderQuotaPreferences.primary(r11Anon1.limits, selection: QuotaSelection()) == nil,
               "R11-04 anonymous index-only bucket cannot drift when reordered or become primary")
        expect(ProviderQuotaPreferences.resolve(r11Anon1, selection: QuotaSelection()).count == 2,
               "R11-04 anonymous buckets remain viewable in the current unpinned response")

        // R9-03: reserved group-id: prefix fallback group never collides with official group.id.
        let r9Collision = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"Official","buckets":[{"id":"x","window":"5h","remaining_fraction":0.8}]},{"name":"group-id:a","buckets":[{"id":"x","window":"5h","remaining_fraction":0.2}]}]}}"#))
        let r9FallbackGroupID = r9Collision.limits.first { $0.groupLabel == "group-id:a" }?.groupID ?? ""
        let r9ColSel = QuotaSelection(groupID: r9FallbackGroupID, metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h")
        let r9ColRes = ProviderQuotaPreferences.resolve(r9Collision, selection: r9ColSel)
        expect(r9Collision.limits.count == 2
               && r9FallbackGroupID == "group-name:group-id%3Aa"
               && r9ColRes.count == 1 && abs((r9ColRes[0].usedFraction ?? -1) - 0.8) < 0.0001,
               "R9-03 fallback group named 'group-id:a' stays isolated in preferences")
        let r9LegacyReservedSel = QuotaSelection(groupID: "group-id:a", metricIDs: ["id-window:id=x&window=5h"], primaryID: "id-window:id=x&window=5h")
        expect(ProviderQuotaPreferences.resolve(r9OnlyB, selection: r9LegacyReservedSel).isEmpty,
               "R9-03 canonical-prefixed groupID never falls back to legacy label matching")

        // Non-Antigravity provider (Grok) remains unaffected by R9 migration/ambiguity logic.
        let r9GrokSel = QuotaSelection(groupID: "default", metricIDs: ["credits"], primaryID: "credits")
        r9Reload.save(r9GrokSel, for: zero.storageScope(provider: .grok))
        expect(r9Reload.migrateIfNeeded(zero, for: zero.storageScope(provider: .grok)) == r9GrokSel
               && r9Reload.selection(for: zero.storageScope(provider: .grok)).blockedLegacyGroupIDs == nil,
               "R9-01 Grok preferences remain completely unaffected")

        // MARK: - R13-01 (F1): strict group + metric identity matching for pinned selections
        let f1AOnly = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81},{"id":"w","window":"week","remaining_fraction":0.4}]}]}}"#))
        let f1BOnly = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.09},{"id":"w","window":"week","remaining_fraction":0.4}]}]}}"#))
        let f1BA = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"b","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.09},{"id":"w","window":"week","remaining_fraction":0.4}]},{"id":"a","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.81},{"id":"w","window":"week","remaining_fraction":0.4}]}]}}"#))
        let f1AMetricMissing = try AntigravityConnection.parse(data(#"{"status":"SUCCESS","usage_data":{"groups":[{"id":"a","name":"G","buckets":[{"id":"w","window":"week","remaining_fraction":0.4}]},{"id":"b","name":"G","buckets":[{"id":"x","window":"5h","remaining_fraction":0.09},{"id":"w","window":"week","remaining_fraction":0.4}]}]}}"#))
        let f1CanonicalIDs = f1AOnly.limits.map(\.id)
        let f1XID = "id-window:id=x&window=5h"

        let f1Suite = "CodexIsland.R13F1Tests.\(UUID().uuidString)"
        guard let f1Defaults = UserDefaults(suiteName: f1Suite) else { fatalError("Cannot create R13 F1 defaults") }
        defer { f1Defaults.removePersistentDomain(forName: f1Suite) }
        let f1Prefs = ProviderQuotaPreferences(defaults: f1Defaults)

        // 1. Canonical metricIDs + primaryID with nil groupID must never bind across groups (before or after migrate).
        let f1ImplicitBothScope = "antigravity.r13-f1-both"
        let f1ImplicitBothSel = QuotaSelection(metricIDs: f1CanonicalIDs, primaryID: f1XID)
        f1Prefs.save(f1ImplicitBothSel, for: f1ImplicitBothScope)
        expect(ProviderQuotaPreferences.resolve(f1AOnly, selection: f1ImplicitBothSel).isEmpty
               && ProviderQuotaPreferences.resolve(f1BOnly, selection: f1ImplicitBothSel).isEmpty
               && ProviderQuotaPreferences.primary(f1BA.limits, selection: f1ImplicitBothSel) == nil,
               "R13-01 implicit group with canonical metricIDs+primaryID returns empty/nil even before migrate")
        for (label, usage) in [("[a]", f1AOnly), ("[b,a]", f1BA), ("[b]", f1BOnly), ("[a] restored", f1AOnly)] {
            let resolved = f1Prefs.resolve(usage, for: f1ImplicitBothScope)
            let primary = f1Prefs.primary(resolved, for: f1ImplicitBothScope)
            let saved = f1Prefs.selection(for: f1ImplicitBothScope)
            expect(resolved.isEmpty && primary == nil
                   && saved.blockedImplicitGroup == true
                   && saved.groupID == nil
                   && saved.metricIDs == f1CanonicalIDs
                   && saved.primaryID == f1XID,
                   "R13-01 implicit canonical list+primary stays blocked without mutating user choice on \(label)")
        }

        // 2. Canonical primaryID-only with nil groupID must also stay blocked and persist across relaunch.
        let f1ImplicitPrimaryScope = "antigravity.r13-f1-primary"
        let f1ImplicitPrimarySel = QuotaSelection(primaryID: f1XID)
        f1Prefs.save(f1ImplicitPrimarySel, for: f1ImplicitPrimaryScope)
        _ = f1Prefs.resolve(f1AOnly, for: f1ImplicitPrimaryScope)
        let f1Reloaded = ProviderQuotaPreferences(defaults: f1Defaults)
        expect(f1Reloaded.selection(for: f1ImplicitPrimaryScope).blockedImplicitGroup == true
               && f1Reloaded.selection(for: f1ImplicitPrimaryScope).primaryID == f1XID
               && f1Reloaded.resolve(f1BOnly, for: f1ImplicitPrimaryScope).isEmpty
               && f1Reloaded.resolve(f1BA, for: f1ImplicitPrimaryScope).isEmpty
               && f1Reloaded.primary(f1BOnly.limits, for: f1ImplicitPrimaryScope) == nil,
               "R13-01 implicit primary-only selection stays blocked across relaunch and group disappearance")

        // 3. Explicit group-id:a + canonical metric stays pinned to a, Unavailable when a disappears, restored when a returns.
        let f1ExplicitScope = "antigravity.r13-f1-explicit"
        let f1ExplicitSel = QuotaSelection(groupID: "group-id:a", metricIDs: f1CanonicalIDs, primaryID: f1XID)
        f1Reloaded.save(f1ExplicitSel, for: f1ExplicitScope)
        let f1ResA = f1Reloaded.resolve(f1AOnly, for: f1ExplicitScope)
        let f1ResBA = f1Reloaded.resolve(f1BA, for: f1ExplicitScope)
        let f1ResB = f1Reloaded.resolve(f1BOnly, for: f1ExplicitScope)
        let f1ResBack = f1Reloaded.resolve(f1AOnly, for: f1ExplicitScope)
        expect(abs((f1Reloaded.primary(f1ResA, for: f1ExplicitScope)?.usedFraction ?? -1) - 0.19) < 0.0001
               && abs((f1Reloaded.primary(f1ResBA, for: f1ExplicitScope)?.usedFraction ?? -1) - 0.19) < 0.0001
               && f1ResB.isEmpty && f1Reloaded.primary(f1ResB, for: f1ExplicitScope) == nil
               && f1Reloaded.selection(for: f1ExplicitScope) == f1ExplicitSel
               && abs((f1Reloaded.primary(f1ResBack, for: f1ExplicitScope)?.usedFraction ?? -1) - 0.19) < 0.0001,
               "R13-01 explicit group+metric stays pinned to a, Unavailable when a absent, recovers on return")

        // 4. Group a present but metric x missing must stay Unavailable and never borrow x from b.
        let f1ResAMiss = f1Reloaded.resolve(f1AMetricMissing, for: f1ExplicitScope)
        let f1PriAMiss = f1Reloaded.primary(f1ResAMiss, for: f1ExplicitScope)
        expect(f1ResAMiss.first?.id == f1XID && f1ResAMiss.first?.label == "Unavailable"
               && f1ResAMiss.first?.usedFraction == nil
               && f1PriAMiss?.groupID == "group-id:a" && f1PriAMiss?.usedFraction == nil,
               "R13-01 present group with missing metric returns Unavailable without borrowing sibling group")

        // 5. Direct primary() call across multi-group limits strictly filters by groupID.
        expect(ProviderQuotaPreferences.primary(f1BA.limits, selection: f1ExplicitSel)?.groupID == "group-id:a"
               && abs((ProviderQuotaPreferences.primary(f1BA.limits, selection: f1ExplicitSel)?.usedFraction ?? -1) - 0.19) < 0.0001
               && ProviderQuotaPreferences.primary(f1BOnly.limits, selection: f1ExplicitSel) == nil
               && ProviderQuotaPreferences.primary(f1BA.limits, selection: QuotaSelection(groupID: "group-id:a"))?.groupID == "group-id:a",
               "R13-01 direct primary() strictly respects groupID and never borrows across groups")

        // 6. Explicit user reselection clears blockedImplicitGroup and binds new explicit identity.
        f1Reloaded.save(f1ExplicitSel, for: f1ImplicitBothScope)
        expect(f1Reloaded.selection(for: f1ImplicitBothScope).blockedImplicitGroup == nil
               && abs((f1Reloaded.primary(f1Reloaded.resolve(f1BA, for: f1ImplicitBothScope), for: f1ImplicitBothScope)?.usedFraction ?? -1) - 0.19) < 0.0001,
               "R13-01 explicit reselection with groupID clears implicit block and binds cleanly")

        // 7. Unpinned default selection continues following standard default rules.
        let f1DefaultRes = ProviderQuotaPreferences.resolve(f1BA, selection: QuotaSelection())
        expect(f1DefaultRes.count == 2 && f1DefaultRes[0].groupID == "group-id:a"
               && abs((ProviderQuotaPreferences.primary(f1DefaultRes, selection: QuotaSelection())?.usedFraction ?? -1) - 0.19) < 0.0001,
               "R13-01 unpinned default selection keeps existing automatic group selection")

        // 8. Grok/Muse-style non-canonical implicit selection remains unaffected.
        let f1NonCanonical = ConnectedUsage(limits: [
            ConnectedLimit(id: "credits", label: "Credits", usedFraction: 0.31, resetAt: nil, groupID: "default", kind: .credits)
        ], updatedAt: Date())
        let f1GrokImplicit = QuotaSelection(metricIDs: ["credits"], primaryID: "credits")
        expect(ProviderQuotaPreferences.resolve(f1NonCanonical, selection: f1GrokImplicit).count == 1
               && ProviderQuotaPreferences.primary(f1NonCanonical.limits, selection: f1GrokImplicit)?.usedFraction == 0.31,
               "R13-01 non-Antigravity implicit selection behavior remains unchanged")

        if failures > 0 { exit(1) }
    }
}
