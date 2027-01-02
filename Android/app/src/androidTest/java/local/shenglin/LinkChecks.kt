package local.shenglin

import android.app.Instrumentation
import android.content.ContextWrapper
import android.net.nsd.NsdServiceInfo
import android.net.nsd.NsdManager
import android.os.SystemClock
import local.shenglin.transport.PairingState
import local.shenglin.transport.PeerTransport
import uniffi.shenglin_core.serviceName
import org.json.JSONObject
import java.io.File
import java.util.concurrent.FutureTask

/** Independent app identities using Android NSD, real TCP sockets and encrypted stores. */
internal fun Instrumentation.checkLinks(audioOnly: Boolean) {
    fun <T> main(action: () -> T) = FutureTask(action).apply { runOnMainSync(this) }.get()
    val root = File(targetContext.cacheDir, "links-${SystemClock.elapsedRealtime()}")
    val events = mutableListOf<String>()
    fun device(name: String): PeerTransport {
        val isolated = object : ContextWrapper(targetContext) {
            override fun getNoBackupFilesDir() = File(root, name).apply { mkdirs() }
        }
        val listener = object : PeerTransport.Listener {
            override fun onStatus(message: String, isError: Boolean) { events.add("$name $message") }
            override fun onPeersChanged() = Unit
            override fun onAudioChanged() { events.add("audio") }
            override fun onDemand(started: Boolean) = "applied"
        }
        return PeerTransport(targetContext, listener, SecureStore(isolated)).apply {
            setDeviceName(name)
            setNetworkScope("lan")
            setEnabled(!audioOnly)
            start()
        }
    }
    val suffix = SystemClock.elapsedRealtime()
    val offerName = "CheckA$suffix"
    val markerName = "CheckC$suffix"
    val a = main { device(offerName) }
    val b = main { device("CheckB") }
    val marker = main { device(markerName) }
    fun await(step: String, condition: () -> Boolean) {
        repeat(180) {
            if (main(condition)) return
            SystemClock.sleep(100)
        }
        error(main { "$step: $events ${a.diagnostics()} ${b.diagnostics()}" })
    }
    fun PeerTransport.ready() = peers().singleOrNull()?.let { it.lanConnected && it.spaceEligible && !it.pending } == true
    try {
        await("network") { listOf(a, b, marker).all { JSONObject(it.diagnostics()).getBoolean("lanNetworkAvailable") } }
        if (audioOnly) {
            // The three isolated identities share one system NSD resolver on older phones.
            // Only B needs to browse for the pairing code in this check.
            val name = "InputCheck" + SystemClock.elapsedRealtime()
            main {
                marker.stop()
                targetContext.getSystemService(NsdManager::class.java).stopServiceDiscovery(checkNotNull(a.pairDiscovery))
                a.setDeviceName(name)
                a.beginPairing()
            }
            await("discover while paused") { b.discovered().any { it.name == name } }
            main { b.pair(name, (a.pairingSnapshot() as PairingState.Waiting).code) }
            await("pairing while paused") {
                listOf(a, b).all { it.peers().singleOrNull()?.run { lanConnected && !spaceEligible && !pending } == true }
            }
            AudioRuntimeChecks.checkSelection(this, main { a.audioPeers().single() })
            return
        }
        // All three identities run in one process. Legacy NSD only accepts one
        // pending resolution per client, so let only the pairing initiator browse.
        fun stopBrowsing(device: PeerTransport) {
            targetContext.getSystemService(NsdManager::class.java).stopServiceDiscovery(checkNotNull(device.pairDiscovery))
        }
        main { stopBrowsing(a); stopBrowsing(marker) }
        val failed = main { checkNotNull(b.pairDiscovery) }
        main { failed.onStartDiscoveryFailed(PeerTransport.Service.PAIR.type, 3) }
        await("pair search restarted") { b.pairDiscovery != null && b.pairDiscovery !== failed }
        main { a.beginPairing() }
        await("discovery") { b.discovered().any { it.name == offerName } }
        // Withdraw a real, resolvable service in the same main-loop turn as its lookup.
        val browser = main { checkNotNull(b.pairDiscovery) }
        val offer = NsdServiceInfo().apply { serviceName = offerName; serviceType = PeerTransport.Service.PAIR.type }
        main { failed.onServiceLost(offer) }
        main { check(b.discovered().any { it.id == offerName }) }
        main { browser.onServiceFound(offer); browser.onServiceLost(offer) }
        await("withdrawn") { b.discovered().none { it.id == offerName } }
        // B resolves one service at a time. Seeing C means A's lookup is finished.
        main { marker.beginPairing() }
        await("next resolution") { b.discovered().any { it.id == markerName } }
        main {
            check(b.discovered().none { it.id == offerName }) { "已撤下的设备被迟到的 NSD 回调重新显示" }
            check(a.discovered().none { it.id == offerName })
            browser.onServiceFound(offer)
        }
        await("rediscovery") { b.discovered().any { it.id == offerName } }
        main { marker.cancelPairing() }
        await("unregister") { b.discovered().none { it.id == markerName } }
        main {
            val code = (a.pairingSnapshot() as PairingState.Waiting).code
            b.pair(offerName, code)
            b.cancelPairing()
            b.pair(offerName, code)
        }
        await("authentication") { a.ready() && b.ready() }
        main {
            val id = a.peers().single().id
            check(a.audioPeers().single().id == id)
            check(a.audioPeers().single().directAudioPort != null)
            check("audio" in events)
            a.setLocalRecording(true)
        }
        await("demand") { JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 1 }
        main {
            b.setSpaceMode("nearbyAndWiFi")
            check(!b.peers().single().spaceEligible && b.peers().single().lanConnected)
            check(JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 0)
            b.setSpaceMode("nearbyOrWiFi")
            check(b.ready())
        }
        await("renew after changing space") { JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 1 }
        main {
            b.setEnabled(false)
            check(!b.peers().single().spaceEligible && JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 0)
            b.setEnabled(true)
        }
        await("renew after pause") { JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 1 }
        main { a.setEnabled(false); a.stop() }
        await("drain") { !b.peers().single().lanConnected && JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 0 }
        main { a.setEnabled(true); a.start() }
        await("reconnect") { a.ready() && b.ready() }
        // Either advertiser can win a real name conflict. Deliver the OS rename
        // directly to B's live registration, then require real NSD rediscovery.
        val oldRegistration = main {
            val registration = checkNotNull(b.stateRegistration(b.peers().single().id))
            val renamed = NsdServiceInfo().apply {
                serviceName = serviceName(b.audioPeers().single().key) + " (2)"
                serviceType = PeerTransport.Service.STATE.type
            }
            registration.onServiceRegistered(renamed)
            a.stop()
            registration
        }
        await("withdraw renamed service") {
            b.stateRegistration(b.peers().single().id) == null &&
                JSONObject(b.diagnostics()).getJSONArray("peers").getJSONObject(0).getBoolean("lanNameConflict")
        }
        main { a.start() }
        await("recover exact state name") {
            a.ready() && b.ready() && b.stateRegistration(b.peers().single().id) !== oldRegistration &&
                !JSONObject(b.diagnostics()).getJSONArray("peers").getJSONObject(0).getBoolean("lanNameConflict")
        }
        await("demand after conflict") { JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 1 }
        // Restart the advertising side without waiting for its old writer to drain.
        main {
            b.stop()
            b.start()
            check(b.pairDiscovery == null && b.audioAddress() == null)
        }
        await("immediate restart") { b.pairDiscovery != null && b.ready() && a.ready() }
        // A dials B and C. The two authenticated sockets have one browsing lifetime.
        val search = main { checkNotNull(a.stateDiscovery) }
        val first = main { a.peers().single().id }
        main {
            stopBrowsing(a)
            stopBrowsing(b)
            marker.stop()
            marker.start()
            a.beginPairing()
        }
        await("second offer") { marker.discovered().any { it.name == offerName } }
        main { marker.pair(offerName, (a.pairingSnapshot() as PairingState.Waiting).code) }
        await("two distinct links") {
            marker.ready() && b.ready() && a.peers().size == 2 && a.peers().all { it.lanConnected && !it.pending } &&
                a.audioPeers().size == 2
        }
        main {
            check(a.stateDiscovery === search && b.stateDiscovery == null && marker.stateDiscovery == null)
            search.onStartDiscoveryFailed(PeerTransport.Service.STATE.type, 3)
        }
        await("state search restarted") {
            check(marker.ready() && b.ready() && a.peers().all { it.lanConnected })
            a.stateDiscovery != null && a.stateDiscovery !== search
        }
        main {
            val replacement = checkNotNull(a.stateDiscovery)
            a.forget(first)
            check(a.stateDiscovery === replacement)
        }
        await("forget one") { !b.peers().single().lanConnected && a.ready() && marker.ready() }
        main { a.forget(a.peers().single().id) }
        await("last subscriber") { a.stateDiscovery == null && a.peers().isEmpty() && !marker.peers().single().lanConnected }
    } finally {
        main { a.stop(); b.stop(); marker.stop() }
        root.deleteRecursively()
    }
}
