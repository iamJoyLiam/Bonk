//
//  HostListView.swift
//  Bonk
//
//  Created by Joy Liam on 2026/5/25.
//

import SwiftData
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Left sidebar: list of saved SSH hosts with connection status.
struct HostListView: View {
    @Environment(I18n.self) var i18n
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \HostItem.createdAt) private var hosts: [HostItem]
    @Query(sort: \HostGroup.sortOrder) private var hostGroups: [HostGroup]
    @Query(sort: \SSHBackendProfile.detectedAt, order: .reverse) private var backendProfiles: [SSHBackendProfile]
    @Query private var allPreferences: [UserPreferences]

    @Bindable var sessionManager: SessionManager
    let defaultPort: Int

    @State private var showAddSheet = false
    @State private var editingHost: HostItem?
    @State private var showKeychain = false
    @State private var searchText = ""
    @State private var pendingDeleteHost: HostItem?
    @State private var diagnosisHost: HostItem?
    /// Sidebar selection is a host identity, independent of tab selection.
    @State private var selectedHostID: UUID?
    /// Manual double-click tracking: the row re-renders on selection change,
    /// which tears down an in-flight TapGesture(count: 2) — the classic
    /// "first double-click only selects" bug. Counting single taps with the
    /// system double-click interval is immune: every tap is independent.
    @State private var lastTapHostID: UUID?
    @State private var lastTapTime: Date = .distantPast

    /// System double-click speed (respects the user's mouse settings).
    private var doubleClickInterval: TimeInterval {
        #if os(macOS)
        NSEvent.doubleClickInterval
        #else
        0.5
        #endif
    }

    private var filteredHosts: [HostItem] {
        if searchText.isEmpty {
            return hosts
        }
        return hosts.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
                $0.host.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var tabsByHostID: [UUID: TerminalTab] {
        // Use lastMatching to handle duplicate tabs for same host
        var result: [UUID: TerminalTab] = [:]
        for tab in sessionManager.tabs {
            result[tab.hostItem.id] = tab
        }
        return result
    }

    /// Grouped and sorted host list — computed on each body pass.
    /// For large host counts (>50), consider @State cache with .onChange invalidation.
    private var groupedHosts: [(String, [HostItem])] {
        let grouped = Dictionary(grouping: filteredHosts) { $0.groupRef?.name ?? i18n.t(.unGrouped) }
        let ungroupedName = i18n.t(.unGrouped)
        return grouped.sorted { lhs, rhs in
            if lhs.key == ungroupedName {
                return false
            }
            if rhs.key == ungroupedName {
                return true
            }
            let orderA = hostGroups.first(where: { $0.name == lhs.key })?.sortOrder ?? Int.max
            let orderB = hostGroups.first(where: { $0.name == rhs.key })?.sortOrder ?? Int.max
            return orderA < orderB
        }.map { key, hosts in
            (key, hosts.sorted { $0.sortOrder < $1.sortOrder })
        }
    }

    /// Look up HostGroup by name.
    private func groupModel(for name: String) -> HostGroup? {
        hostGroups.first(where: { $0.name == name })
    }

    /// Single-tap entry for a host row. Does NOT select or focus — native
    /// List selection owns the highlight, and onChange(selectedHostID) owns
    /// focusing. This handler only times taps: a second tap on the same host
    /// within the system double-click interval opens the connection.
    private func handleHostTap(host: HostItem) {
        let now = Date()
        if lastTapHostID == host.id, now.timeIntervalSince(lastTapTime) < doubleClickInterval {
            lastTapHostID = nil
            sessionManager.sidebarDoubleClick(host: host)
        } else {
            lastTapHostID = host.id
            lastTapTime = now
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Native List selection, Finder-style: single click selects and the
            // highlight persists (gray when the list isn't focused — that's the
            // system inactive-selection color, not a bug).
            // Single click: select + focus the existing tab if any (never opens).
            // Double click (two taps within the system interval): open or focus.
            // Tap counting is manual — TapGesture(count: 2) dies mid-gesture when
            // the row re-renders on selection change ("double-click twice" bug).
            List(selection: $selectedHostID) {
                ForEach(groupedHosts, id: \.0) { groupName, items in
                    Section {
                        ForEach(items) { host in
                            let tab = tabsByHostID[host.id]
                            hostRow(host, groupColor: groupModel(for: groupName)?.resolvedColor, tab: tab)
                                .tag(host.id)
                                .onTapGesture {
                                    handleHostTap(host: host)
                                }
                        }
                        .onDelete { indexSet in
                            if let idx = indexSet.first {
                                pendingDeleteHost = items[idx]
                            }
                        }
                    } header: {
                        groupHeader(groupName)
                    }
                }
            }
            .onChange(of: sessionManager.activeTabID) { _, newValue in
                // One-way sync: highlight follows the active terminal tab so the
                // list always shows where you are (Transmit/RoyalTS style).
                // Never the reverse — selecting here never switches tabs by itself.
                guard let newValue,
                      let tab = sessionManager.tabs.first(where: { $0.id == newValue })
                else { return }
                selectedHostID = tab.hostItem.id
            }
            .onChange(of: selectedHostID) { _, newValue in
                // Focus follows NATIVE selection change (NSTableView mousedown),
                // not the SwiftUI tap gesture: under rapid clicks the gesture can
                // be dropped while native selection still lands — driving focus
                // from here guarantees highlight and terminal never diverge.
                guard let newValue,
                      let host = hosts.first(where: { $0.id == newValue })
                else { return }
                // This handler also fires for the programmatic sync above. Name
                // the tab the user actually clicked when its host matches, so a
                // second tab for the same host cannot steal the selection.
                let preferred = sessionManager.activeTab?.hostItem.id == newValue
                    ? sessionManager.activeTabID
                    : nil
                sessionManager.sidebarSingleClick(host: host, preferredTabID: preferred)
            }

            Divider()

            // Bottom: capsule search bar
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.tertiary)
                    .font(.system(size: AppStyle.fontSmall))

                TextField(i18n.t(.search), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: AppStyle.fontBody))

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                            .font(.system(size: AppStyle.fontSmall))
                    }
                    .buttonStyle(.plain)
                }

                Divider()
                    .frame(height: AppStyle.iconXL)

                Button {
                    showKeychain = true
                } label: {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.secondary)
                        .font(.system(size: AppStyle.fontSmall))
                }
                .buttonStyle(.plain)
                .help(i18n.t(.manageCredentials))
            }
            .padding(.horizontal, AppStyle.spacingML)
            .padding(.vertical, AppStyle.spacingS)
            .background {
                Capsule()
                    .fill(.quaternary.opacity(AppStyle.opacityDisabled))
            }
            .padding(.horizontal, AppStyle.spacingL)
            .padding(.vertical, AppStyle.spacingM)
        }
        .sheet(isPresented: $showKeychain) {
            NavigationStack {
                KeychainManagerView()
                    .modelContext(modelContext)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Safety net: flush any pending change when leaving the app.
            if newPhase == .background {
                try? modelContext.save()
            }
        }
        .sheet(isPresented: $showAddSheet) {
            NavigationStack {
                AddHostSheet(defaultPort: defaultPort) { host in
                    modelContext.insert(host)
                    try? modelContext.save()
                }
            }
        }
        .sheet(item: $editingHost) { host in
            if host.isSerial == true {
                NavigationStack {
                    SerialPortEditSheet(host: host)
                        .environment(i18n)
                }
            } else {
                NavigationStack {
                    AddHostSheet(existingHost: host, defaultPort: defaultPort) { _ in
                        try? modelContext.save()
                    }
                }
            }
        }
        .alert(i18n.t(.delete), isPresented: deleteHostAlertBinding) {
            Button(i18n.t(.delete), role: .destructive) {
                if let host = pendingDeleteHost {
                    host.deleteCredentials()
                    modelContext.delete(host)
                    try? modelContext.save()
                }
                pendingDeleteHost = nil
            }
            Button(i18n.t(.cancel), role: .cancel) { pendingDeleteHost = nil }
        } message: {
            if let host = pendingDeleteHost {
                Text(i18n.tr(.deleteConfirm, args: host.name))
            }
        }
        .sheet(item: $diagnosisHost) { host in
            NavigationStack {
                Form {
                    HostConnectionDiagnosisView(host: host)
                }
                .formStyle(.grouped)
                .navigationTitle(host.name)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(i18n.t(.done)) { diagnosisHost = nil }
                    }
                }
            }
            .frame(minWidth: 520, idealWidth: 560)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: 520)
            .environment(i18n)
        }
    }

    private var deleteHostAlertBinding: Binding<Bool> {
        Binding(get: { pendingDeleteHost != nil }, set: {
            if !$0 {
                pendingDeleteHost = nil
            }
        })
    }

    // MARK: - Group Header

    @ViewBuilder
    private func groupHeader(_ groupName: String) -> some View {
        let group = groupModel(for: groupName)
        HStack(spacing: 4) {
            if let icon = group?.icon, !icon.isEmpty {
                Image(systemName: icon)
                    .font(.system(size: AppStyle.fontCaption))
                    .foregroundStyle(group?.resolvedColor ?? .secondary)
            }
            Text(groupName)
        }
    }

    // MARK: - Host Row

    @ViewBuilder
    // swiftlint:disable:next function_body_length
    private func hostRow(_ host: HostItem, groupColor: Color? = nil, tab: TerminalTab?) -> some View {
        let state = tab?.session?.connectionState ?? .disconnected

        HStack(spacing: 10) {
            // Group color indicator
            if let color = groupColor {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color)
                    .frame(width: AppStyle.indicatorMedium, height: 16)
            }

            if host.isSerial == true {
                Image(systemName: "cable.connector")
                    .font(.system(size: AppStyle.fontBody))
                    .foregroundStyle(stateColor(state))
            } else {
                statusDot(state)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(host.name)
                        .font(.system(size: AppStyle.fontRegular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    if host.isSerial != true {
                        sidebarBadges(for: host)
                    }
                }
                if host.isSerial == true {
                    Text("\(i18n.t(.serialPort)) · \(host.host)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                sessionManager.sidebarDoubleClick(host: host)
            } label: {
                Label(i18n.t(.connect), systemImage: "bolt.fill")
            }

            if tab != nil {
                Button {
                    if let id = tab?.id {
                        Task { await sessionManager.disconnectTab(id) }
                    }
                } label: {
                    Label(i18n.t(.disconnect), systemImage: "bolt.slash")
                }

                Button {
                    if let id = tab?.id {
                        Task { await sessionManager.reconnectTab(id) }
                    }
                } label: {
                    Label(i18n.t(.reconnect), systemImage: "arrow.clockwise")
                }
            }

            Divider()

            Menu {
                Button {
                    host.groupRef = nil
                    try? modelContext.save()
                } label: {
                    if host.groupRef == nil {
                        Label(i18n.t(.unGrouped), systemImage: "checkmark")
                    } else {
                        Text(i18n.t(.unGrouped))
                    }
                }
                ForEach(hostGroups) { group in
                    Button {
                        host.groupRef = group
                        try? modelContext.save()
                    } label: {
                        if host.groupRef?.id == group.id {
                            Label(group.name, systemImage: "checkmark")
                        } else {
                            Text(group.name)
                        }
                    }
                }
            } label: {
                Label(i18n.t(.moveToGroup), systemImage: "folder")
            }

            if host.isSerial != true {
                Button {
                    diagnosisHost = host
                } label: {
                    Label(i18n.t(.sshEngineDiagnosis), systemImage: "info.circle")
                }
            }

            Button {
                editingHost = host
            } label: {
                Label(i18n.t(.edit), systemImage: "pencil")
            }

            Button(role: .destructive) {
                pendingDeleteHost = host
            } label: {
                Label(i18n.t(.delete), systemImage: "trash")
            }
        }
    }

    private func statusDot(_ state: SSHConnectionState) -> some View {
        Circle()
            .fill(stateColor(state))
            .frame(width: AppStyle.statusDotMedium, height: AppStyle.statusDotMedium)
    }

    private func stateColor(_ state: SSHConnectionState) -> Color {
        switch state {
        case .connected: .green
        case .connecting, .reconnecting: .yellow
        case .disconnected: .gray
        }
    }

    // MARK: - Preferences

    private var preferences: UserPreferences {
        allPreferences.first ?? UserPreferences()
    }

    // MARK: - Backend Badge (v3.2 routing visualization)

    /// Pre-built lookup: "host|port" → newest valid profile (or stale fallback).
    /// Computed on each access — for large profile counts, consider @State cache
    /// with .onChange invalidation keyed on backendProfiles.count.
    private var profileLookup: [String: SSHBackendProfile] {
        var lookup: [String: SSHBackendProfile] = [:]
        for profile in backendProfiles {
            let dictKey = "\(profile.host)|\(profile.port)"
            // Prefer valid over invalid; keep first seen (Query already sorted newest first)
            if let existing = lookup[dictKey] {
                if !existing.isValid && profile.isValid {
                    lookup[dictKey] = profile
                }
            } else {
                lookup[dictKey] = profile
            }
        }
        return lookup
    }

    private func latestProfile(for host: HostItem) -> SSHBackendProfile? {
        profileLookup["\(host.host)|\(host.port)"]
    }

    @ViewBuilder
    private func sidebarBadges(for host: HostItem) -> some View {
        let showEngine = preferences.showEngineBadge ?? true
        let showTag = preferences.showCustomTag ?? true
        let trimmedTag = host.customTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTag = showTag && trimmedTag != nil && !(trimmedTag!.isEmpty)
        let profile: SSHBackendProfile? = showEngine ? latestProfile(for: host) : nil
        if hasTag || profile != nil {
            HStack(spacing: AppStyle.spacingXS) {
                if hasTag {
                    customTagBadge(for: host)
                }
                if let backendProfile = profile {
                    engineBadge(for: backendProfile)
                }
            }
        }
    }

    private func customTagBadge(for host: HostItem) -> some View {
        let text = host.customTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let color = host.resolvedTagColor
        return Text(text)
            .font(.system(size: AppStyle.fontTiny, weight: .medium, design: .rounded))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, AppStyle.spacingXS).padding(.vertical, AppStyle.spacingXXS)
            .background(color.opacity(AppStyle.opacityOverlaySubtle))
            .clipShape(Capsule())
            .help(text)
    }

    private func engineBadge(for profile: SSHBackendProfile) -> some View {
        let isNative = profile.backendRaw == SSHBackendType.native.rawValue
        let isExpired = !profile.isValid
        return HStack(spacing: AppStyle.spacingXS - 1) {
            Circle()
                .fill(isExpired ? Color.gray : (isNative ? Color.green : Color.orange))
                .frame(width: AppStyle.statusDotTiny, height: AppStyle.statusDotTiny)
            Text(badgeText(for: profile, isNative: isNative))
                .font(.system(size: AppStyle.fontTiny, weight: .medium, design: .monospaced))
                .foregroundStyle(isExpired ? .secondary : (isNative ? Color.green : Color.orange))
                .lineLimit(1)
        }
        .padding(.horizontal, AppStyle.spacingXS).padding(.vertical, AppStyle.spacingXXS)
        .background((isNative ? Color.green : Color.orange).opacity(isExpired ? AppStyle.opacityOverlayFaint : AppStyle.opacityOverlaySubtle))
        .clipShape(Capsule())
        .help(badgeHelp(for: profile))
    }

    @ViewBuilder
    private func inlineBackendBadge(for host: HostItem) -> some View {
        if let profile = latestProfile(for: host) {
            engineBadge(for: profile)
        }
    }

    private func badgeText(for profile: SSHBackendProfile, isNative: Bool) -> String {
        if isNative {
            return "Native"
        }
        return profile.reasonRaw == SSHBackendReason.jumpHost.rawValue ? "OpenSSH·Jump" : "OpenSSH"
    }

    private func badgeHelp(for profile: SSHBackendProfile) -> String {
        let backend = profile.backendRaw == SSHBackendType.native.rawValue ? "Native (SwiftNIO)" : i18n.t(.sbBackendCompat)
        return "\(backend) · \(profile.reasonRaw) · \(profile.isValid ? i18n.t(.sshProfileValid) : i18n.t(.sshProfileExpired))"
    }
}
