package local.shenglin.core

import org.junit.Assert.*
import uniffi.shenglin_core.*
import org.junit.Test

class LedgerPersistenceTest {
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
