import Foundation
import Testing
@testable import Bonk

@Suite("Recovery prompt planner")
struct StoreRecoveryPlannerTests {
    @Test("Nothing is offered when the list already has hosts")
    func nonEmptyListGetsNoOffer() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 3,
            autoRestoredHosts: 0,
            journal: .init(timestamp: "t", hostCount: 5),
            snapshot: .init(day: "20261218", hostCount: 5)
        )
        #expect(offer == nil)
    }

    @Test("A launch-time journal restore is announced")
    func autoRestoreIsAnnounced() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 24,
            autoRestoredHosts: 24,
            journal: .init(timestamp: "t", hostCount: 24),
            snapshot: nil
        )
        #expect(offer == .restoredFromJournal(hostCount: 24))
    }

    @Test("An empty store with hosts in the journal offers journal recovery")
    func emptyStoreOffersJournal() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 0,
            autoRestoredHosts: 0,
            journal: .init(timestamp: "t", hostCount: 24),
            snapshot: .init(day: "20261218", hostCount: 24)
        )
        #expect(offer == .restoreFromJournal(hostCount: 24))
    }

    @Test("A journal whose last state is empty suppresses the snapshot offer")
    func intentionalEmptySuppressesSnapshot() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 0,
            autoRestoredHosts: 0,
            journal: .init(timestamp: "t", hostCount: 0),
            snapshot: .init(day: "20261218", hostCount: 24)
        )
        #expect(offer == nil, "the user deleted everything; do not resurrect from an old snapshot")
    }

    @Test("With no journal at all, a populated snapshot is offered")
    func snapshotOfferedWithoutJournal() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 0,
            autoRestoredHosts: 0,
            journal: nil,
            snapshot: .init(day: "20261218", hostCount: 7)
        )
        #expect(offer == .restoreFromSnapshot(day: "20261218", hostCount: 7))
    }

    @Test("Nothing recoverable produces no prompt")
    func nothingRecoverable() {
        let offer = StoreRecoveryPlanner.offer(
            liveHostCount: 0,
            autoRestoredHosts: 0,
            journal: nil,
            snapshot: .init(day: "20261218", hostCount: 0)
        )
        #expect(offer == nil)
    }
}
