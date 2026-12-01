import SwiftUI

/// User-facing recovery for a host key that changed on purpose.
///
/// Bonk refuses a changed host key by design. Until now the only way out was to
/// edit the trust store by hand: there was no pin-deletion API and no UI. This
/// view makes forgetting explicit and visible — the next connection will learn
/// whatever key the host presents, so the description tells the user to verify
/// the new fingerprint out of band before using it.
struct HostKeySettingsView: View {
    @Environment(I18n.self) var i18n

    @State private var entries: [HostKeyTrustEntry] = []
    @State private var pending: HostKeyTrustEntry?
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section(i18n.t(.hostKeys)) {
                Text(i18n.t(.hostKeysDescription))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if entries.isEmpty {
                    Text(i18n.t(.hostKeysEmpty))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(entries) { entry in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(entry.id)
                                Text(entry.fingerprint.hash)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button(i18n.t(.hostKeysForget)) {
                                pending = entry
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .confirmationDialog(
            i18n.t(.hostKeysConfirm),
            isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { pending = nil } }
            ),
            presenting: pending
        ) { entry in
            Button(i18n.t(.hostKeysForget), role: .destructive) {
                forget(entry)
            }
        }
    }

    private func reload() {
        do {
            let store = try CanonicalHostKeyStore(
                fileURL: CanonicalHostKeyStore.defaultFileURL()
            )
            entries = try store.allTrustedHosts()
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
    }

    private func forget(_ entry: HostKeyTrustEntry) {
        do {
            let store = try CanonicalHostKeyStore(
                fileURL: CanonicalHostKeyStore.defaultFileURL()
            )
            try store.forget(host: entry.host, port: entry.port)
            // The launch-time migration is additive; clear the legacy source too
            // or the same pin comes straight back on the next launch.
            UserDefaultsLegacyHostKeySource(defaults: .standard).forget(
                host: entry.host, port: entry.port
            )
            pending = nil
            reload()
        } catch {
            errorMessage = String(describing: error)
        }
    }
}
