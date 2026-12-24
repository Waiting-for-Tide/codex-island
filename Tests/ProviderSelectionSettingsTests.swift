import SwiftUI
import Foundation

// Minimal stubs allowing Tests/ProviderSelectionSettingsTests.swift to compile the real
// Sources/Views/Settings/ProviderSelectionView.swift without pulling in unrelated UI/window modules.
enum L10n {
    static func tr(_ key: String) -> String { key }
    static func tr(_ key: String, _ arg: String) -> String { key }
}

extension Animation {
    static let openMorph: Animation = .default
}

struct ProviderMark: View {
    let provider: IslandProvider
    var body: some View { EmptyView() }
}

struct ReauthButton: View {
    let title: String
    var body: some View { EmptyView() }
}

extension IslandProvider {
    func planDisplayName(_ plan: String?) -> String? { plan }
}

@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()
    @Published var claude: AppUsage = .empty
    @Published var codex: AppUsage = .empty
}

@MainActor
final class ProviderConnectionStore: ObservableObject {
    static let shared = ProviderConnectionStore()
    @Published var loading: Set<IslandProvider> = []
    func refreshSelected() {}
    func snapshot(_ provider: IslandProvider) -> ConnectedUsage { ConnectedUsage() }
    func connect(_ provider: IslandProvider) {}
    func refresh(_ provider: IslandProvider, manually: Bool) {}
}

@main
struct ProviderSelectionSettingsTests {
    @MainActor
    static func main() throws {
        var failures = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if condition() {
                print("PASS: \(message)")
            } else {
                print("FAIL: \(message)")
                failures += 1
            }
        }

        func parseGroup(_ id: String, anon: Bool = false, missingX: Bool = false) -> [String: Any] {
            var buckets: [[String: Any]] = [["id": "w", "window": "week", "remaining_fraction": 0.3]]
            if !missingX {
                buckets.append(["id": "x", "window": "5h", "remaining_fraction": id == "a" ? 0.81 : 0.09])
            }
            if anon {
                buckets.append(["remaining_fraction": 0.23])
            }
            return ["name": "G", "id": id, "buckets": buckets]
        }

        func parseUsage(_ groups: [[String: Any]]) throws -> ConnectedUsage {
            let data = try JSONSerialization.data(withJSONObject: [
                "status": "SUCCESS",
                "usage_data": ["groups": groups]
            ])
            return try AntigravityConnection.parse(data)
        }

        func applyMetric(
            prefs: ProviderQuotaPreferences,
            usage: ConnectedUsage,
            provider: IslandProvider = .antigravity,
            index: Int,
            newID: String
        ) -> Bool {
            let scope = usage.storageScope(provider: provider)
            let sel = prefs.selection(for: scope)
            let displayed = ProviderQuotaPreferences.resolve(usage, selection: sel)
            guard let next = ProviderMetricSelectionLogic.updateMetricSelection(
                selection: sel, provider: provider, usage: usage, displayed: displayed, index: index, newID: newID
            ) else {
                return false
            }
            prefs.save(next, for: scope)
            return true
        }

        func applyPrimary(
            prefs: ProviderQuotaPreferences,
            usage: ConnectedUsage,
            provider: IslandProvider = .antigravity,
            newID: String
        ) -> Bool {
            let scope = usage.storageScope(provider: provider)
            let sel = prefs.selection(for: scope)
            let displayed = ProviderQuotaPreferences.resolve(usage, selection: sel)
            guard let next = ProviderMetricSelectionLogic.updatePrimarySelection(
                selection: sel, provider: provider, displayed: displayed, newID: newID
            ) else {
                return false
            }
            prefs.save(next, for: scope)
            return true
        }

        func applyGroup(
            prefs: ProviderQuotaPreferences,
            usage: ConnectedUsage,
            provider: IslandProvider = .antigravity,
            groupID: String
        ) {
            let scope = usage.storageScope(provider: provider)
            prefs.save(ProviderMetricSelectionLogic.updateGroupSelection(groupID: groupID), for: scope)
        }

        func approx(_ lhs: Double?, _ rhs: Double) -> Bool {
            guard let lhs else { return false }
            return abs(lhs - rhs) < 0.0001
        }

