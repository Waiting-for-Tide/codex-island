import Foundation

struct QuotaSelection: Codable, Equatable {
    var groupID: String?
    var metricIDs: [String]?
    var primaryID: String?
    /// Legacy metric IDs already proven ambiguous. Keeping them blocked prevents
    /// silent rebinding when siblings later disappear, until the user reselects.
    var blockedLegacyMetricIDs: [String]?
    /// Legacy group IDs already proven ambiguous across multiple canonical groups.
    /// Persisting them prevents silent rebinding when a sibling group later disappears.
    var blockedLegacyGroupIDs: [String]?
    /// Set when a legacy selection pins metric IDs without a groupID and multiple
    /// candidate groups prevented proving the original group identity.
    var blockedImplicitGroup: Bool?
}

@MainActor
final class ProviderQuotaPreferences: ObservableObject {
    static let shared = ProviderQuotaPreferences()
    @Published private(set) var selections: [String: QuotaSelection]
    private let defaults: UserDefaults
    private static let key = "MacIsland.providerQuotaPreferences.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.selections = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: QuotaSelection].self, from: $0) } ?? [:]
    }

    func selection(for scope: String) -> QuotaSelection {
        selections[scope] ?? QuotaSelection()
    }

    func save(_ selection: QuotaSelection, for scope: String) {
        let normalized = Self.normalizeBlockedLegacyIDs(selection)
        selections[scope] = normalized
        if let data = try? JSONEncoder().encode(selections) { defaults.set(data, forKey: Self.key) }
    }

    @discardableResult
    func migrateIfNeeded(_ usage: ConnectedUsage, for scope: String) -> QuotaSelection {
        let current = selection(for: scope)
        let migrated = Self.migrate(usage, selection: current)
        if migrated != current {
            save(migrated, for: scope)
        }
        return migrated
    }

    func resolve(_ usage: ConnectedUsage, for scope: String) -> [ConnectedLimit] {
        let current = migrateIfNeeded(usage, for: scope)
        return Self.resolve(usage, selection: current)
    }

    func primary(_ limits: [ConnectedLimit], for scope: String) -> ConnectedLimit? {
        Self.primary(limits, selection: selection(for: scope))
    }

    static func migrate(_ usage: ConnectedUsage, selection: QuotaSelection) -> QuotaSelection {
        guard selection != QuotaSelection(),
              usage.updatedAt != nil,
              !usage.needsLogin,
              !usage.refreshFailed,
              !usage.limits.isEmpty else {
            return selection
        }
        guard containsAntigravityCanonicalIdentity(in: usage.limits) else {
            return selection
        }

        // R11-01: cancel speculative auto-migration that lacks provable identity equivalence.
        // Candidate uniqueness, matching display name, matching window, or a single metric
        // cannot prove historical identity. Preserve original legacy preferences and persist
        // ambiguity blocks until the user explicitly reselects canonical identities.
        var migrated = selection
        let legacyMetricIDs = referencedLegacyMetricIDs(in: selection)
        if !legacyMetricIDs.isEmpty {
            var blockedMetrics = Set(migrated.blockedLegacyMetricIDs ?? [])
            blockedMetrics.formUnion(legacyMetricIDs)
            migrated.blockedLegacyMetricIDs = blockedMetrics.sorted()

            if let requestedGroup = selection.groupID {
                if !isAntigravityCanonicalGroupID(requestedGroup) {
                    var blockedGroups = Set(migrated.blockedLegacyGroupIDs ?? [])
                    blockedGroups.insert(requestedGroup)
                    migrated.blockedLegacyGroupIDs = blockedGroups.sorted()
                }
            } else {
                migrated.blockedImplicitGroup = true
            }
        } else if selection.groupID == nil, hasAnyMetricReference(in: selection) {
            // R13-01 (F1): pinned canonical metrics without an explicit groupID lack provable
            // group identity and must never silently rebind across groups when one disappears.
            migrated.blockedImplicitGroup = true
        }
        return normalizeBlockedLegacyIDs(migrated)
    }

    static func resolve(_ usage: ConnectedUsage, selection: QuotaSelection) -> [ConnectedLimit] {
        let groups = Array(Set(usage.limits.map(\.groupID))).sorted()
        let preferred = preferredGroupID(in: usage.limits, groups: groups)
        let hasCanonicalAntigravity = containsAntigravityCanonicalIdentity(in: usage.limits)
        let hasLegacyMetrics = hasCanonicalAntigravity && hasLegacyMetricReference(in: selection)

        let group: String
        if let requestedGroup = selection.groupID {
            if selection.blockedLegacyGroupIDs?.contains(requestedGroup) == true {
                return []
            }
            if hasLegacyMetrics, !isAntigravityCanonicalGroupID(requestedGroup) {
                return []
            }
            guard groups.contains(requestedGroup) else {
                return []
            }
            group = requestedGroup
        } else if hasLegacyMetrics || (hasCanonicalAntigravity && hasAnyMetricReference(in: selection)) {
            return []
        } else if selection.blockedImplicitGroup == true {
            return []
        } else {
            guard let fallbackGroup = preferred ?? groups.first else { return [] }
            group = fallbackGroup
        }

        let candidates = sortedCandidates(in: usage.limits, group: group)
        guard let ids = selection.metricIDs else { return Array(candidates.prefix(2)) }
        return Array(ids.prefix(2)).map { id in
            // R11-04: index-only anonymous buckets cannot be pinned as stable long-term metrics.
            if hasCanonicalAntigravity, isUnstableAnonymousBucketID(id) {
                return ConnectedLimit(id: id, label: "Unavailable", usedFraction: nil, resetAt: nil,
                                      groupID: group, groupLabel: candidates.first?.groupLabel)
            }
            if let exact = candidates.first(where: { $0.id == id }) {
                return exact
            }
            return ConnectedLimit(id: id, label: "Unavailable", usedFraction: nil, resetAt: nil,
                                  groupID: group, groupLabel: candidates.first?.groupLabel)
        }
    }

    static func primary(_ limits: [ConnectedLimit], selection: QuotaSelection) -> ConnectedLimit? {
        if let groupID = selection.groupID,
           selection.blockedLegacyGroupIDs?.contains(groupID) == true {
            return nil
        }
        if selection.groupID == nil, selection.blockedImplicitGroup == true {
            return nil
        }
        if selection.groupID == nil,
           containsAntigravityCanonicalIdentity(in: limits),
           hasAnyMetricReference(in: selection) {
            return nil
        }
        let scopedLimits: [ConnectedLimit]
        if let groupID = selection.groupID {
            scopedLimits = limits.filter { $0.groupID == groupID }
        } else {
            scopedLimits = limits
        }
        if let id = selection.primaryID {
            // R11-04: index-only anonymous buckets never serve as a pinned primary metric.
            if isUnstableAnonymousBucketID(id) { return nil }
            return scopedLimits.first(where: { $0.id == id })
        }
        return scopedLimits.first(where: { !isUnstableAnonymousBucketID($0.id) })
    }

    /// Returns true for Antigravity fallback IDs backed solely by array index
    /// (`fallback:group=<encoded>&bucket-<index>`), which have no stable identity.
    nonisolated static func isUnstableAnonymousBucketID(_ id: String) -> Bool {
        guard id.hasPrefix("fallback:group="),
              let suffixRange = id.range(of: "&bucket-", options: .backwards) else {
            return false
        }
        let digits = id[suffixRange.upperBound...]
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    // Antigravity-only identity classification helpers.
    // Non-Antigravity providers (Grok, Muse) never emit these canonical prefixes, so their behavior is unchanged.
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

    private static func isAntigravityCanonicalGroupID(_ id: String) -> Bool {
        reservedGroupPrefixes.contains { id.hasPrefix($0) }
    }

    private static func referencedLegacyMetricIDs(in selection: QuotaSelection) -> [String] {
        var ids = Set<String>()
        for id in (selection.metricIDs ?? []) + (selection.primaryID.map { [$0] } ?? [])
        where !isAntigravityCanonicalID(id) {
            ids.insert(id)
        }
        return ids.sorted()
    }

    private static func hasAnyMetricReference(in selection: QuotaSelection) -> Bool {
        selection.primaryID != nil || !(selection.metricIDs ?? []).isEmpty
    }

    private static func hasLegacyMetricReference(in selection: QuotaSelection) -> Bool {
        let ids = (selection.metricIDs ?? []) + (selection.primaryID.map { [$0] } ?? [])
        return ids.contains { !isAntigravityCanonicalID($0) }
    }

    private static func normalizeBlockedLegacyIDs(_ selection: QuotaSelection) -> QuotaSelection {
        var copy = selection
        if let blocked = selection.blockedLegacyMetricIDs, !blocked.isEmpty {
            var referenced = Set(selection.metricIDs ?? [])
            if let primaryID = selection.primaryID { referenced.insert(primaryID) }
            let retained = Set(blocked).intersection(referenced).sorted()
            copy.blockedLegacyMetricIDs = retained.isEmpty ? nil : retained
        } else {
            copy.blockedLegacyMetricIDs = nil
        }

        if let blockedGroups = selection.blockedLegacyGroupIDs, !blockedGroups.isEmpty,
           let groupID = selection.groupID,
           !hasReservedGroupPrefix(groupID),
           blockedGroups.contains(groupID) {
            copy.blockedLegacyGroupIDs = [groupID]
        } else {
            copy.blockedLegacyGroupIDs = nil
        }

        if selection.blockedImplicitGroup == true,
           selection.groupID == nil,
           hasAnyMetricReference(in: selection) {
            copy.blockedImplicitGroup = true
        } else {
            copy.blockedImplicitGroup = nil
        }
        return copy
    }

    private static func containsAntigravityCanonicalIdentity(in limits: [ConnectedLimit]) -> Bool {
        limits.contains { isAntigravityCanonicalID($0.id) || isAntigravityCanonicalGroupID($0.groupID) }
    }

    private static func preferredGroupID(in limits: [ConnectedLimit], groups: [String]) -> String? {
        groups.first { id in
            limits.contains { $0.groupID == id && ($0.groupLabel ?? "").caseInsensitiveCompare("Gemini Models") == .orderedSame }
        } ?? groups.first { id in
            limits.contains { $0.groupID == id && ($0.groupLabel ?? "").localizedCaseInsensitiveContains("gemini") }
        }
    }

    private static func sortedCandidates(in limits: [ConnectedLimit], group: String) -> [ConnectedLimit] {
        limits.filter { $0.groupID == group }.sorted {
            if $0.kind.rank != $1.kind.rank { return $0.kind.rank < $1.kind.rank }
            return $0.id < $1.id
        }
    }

    private static func isAntigravityCanonicalID(_ id: String) -> Bool {
        id.hasPrefix("id-window:") || id.hasPrefix("fallback:group=")
    }
}
