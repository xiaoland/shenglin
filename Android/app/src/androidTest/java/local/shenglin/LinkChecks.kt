package local.shenglin

import android.app.Instrumentation
import android.content.ContextWrapper
import android.net.nsd.NsdServiceInfo
import android.os.SystemClock
import local.shenglin.transport.AudioKind
import local.shenglin.transport.PairingState
import local.shenglin.transport.PeerTransport
import org.json.JSONObject
import java.io.File
import java.util.concurrent.FutureTask

/** Independent app identities using Android NSD, real TCP sockets and encrypted stores. */
internal fun Instrumentation.checkLinks() {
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
            override fun onDemand(quiet: Boolean, manualTakeover: Boolean) = "applied"
        }
        return PeerTransport(targetContext, listener, SecureStore(isolated)).apply {
            setDeviceName(name)
            setNetworkScope("lan")
            setEnabled(true)
            start()
        }
    }
    val a = main { device("CheckA") }
    val b = main { device("CheckB") }
    val marker = main { device("CheckC") }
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
        main { a.beginPairing() }
        await("discovery") { b.discovered().any { it.name == "CheckA" } }
        // Withdraw a real, resolvable service in the same main-loop turn as its lookup.
        val browser = main { checkNotNull(b.pairDiscovery) }
        val offer = NsdServiceInfo().apply { serviceName = "CheckA"; serviceType = PeerTransport.PAIR_TYPE }
        main { browser.onServiceFound(offer); browser.onServiceLost(offer) }
        await("withdrawn") { b.discovered().none { it.id == "CheckA" } }
        // B resolves one service at a time. Seeing C means A's lookup is finished.
        main { marker.beginPairing() }
        await("next resolution") { b.discovered().any { it.id == "CheckC" } }
        main {
            check(b.discovered().none { it.id == "CheckA" }) { "已撤下的设备被迟到的 NSD 回调重新显示" }
            check(a.discovered().none { it.id == "CheckA" })
            browser.onServiceFound(offer)
        }
        await("rediscovery") { b.discovered().any { it.id == "CheckA" } }
        main { marker.cancelPairing() }
        await("unregister") { b.discovered().none { it.id == "CheckC" } }
        main {
            val code = (a.pairingSnapshot() as PairingState.Waiting).code
            b.pair("CheckA", code)
            b.cancelPairing()
            b.pair("CheckA", code)
        }
        await("authentication") { a.ready() && b.ready() }
        main {
            val id = a.peers().single().id
            events.clear()
            a.setShared(id, AudioKind.MICROPHONE, true)
            check(a.peers().single().microphoneShared)
            a.setShared(id, AudioKind.MICROPHONE, false)
            check(!a.peers().single().microphoneShared && events == listOf("audio", "audio"))
            a.setLocalRecording(true)
        }
        await("demand") { JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 1 }
        main { a.setEnabled(false); a.stop() }
        await("drain") { !b.peers().single().lanConnected && JSONObject(b.diagnostics()).getInt("activeLeaseCount") == 0 }
        main { a.setEnabled(true); a.start() }
        await("reconnect") { a.ready() && b.ready() }
        main { a.forget(a.peers().single().id) }
        await("forget") { a.peers().isEmpty() && !b.peers().single().lanConnected }
    } finally {
        main { a.stop(); b.stop(); marker.stop() }
        root.deleteRecursively()
    }
}
