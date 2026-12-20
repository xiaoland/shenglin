package local.shenglin.transport

import java.net.InetAddress
import java.net.Socket
import uniffi.shenglin_core.StateSession
import uniffi.shenglin_core.LocalActivity
import uniffi.shenglin_core.spaceLease

sealed class PairingState {
    data object Idle : PairingState()
    sealed class Active(val deadline: Long) : PairingState()
    class Waiting(val code: String, deadline: Long) : Active(deadline)
    class Verifying(deadline: Long) : Active(deadline)
    sealed class Paired(val id: String) : PairingState()
    class Verified(id: String) : Paired(id)
    class Activated(id: String) : Paired(id)
    data object Cancelled : PairingState()
    data object Expired : PairingState()
    data object Failed : PairingState()

    fun at(now: Long) = if (this is Active && now >= deadline) Expired else this
    fun forget(peer: String) = if (this is Paired && id == peer) Idle else this
    fun activate(peer: String) = if (this is Verified && id == peer) Activated(id) else this
}

/** Android lifecycle edges and thin access to shared Rust space/state decisions. */
object TransportLifecycle {
    fun pendingExpired(expiresAtMillis: Long, nowMillis: Long): Boolean = expiresAtMillis <= nowMillis

    fun sameServiceEndpointOnAddresses(
        localAddresses: Collection<InetAddress>?, localPort: Int,
        discoveredAddress: InetAddress?, discoveredPort: Int,
    ): Boolean = !localAddresses.isNullOrEmpty() && discoveredAddress != null && localPort > 0 &&
        localPort == discoveredPort && discoveredAddress in localAddresses
}

internal sealed class LinkPhase(open val socket: Socket? = null) {
    data object Waiting : LinkPhase()
    data object Connecting : LinkPhase()
    class Handshake(socket: Socket) : LinkPhase(socket)
    class Online(override val socket: Socket, val session: StateSession, val wifi: Boolean) : LinkPhase(socket)
    class Draining(socket: Socket?) : LinkPhase(socket)
    data object Closed : LinkPhase()

    fun accepts(candidate: Socket) = socket === candidate && this !is Draining
}

internal data class SpaceEvidence(val predicate: Boolean, val wallMillis: Long, val lastProof: Long?) {
    fun allows(now: Long) = spaceLease(lastProof, false, now) != null

    companion object {
        fun observe(previous: SpaceEvidence?, predicate: Boolean, wallMillis: Long) =
            SpaceEvidence(predicate, wallMillis, spaceLease(previous?.lastProof, predicate, wallMillis / 1000))
    }
}

internal fun SpaceEvidence?.activity(recording: Boolean?, now: Long) =
    if (this?.allows(now) == true) LocalActivity.Monitoring(true, recording) else LocalActivity.Released
