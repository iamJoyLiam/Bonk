import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct ExportHostsView: View {
    @Environment(I18n.self) var i18n
    @Environment(\.modelContext) private var modelContext
    @Query private var allHosts: [HostItem]
    @State private var includeSecrets = false
    @State private var showExporter = false
    @State private var exportData: Data?
    @State private var showImport = false
    @State private var health = HealthInfo()

    private struct HealthInfo {
        var snapshotDay: String?
        var journalTimestamp: String?
        var journalHostCount = 0
        var missingJournalHosts = 0
        var restoredHosts = 0
        var wipeDetectedAt: String?
    }

    var body: some View {
        Form {
            Section(i18n.t(.dataHealth)) {
                Text(i18n.tr(.dataHealthHosts, args: allHosts.count))
                Text(i18n.tr(.dataHealthStore, args: BonkStore.productionURL.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let day = health.snapshotDay {
                    Text(i18n.tr(.dataHealthSnapshot, args: day))
                } else {
                    Text(i18n.t(.dataHealthSnapshotNone))
                        .foregroundStyle(.secondary)
                }
                if let timestamp = health.journalTimestamp {
                    Text(i18n.tr(.dataHealthJournal, args: timestamp, health.journalHostCount))
                } else {
                    Text(i18n.t(.dataHealthJournalNone))
                        .foregroundStyle(.secondary)
                }
                if health.missingJournalHosts > 0 {
                    Button(i18n.tr(.dataHealthRestoreMissing, args: health.missingJournalHosts)) {
                        _ = BonkJournal.restoreMissing(context: modelContext)
                        refreshHealth()
                    }
                }
                if health.restoredHosts > 0 {
                    Text(i18n.tr(.dataHealthRecovered, args: health.restoredHosts))
                        .foregroundStyle(.orange)
                }
                if let wipe = health.wipeDetectedAt {
                    Text(i18n.tr(.dataHealthWipe, args: wipe))
                        .foregroundStyle(.orange)
                }
            }
            Section(i18n.t(.exportHostsTitle)) {
                Text(i18n.t(.exportHostsDesc))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(i18n.t(.exportIncludeSecrets), isOn: $includeSecrets)
                Button(i18n.t(.exportToFile)) {
                    prepareExport()
                    showExporter = true
                }
                .disabled(allHosts.isEmpty)
            }
            Section(i18n.t(.importSection)) {
                Button(i18n.t(.quickImport)) { showImport = true }
                    .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
        .fileExporter(
            isPresented: $showExporter,
            document: JSONDocument(data: exportData ?? Data()),
            contentType: .json,
            defaultFilename: "bonk-hosts-\(Date().formatted(.iso8601)).json"
        ) { _ in
            exportData = nil
        }
        .sheet(isPresented: $showImport) {
            UnifiedImportView(modelContext: modelContext)
        }
        .onChange(of: includeSecrets) { _, _ in prepareExport() }
        .onChange(of: allHosts.count) { _, _ in refreshHealth() }
        .onAppear {
            prepareExport()
            refreshHealth()
        }
    }

    private func refreshHealth() {
        let defaults = UserDefaults.standard
        let entry = BonkJournal.latestValidEntry()
        let existingIDs = Set(allHosts.map(\.id.uuidString))
        health = HealthInfo(
            snapshotDay: StoreBackupManager.latestRestorableSnapshotDay(),
            journalTimestamp: entry?.timestamp,
            journalHostCount: entry?.hosts.count ?? 0,
            missingJournalHosts: entry?.hosts.filter { !existingIDs.contains($0.id) }.count ?? 0,
            restoredHosts: defaults.integer(forKey: BonkJournal.restoredHostsKey),
            wipeDetectedAt: defaults.string(forKey: StoreHealthGuard.wipeDetectedKey)
        )
    }

    private func prepareExport() {
        let exports: [HostItemExport] = allHosts.compactMap { host in
            var credExport: CredentialExport?
            if let cred = host.credentialRef {
                if cred.type == .apiKey { return nil }
                var secret: String? = nil
                if includeSecrets {
                    if let sessionState = cred.loadSecret(), !sessionState.isEmpty { secret = sessionState }
                    else if host.authType == .password, let sessionState = host.loadPassword() { secret = sessionState }
                    else if host.authType == .privateKey, let sessionState = host.loadPrivateKey() { secret = sessionState }
                    if host.authType == .secureEnclave { secret = nil }
                }
                credExport = CredentialExport(name: cred.name, type: cred.type.rawValue, username: cred.username, secret: secret)
            } else if includeSecrets {
                var secret: String? = nil
                if host.authType == .password { secret = host.loadPassword() }
                else if host.authType == .privateKey { secret = host.loadPrivateKey() }
                if let sessionState = secret, !sessionState.isEmpty {
                    credExport = CredentialExport(name: host.name, type: host.authType.rawValue, username: host.username, secret: sessionState)
                }
            }
            return HostItemExport(name: host.name, host: host.host, port: host.port, username: host.username, authType: host.authType.rawValue, credential: credExport)
        }
        exportData = try? JSONEncoder().encode(exports)
    }
}

private struct JSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
