package local.shenglin.core

import org.junit.Assert.*
import uniffi.shenglin_core.*
import org.junit.Test

class LedgerPersistenceTest {
    @Test fun partialExpiryPersistsOnceAndCannotReviveAfterClockRollback() {
        val ledger = DemandLedger()
        var saved = LedgerSnapshot(mapOf("a" to DemandRecord(1u, 110), "b" to DemandRecord(2u, 120)), true)
        ledger.loadSnapshot(saved)
        var writes = 0
        fun tick(now: Long): QuietTransition {
            val change = ledger.expire(now)
            change.persistIfChanged { writes++; saved = ledger.snapshot(); true }
            return change.transition
        }
        assertEquals(QuietTransition.Unchanged, tick(109))
        assertEquals(QuietTransition.Updated, tick(110))
        assertEquals(QuietTransition.Unchanged, tick(111))
        assertEquals(1, writes)
        assertEquals(DemandRecord(1u, null), saved.records["a"])
        ledger.restore(saved, 105)
        assertEquals(1u, ledger.activeCount(105))
        assertTrue(ledger.snapshot().manualTakeover)
        assertEquals(QuietTransition.Ended(true), tick(120))
        assertFalse(saved.manualTakeover)
        assertEquals(2, writes)
    }

    @Test fun rejectedUpdateCanStillExpireAnotherLeaseAndMustRollBackOnWriteFailure() {
        val ledger = DemandLedger()
        val before = LedgerSnapshot(mapOf("a" to DemandRecord(1u, 110), "b" to DemandRecord(2u, 120)), true)
        ledger.loadSnapshot(before)
        val key = ByteArray(32)
        val stale = signUpdate("initiator", 2u, true, true, 125, null, key)
        assertNull(ledger.acceptPersisted(stale, "b", "initiator", key, 110) { false })
        assertEquals(before, ledger.snapshot())
        val change = ledger.acceptPersisted(stale, "b", "initiator", key, 110) { true }!!
        assertFalse(change.accepted)
        assertEquals(QuietTransition.Updated, change.transition)
        assertNull(ledger.snapshot().records.getValue("a").validUntil)
    }

    @Test fun writeFailureKeepsTheDurableRevisionLeaseAndManualTakeover() {
        val ledger = DemandLedger()
        val key = ByteArray(32)
        val quiet = signUpdate("initiator", 1u, true, true, 120, null, key)
        val release = signUpdate("initiator", 2u, false, true, 120, null, key)
        assertTrue(ledger.acceptPersisted(quiet, "peer", "initiator", key, 100) { true }!!.accepted)
        ledger.takeOver(100)

        assertNull(ledger.acceptPersisted(release, "peer", "initiator", key, 100) { false })
        assertEquals(1uL, ledger.snapshot().records.getValue("peer").revision)
        assertTrue(ledger.snapshot().manualTakeover)
        assertFalse(ledger.removePeer("peer", 100) { false })
        assertEquals(1u, ledger.activeCount(100))
        assertTrue(ledger.snapshot().manualTakeover)

        assertTrue(ledger.acceptPersisted(release, "peer", "initiator", key, 100) { true }!!.accepted)
        assertTrue(ledger.removePeer("peer", 100) { true })
        assertTrue(ledger.snapshot().records.isEmpty())
        assertFalse(ledger.snapshot().manualTakeover)
    }
}
