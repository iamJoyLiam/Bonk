import Foundation

/// Decides whether the app should tell the user about recoverable hosts.
///
/// The prompt must be conservative: a user who intentionally deleted every
/// host must not be nagged with an old snapshot on every launch. The journal
/// is authoritative when it has an entry — if its newest snapshot holds zero
/// hosts, the empty live store is the user's own last state and no offer is
/// made. A snapshot is only offered when no journal entry exists at all
/// (first launch after upgrading from a version that had no journal).
enum StoreRecoveryPlanner {
    enum Offer: Equatable {
        /// Recovery already happened during launch; inform the user.
        case restoredFromJournal(hostCount: Int)
        /// Live store is empty while the journal has hosts; ask to restore.
        case restoreFromJournal(hostCount: Int)
        /// No journal exists, live store is empty, but a snapshot has hosts.
        case restoreFromSnapshot(day: String, hostCount: Int)
    }

    struct JournalSummary: Equatable {
        let timestamp: String
        let hostCount: Int
    }

    struct SnapshotSummary: Equatable {
        let day: String
        let hostCount: Int
    }

    static func offer(
        liveHostCount: Int,
        autoRestoredHosts: Int,
        journal: JournalSummary?,
        snapshot: SnapshotSummary?
    ) -> Offer? {
        if autoRestoredHosts > 0 {
            return .restoredFromJournal(hostCount: autoRestoredHosts)
        }
        guard liveHostCount == 0 else { return nil }
        if let journal {
            return journal.hostCount > 0 ? .restoreFromJournal(hostCount: journal.hostCount) : nil
        }
        if let snapshot, snapshot.hostCount > 0 {
            return .restoreFromSnapshot(day: snapshot.day, hostCount: snapshot.hostCount)
        }
        return nil
    }
}
