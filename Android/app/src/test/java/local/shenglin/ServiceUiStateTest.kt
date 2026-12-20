package local.shenglin

import local.shenglin.transport.PeerTransport.Peer
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.*
import org.junit.Test

class ServiceUiStateTest {
    @Test fun connectionSummaryCountsPairedDevicesWithAnAuthenticatedLink() {
        val peer = Peer("one", "iPad", "ipad", true, true)
        val peers = listOf(
            peer,
            peer.copy(id = "two", lanConnected = false),
            peer.copy(id = "three", lanConnected = false, bleConnected = false, spaceEligible = true),
            peer.copy(id = "four", pending = true),
        )
        assertEquals(UiMessage(R.string.connection_summary, listOf(2, 3)), ServiceUiState(peers = peers).connectionSummary())
        assertEquals(UiMessage(R.string.no_paired_devices), ServiceUiState().connectionSummary())
        assertEquals(UiMessage(R.string.pending_pairing), ServiceUiState(peers = listOf(peer.copy(pending = true))).connectionSummary())
    }

    @Test fun linkChangesProduceIndependentObservableSnapshots() {
        val before = ServiceUiState(peers = listOf(Peer("peer", "iPad", "ipad", true, false)))
        val state = MutableStateFlow(before)
        state.value = before.copy(peers = listOf(before.peers.single().copy(lanConnected = false, bleConnected = true, spaceEligible = true)))
        assertNotEquals(before, state.value)
        assertTrue(before.peers.single().lanConnected)
        assertFalse(before.peers.single().bleConnected)
        assertFalse(state.value.peers.single().lanConnected)
        assertTrue(state.value.peers.single().bleConnected)
        assertTrue(state.value.peers.single().spaceEligible)
        assertFalse(before.peers.single().spaceEligible)
    }
}
