package local.shenglin.transport

import local.shenglin.R
import local.shenglin.errorText
import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import local.shenglin.core.Crypto
import org.json.JSONObject
import uniffi.shenglin_core.AudioRequest
import uniffi.shenglin_core.CoreException
import java.io.Closeable
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.channels.ServerSocketChannel
import java.nio.channels.SocketChannel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal data class AudioPeer(val id: String, val name: String, val key: ByteArray, val role: String, val directAudioPort: Int?)

internal typealias AudioKind = uniffi.shenglin_core.AudioKind
private val AudioKind.serviceType get() = if (this == AudioKind.MICROPHONE) "_shenglin-mic._tcp." else "_shenglin-spk._tcp."
internal val AudioKind.label get() = if (this == AudioKind.MICROPHONE) R.string.microphone else R.string.speaker

internal data class AudioBinding(val peerID: String, val address: InetAddress?, val port: Int)

internal fun nextAudioPort(used: Set<Int>): Int? = (42470..49150 step 2).firstOrNull { it !in used }

/** Both routes use only peers authorized for this feature. Only the physical LAN advertises. */
internal fun AudioKind.bindings(address: InetAddress?, peers: List<AudioPeer>) = buildMap {
    for (peer in peers) {
        if (address != null) put(AudioBinding(peer.id, address, 0), peer)
        peer.directAudioPort?.let { port ->
            put(AudioBinding(peer.id, null, if (this@bindings == AudioKind.SPEAKER) port + 1 else port), peer)
        }
    }
}

internal class PeerAudioServer(
    private val context: Context,
    private val kind: AudioKind,
    private val reportFailure: (String) -> Unit,
    private val serve: (AudioPeer, PeerAudioWire, AudioRequest) -> Unit,
) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val workers = ThreadPoolExecutor(0, 8, 30, TimeUnit.SECONDS, SynchronousQueue<Runnable>())
    private val endpoints = mutableMapOf<AudioBinding, Closeable>()
    private var portAddress: InetAddress? = null
    private val ports = mutableMapOf<String, Int>()

    fun update(address: InetAddress?, peers: List<AudioPeer>) {
        check(Looper.myLooper() == Looper.getMainLooper())
        if (address != null && portAddress != address) { ports.clear(); portAddress = address }
        val desired = kind.bindings(address, peers)
        endpoints.keys.filter { it !in desired }.forEach { endpoints.remove(it)?.close() }
        for ((binding, peer) in desired) if (binding !in endpoints) listen(binding, peer)
    }

    private fun listen(binding: AudioBinding, peer: AudioPeer) {
        try { endpoints[binding] = Endpoint(binding, peer).also { it.start() } }
        catch (error: Exception) { retry(binding, peer, context.getString(R.string.audio_service_failed, context.getString(kind.label), context.errorText(error))) }
    }

    // Revocation closes this binding whether it owns a listener or a delayed retry.
    private fun retry(binding: AudioBinding, peer: AudioPeer, message: String) {
        val attempt = Runnable { listen(binding, peer) }
        endpoints[binding] = Closeable { main.removeCallbacks(attempt) }
        main.postDelayed(attempt, 5000)
        reportFailure(message)
    }

    private fun handle(peer: AudioPeer, channel: SocketChannel) {
        PeerAudioWire(channel, kind).use { wire ->
            wire.authenticate(peer.key, peer.role)
            val request = try { wire.request() } catch (_: CoreException.InvalidMessage) {
                val error = if (kind == AudioKind.MICROPHONE) R.string.unsupported_mic_request else R.string.unsupported_speaker_request
                return wire.respond(JSONObject().put("error", context.getString(error)))
            }
            try {
                if (request == AudioRequest.Probe) wire.respond(JSONObject().put("available", true))
                else serve(peer, wire, request)
            } catch (error: Exception) {
                if (wire.isOpen) wire.respond(JSONObject().put("error", context.errorText(error).take(120)))
            }
        }
    }

    private inner class Endpoint(val binding: AudioBinding, val peer: AudioPeer) : Closeable {
        private val server = ServerSocketChannel.open().apply {
            try {
                socket().reuseAddress = true
                if (binding.address == null) {
                    socket().bind(InetSocketAddress(binding.port), 8)
                } else {
                    socket().bind(InetSocketAddress(binding.address, ports[peer.id] ?: 0), 8)
                    // Keep the same SRV target across quick re-grants on older Android mDNS.
                    ports[peer.id] = socket().localPort
                }
            } catch (error: Exception) { close(); if (binding.address != null) ports.remove(peer.id); throw error }
        }
        private val clients = ConcurrentHashMap.newKeySet<SocketChannel>()
        @Volatile private var closed = false
        private var registered = false
        private val name = "${Crypto.serviceName(peer.key)}-${peer.role}"
        private val registration = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                main.post { if (!closed && info.serviceName != name) fail(context.getString(R.string.audio_name_conflict, context.getString(kind.label))) }
            }
            override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) { main.post { registered = false; if (!closed) fail(context.getString(R.string.audio_discovery_failed, context.getString(kind.label), code)) } }
            override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) = Unit
        }
        fun start() {
            try {
                if (binding.address != null) {
                    nsd.registerService(NsdServiceInfo().apply { serviceName = name; serviceType = kind.serviceType; port = server.socket().localPort }, NsdManager.PROTOCOL_DNS_SD, registration)
                    registered = true
                }
                Thread({ accept() }, "Shenglin-${kind.name.lowercase()}-listener").start()
            } catch (error: Exception) { close(); throw error }
        }
        private fun fail(message: String) {
            close()
            retry(binding, peer, message)
        }
        private fun accept() {
            try {
                while (!closed) {
                    val channel = server.accept()
                    clients.add(channel)
                    if (closed) { channel.close(); clients.remove(channel); break }
                    try {
                        workers.execute {
                            try { handle(peer, channel) }
                            catch (_: Exception) { /* 未认证、断线和慢客户端只关闭自己的连接。 */ }
                            finally { clients.remove(channel); channel.close() }
                        }
                    } catch (_: RejectedExecutionException) { clients.remove(channel); channel.close() }
                }
            } catch (error: Exception) { if (!closed) main.post { if (!closed) fail(context.getString(R.string.audio_interrupted, context.getString(kind.label), context.errorText(error))) } }
        }
        override fun close() {
            closed = true; server.close(); clients.forEach { it.close() }
            if (registered) { registered = false; try { nsd.unregisterService(registration) } catch (_: IllegalArgumentException) { } }
        }
    }
    override fun close() { endpoints.values.forEach { it.close() }; endpoints.clear(); workers.shutdownNow() }
}
