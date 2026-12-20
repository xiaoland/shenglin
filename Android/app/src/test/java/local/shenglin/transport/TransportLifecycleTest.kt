package local.shenglin.transport

import uniffi.shenglin_core.*
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.Socket

class TransportLifecycleTest {
    @Test fun supersededConnectionCannotCompleteLate() {
        Socket().use { old ->
            assertTrue(LinkPhase.Handshake(old).accepts(old))
            assertFalse(LinkPhase.Draining(old).accepts(old))
            assertFalse(LinkPhase.Closed.accepts(old))
            Socket().use { replacement ->
                val reconnected = LinkPhase.Handshake(replacement)
                assertFalse(reconnected.accepts(old))
                assertTrue(reconnected.accepts(replacement))
            }
        }
    }

    @Test fun pendingPairExpiresAtItsOriginalDeadline() {
        val deadline = 1_000_000L
        assertFalse(pendingExpired(deadline, deadline - 1))
        assertFalse(pendingExpired(null, deadline))
        assertTrue(pendingExpired(deadline, deadline))
        assertTrue(pendingExpired(deadline, deadline + 1))
    }

    @Test fun pausingPublishesKnownClearState() {
        val key = randomBytes(32u)
        val update = localUpdate("initiator", 5u, null.activity(null, 100), 100, null, key)
        assertTrue(update.known)
        assertFalse(update.quiet)
        assertTrue(validUpdate(update, key, "initiator", 100))
    }

    @Test fun readsNeverRenewSpaceAndExpiredProofCannotReturnOnClockRollback() {
        val observed = SpaceEvidence.observe(null, true, 100_000)
        assertTrue(observed.allows(119))
        val grace = SpaceEvidence.observe(observed, false, 119_000)
        assertTrue(grace.allows(119))
        assertFalse(grace.allows(120))
        val expired = SpaceEvidence.observe(grace, false, 120_000)
        assertFalse(expired.allows(115))
        assertFalse(SpaceEvidence.observe(null, false, 101_000).allows(101))
    }

    @Test fun unknownRecordingInsideSpaceDoesNotExtendQuietLease() {
        val key = randomBytes(32u)
        val space = SpaceEvidence.observe(null, true, 100_000)
        fun update(sample: Boolean?, now: Long = 100) = localUpdate("initiator", 1u, space.activity(sample, now), now, null, key)
        assertFalse(update(null).known)
        assertFalse(update(null).quiet)
        assertTrue(update(null, 120).known)
        assertFalse(update(true, 120).quiet)
        assertTrue(update(false).known)
        assertFalse(update(false).quiet)
        assertTrue(update(true).quiet)
    }

    @Test fun wifiScopeRequiresSignedWifiOnBothAuthenticatedPathsButLanScopeDoesNot() {
        assertTrue(wifiEvidence(true, "wifi", "wifi", true))
        assertFalse(wifiEvidence(false, "wifi", "wifi", true))
        assertFalse(wifiEvidence(true, "ethernet", "wifi", true))
        assertFalse(wifiEvidence(true, "wifi", "ethernet", true))
        assertFalse(wifiEvidence(true, "wifi", "wifi", false))
        assertFalse(wifiEvidence(true, "wifi", null, false))

        assertFalse(networkScopeAllows(true, true, false))
        assertTrue(networkScopeAllows(false, true, false))
        assertTrue(spacePredicate(false, true, false))
        assertFalse(spacePredicate(true, true, false))
    }

    @Test fun selfDiscoveryUsesResolvedEndpointAndNotTheDisplayName() {
        val local = InetAddress.getByAddress(byteArrayOf(10, 0, 0, 8))
        val other = InetAddress.getByAddress(byteArrayOf(10, 0, 0, 9))
        val localV6 = InetAddress.getByAddress(byteArrayOf(0x20, 1, 0x0d, 0xb8.toByte(), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8))
        val endpoint = LocalPairEndpoint(setOf(local, localV6), 43000, 10_000)
        assertTrue(endpoint.matches(local, 43000))
        assertTrue(endpoint.matches(localV6, 43000))
        assertFalse(endpoint.matches(local, 43001))
        assertFalse(endpoint.matches(other, 43000))
        assertFalse(endpoint.matches(null, 43000))
        assertFalse(endpoint.copy(addresses = emptySet()).matches(local, 43000))
    }

    @Test fun restoresCurrentAndBothLegacyLedgerLayouts() {
        val ledger = DemandLedger()
        ledger.restoreFrom(JSONObject("""{"revisions":{"a":"18446744073709551615"}}"""), 100)
        assertEquals(mapOf("a" to ULong.MAX_VALUE), ledger.snapshot().records.mapValues { it.value.revision })
        ledger.restoreFrom(JSONObject("""{"ledger":{"b":"42","manualTakeover":true}}"""), 100)
        assertEquals(mapOf("b" to 42uL), ledger.snapshot().records.mapValues { it.value.revision })
        assertFalse(ledger.snapshot().manualTakeover)
        ledger.restoreFrom(JSONObject("""{"ledger":{"records":{"c":{"revision":"55","validUntil":110}},"manualTakeover":true}}"""), 100)
        assertEquals(mapOf("c" to 55uL), ledger.snapshot().records.mapValues { it.value.revision })
        assertTrue(ledger.snapshot().manualTakeover)
        assertEquals(0u, ledger.activeCount(110))
    }

    @Test fun pairingSnapshotSurvivesActivityRecreationWithoutInventedDeadline() {
        val waiting = PairingState.Waiting("012345", 200)
        assertSame(waiting, waiting.at(199))
        assertSame(PairingState.Expired, waiting.at(200))
        assertSame(PairingState.Expired, PairingState.Verifying(200).at(200))
        assertSame(waiting, waiting.forget("peer-a"))
    }

    @Test fun onlyTheVerifiedDeviceCanCompleteOrClearPairing() {
        val verified = PairingState.Verified("peer-a")
        assertSame(verified, verified.at(500))
        assertSame(verified, verified.expire("peer-b"))
        assertSame(PairingState.Expired, verified.expire("peer-a"))
        assertSame(verified, verified.activate("peer-b"))
        assertSame(PairingState.Idle, verified.forget("peer-a"))
        val activated = verified.activate("peer-a")
        assertTrue(activated is PairingState.Activated)
        assertSame(activated, activated.at(500))
        assertSame(activated, activated.expire("peer-a"))
        assertSame(activated, activated.forget("peer-b"))
        assertSame(PairingState.Idle, activated.forget("peer-a"))
    }
}