        let suite = "CodexIsland.ProviderSelectionSettingsTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = ProviderQuotaPreferences(defaults: defaults)
        let a = parseGroup("a")
        let b = parseGroup("b")
        let one = try parseUsage([a])
        let two = try parseUsage([a, b])
        let twoRev = try parseUsage([b, a])
        let bOnly = try parseUsage([b])
        let bMissingX = try parseUsage([a, parseGroup("b", missingX: true)])
        let agScope = one.storageScope(provider: .antigravity)
        let xID = one.limits.first { $0.label == "5h" }!.id
        let wID = one.limits.first { $0.label == "week" }!.id

        // S1: Single group swap without touching group picker saves explicit groupID and works immediately + after relaunch.
        prefs.save(QuotaSelection(), for: agScope)
        expect(applyMetric(prefs: prefs, usage: one, index: 0, newID: wID),
               "S1 single-group metric swap saves")
        let singleSwapSel = prefs.selection(for: agScope)
        let singleSwapView = prefs.resolve(one, for: agScope)
        expect(singleSwapSel.groupID == "group-id:a"
               && singleSwapSel.metricIDs == [wID, xID]
               && singleSwapSel.blockedImplicitGroup == nil
               && singleSwapView.map(\.label) == ["week", "5h"]
               && approx(prefs.primary(singleSwapView, for: agScope)?.usedFraction, 0.7),
               "S1 single-group metric swap persists groupID and resolves immediately")
        let relaunch1 = ProviderQuotaPreferences(defaults: defaults)
        expect(relaunch1.selection(for: agScope) == singleSwapSel
               && relaunch1.resolve(one, for: agScope).map(\.label) == ["week", "5h"]
               && relaunch1.resolve(bOnly, for: agScope).isEmpty,
               "S1 single-group metric swap survives relaunch and stays unavailable when group a disappears")

        // S1: Single group primary-only without touching group picker.
        prefs.save(QuotaSelection(), for: agScope)
        expect(applyPrimary(prefs: prefs, usage: one, newID: wID),
               "S1 single-group primary selection saves")
        let singlePriSel = prefs.selection(for: agScope)
        expect(singlePriSel.groupID == "group-id:a"
               && singlePriSel.metricIDs == nil
               && singlePriSel.primaryID == wID
               && approx(prefs.primary(prefs.resolve(one, for: agScope), for: agScope)?.usedFraction, 0.7)
               && prefs.resolve(bOnly, for: agScope).isEmpty,
               "S1 single-group primary selection persists groupID and does not cross-bind to b")

        // S1: Multi-group without switching group first (primary-only and swap).
        prefs.save(QuotaSelection(), for: agScope)
        expect(applyPrimary(prefs: prefs, usage: two, newID: wID),
               "S1 multi-group primary selection saves without prior group switch")
        let multiPriSel = prefs.selection(for: agScope)
        let relaunch2 = ProviderQuotaPreferences(defaults: defaults)
        expect(multiPriSel.groupID == "group-id:a"
               && multiPriSel.primaryID == wID
               && approx(relaunch2.primary(relaunch2.resolve(twoRev, for: agScope), for: agScope)?.usedFraction, 0.7)
               && relaunch2.resolve(bOnly, for: agScope).isEmpty
               && relaunch2.primary(relaunch2.resolve(bOnly, for: agScope), for: agScope) == nil,
               "S1 multi-group primary persists across relaunch/reorder and stays unavailable when a disappears")

        prefs.save(QuotaSelection(), for: agScope)
        expect(applyMetric(prefs: prefs, usage: two, index: 0, newID: wID),
               "S1 multi-group metric swap saves without prior group switch")
        let multiSwapSel = prefs.selection(for: agScope)
        expect(multiSwapSel.groupID == "group-id:a"
               && multiSwapSel.metricIDs == [wID, xID]
               && approx(prefs.primary(prefs.resolve(twoRev, for: agScope), for: agScope)?.usedFraction, 0.7)
               && prefs.resolve(bOnly, for: agScope).isEmpty,
               "S1 multi-group metric swap persists groupID and rejects cross-group fallback")

        // S1: Explicit switch to B, swap, set primary x, disappear/missing/restore.
        applyGroup(prefs: prefs, usage: two, groupID: "group-id:b")
        expect(applyMetric(prefs: prefs, usage: two, index: 0, newID: wID)
               && applyPrimary(prefs: prefs, usage: two, newID: xID),
               "S1 explicit group B switch + swap + primary saves")
        let relaunch3 = ProviderQuotaPreferences(defaults: defaults)
        expect(approx(relaunch3.primary(relaunch3.resolve(twoRev, for: agScope), for: agScope)?.usedFraction, 0.91)
               && relaunch3.resolve(bMissingX, for: agScope).map(\.label) == ["week", "Unavailable"]
               && relaunch3.primary(relaunch3.resolve(bMissingX, for: agScope), for: agScope)?.usedFraction == nil
               && relaunch3.resolve(one, for: agScope).isEmpty
               && approx(relaunch3.primary(relaunch3.resolve(two, for: agScope), for: agScope)?.usedFraction, 0.91),
               "S1 group B survives relaunch, handles missing metric/group without borrowing, and restores")

        // S1: Blocked implicit selection must NOT auto-rewrite or guess a group.
        let blockedSel = QuotaSelection(metricIDs: [wID, xID], primaryID: wID, blockedImplicitGroup: true)
        relaunch3.save(blockedSel, for: agScope)
        let blockedDisplayed = ProviderQuotaPreferences.resolve(two, selection: relaunch3.selection(for: agScope))
        expect(ProviderMetricSelectionLogic.activeGroupID(selection: blockedSel, displayed: blockedDisplayed) == nil
               && !applyMetric(prefs: relaunch3, usage: two, index: 0, newID: wID)
               && !applyPrimary(prefs: relaunch3, usage: two, newID: wID)
               && relaunch3.selection(for: agScope) == blockedSel,
               "S1 blocked implicit selection never guesses groupID or auto-rewrites")

        // S1: Explicit group reselection clears ambiguity block cleanly.
        applyGroup(prefs: relaunch3, usage: two, groupID: "group-id:a")
        expect(relaunch3.selection(for: agScope).blockedImplicitGroup == nil
               && relaunch3.selection(for: agScope).groupID == "group-id:a"
               && applyPrimary(prefs: relaunch3, usage: two, newID: wID)
               && approx(relaunch3.primary(relaunch3.resolve(two, for: agScope), for: agScope)?.usedFraction, 0.7),
               "S1 explicit group reselection clears blockedImplicitGroup and saves valid selection")

        // S2: Mixed stable + anonymous group filters anonymous buckets from candidates and refuses pinning.
        let mix = try parseUsage([parseGroup("a", anon: true), b])
        let anonID = mix.limits.first { ProviderQuotaPreferences.isUnstableAnonymousBucketID($0.id) }!.id
        applyGroup(prefs: relaunch3, usage: mix, groupID: "group-id:a")
        let mixDisplayed = ProviderQuotaPreferences.resolve(mix, selection: relaunch3.selection(for: agScope))
        let mixCandidates = ProviderMetricSelectionLogic.candidates(
            usage: mix, provider: .antigravity, selection: relaunch3.selection(for: agScope), displayed: mixDisplayed)
        expect(mixCandidates.map(\.id).allSatisfy { !ProviderQuotaPreferences.isUnstableAnonymousBucketID($0) }
               && mixCandidates.count == 2
               && !applyMetric(prefs: relaunch3, usage: mix, index: 0, newID: anonID)
               && !applyPrimary(prefs: relaunch3, usage: mix, newID: anonID),
               "S2 mixed group excludes anonymous bucket from candidates and blocks metric/primary pinning")

        // S2: Unpinned group with leading anonymous bucket + 2 stable buckets never pins anonymous neighbor on edit.
        let anonFirst = ConnectedUsage(limits: [
            ConnectedLimit(id: "fallback:group=group-id%3Aa&bucket-0", label: "Anon 0", usedFraction: 0.2, resetAt: nil, groupID: "group-id:a", groupLabel: "G", kind: .other),
            ConnectedLimit(id: wID, label: "week", usedFraction: 0.7, resetAt: nil, groupID: "group-id:a", groupLabel: "G", kind: .weekly),
            ConnectedLimit(id: xID, label: "5h", usedFraction: 0.19, resetAt: nil, groupID: "group-id:a", groupLabel: "G", kind: .session)
        ], updatedAt: Date())
        relaunch3.save(QuotaSelection(), for: agScope)
        let afDisplayed = ProviderQuotaPreferences.resolve(anonFirst, selection: QuotaSelection())
        let afPrimaryCandidates = ProviderMetricSelectionLogic.primaryCandidates(provider: .antigravity, displayed: afDisplayed)
        expect(afDisplayed.count == 2
               && afPrimaryCandidates.allSatisfy { !ProviderQuotaPreferences.isUnstableAnonymousBucketID($0.id) }
               && applyMetric(prefs: relaunch3, usage: anonFirst, index: 1, newID: wID),
               "S2 editing stable metric when anonymous bucket is displayed does not fail")
        let afSaved = relaunch3.selection(for: agScope)
        expect(afSaved.groupID == "group-id:a"
               && (afSaved.metricIDs ?? []).allSatisfy { !ProviderQuotaPreferences.isUnstableAnonymousBucketID($0) }
               && afSaved.metricIDs?.contains(wID) == true,
               "S2 saved metricIDs exclude unedited anonymous neighbor and retain actual groupID")

        // S2: Pre-existing selection with pinned anonymous bucket drops it cleanly on user edit.
        let dirtySel = QuotaSelection(groupID: "group-id:a", metricIDs: [wID, anonID], primaryID: anonID)
        relaunch3.save(dirtySel, for: agScope)
        let dirtyDisplayed = ProviderQuotaPreferences.resolve(mix, selection: dirtySel)
        let dirtyPrimary = ProviderMetricSelectionLogic.primaryCandidates(provider: .antigravity, displayed: dirtyDisplayed)
        expect(dirtyPrimary.map(\.id) == [wID]
               && ProviderMetricSelectionLogic.selectedPrimaryID(selection: dirtySel, primaryCandidates: dirtyPrimary) == wID
               && applyMetric(prefs: relaunch3, usage: mix, index: 1, newID: xID)
               && relaunch3.selection(for: agScope).metricIDs == [wID, xID]
               && relaunch3.selection(for: agScope).primaryID == nil,
               "S2 pre-existing pinned anonymous bucket is cleared when user edits metrics")

        // S2: Anonymous-only group remains viewable unpinned with zero selectable candidates.
        let anonOnly = try parseUsage([["name": "G", "id": "a", "buckets": [["remaining_fraction": 0.1], ["remaining_fraction": 0.2]]]])
        relaunch3.save(QuotaSelection(), for: agScope)
        let aoDisplayed = ProviderQuotaPreferences.resolve(anonOnly, selection: QuotaSelection())
        let aoCandidates = ProviderMetricSelectionLogic.candidates(
            usage: anonOnly, provider: .antigravity, selection: QuotaSelection(), displayed: aoDisplayed)
        let aoPrimary = ProviderMetricSelectionLogic.primaryCandidates(provider: .antigravity, displayed: aoDisplayed)
        expect(aoDisplayed.count == 2
               && aoCandidates.isEmpty
               && aoPrimary.isEmpty
               && !applyMetric(prefs: relaunch3, usage: anonOnly, index: 0, newID: aoDisplayed[0].id)
               && !applyPrimary(prefs: relaunch3, usage: anonOnly, newID: aoDisplayed[1].id)
               && relaunch3.selection(for: agScope) == QuotaSelection(),
               "S2 anonymous-only group stays viewable unpinned and rejects pinning")

        // S2: Non-Antigravity providers (Grok, Muse) remain unaffected and preserve actual groupID ("default").
        for provider in [IslandProvider.grok, .muse] {
            let pUsage = ConnectedUsage(limits: [
                ConnectedLimit(id: "s", label: "S", usedFraction: 0.2, resetAt: nil, kind: .session),
                ConnectedLimit(id: "w", label: "W", usedFraction: 0.7, resetAt: nil, kind: .weekly)
            ], updatedAt: Date())
            let pScope = pUsage.storageScope(provider: provider)
            expect(applyPrimary(prefs: relaunch3, usage: pUsage, provider: provider, newID: "w"),
                   "Non-Antigravity \(provider.rawValue) primary selection saves")
            let pSel = relaunch3.selection(for: pScope)
            expect(pSel.groupID == "default"
                   && pSel.primaryID == "w"
                   && approx(relaunch3.primary(relaunch3.resolve(pUsage, for: pScope), for: pScope)?.usedFraction, 0.7),
                   "Non-Antigravity \(provider.rawValue) resolves with explicit default groupID")
        }
        // Verify non-Antigravity writes did not disturb Antigravity scope.
        expect(relaunch3.selection(for: agScope) == QuotaSelection(),
               "Provider scopes remain isolated")

        if failures > 0 { exit(1) }
    }
}
