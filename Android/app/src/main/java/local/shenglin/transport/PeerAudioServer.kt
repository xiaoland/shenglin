package local.shenglin.transport

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import local.shenglin.core.Crypto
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

internal enum class AudioKind(val serviceType: String, val authenticationLabel: String, val label: String) {
    MICROPHONE("_shenglin-mic._tcp.", "microphone", "麦克风"),
    SPEAKER("_shenglin-spk._tcp.", "speaker", "扬声器"),
}

internal data class AudioBinding(val peerID: String, val address: InetAddress?, val port: Int)

/** LAN is advertised only on a physical address. A direct listener needs its own explicit grant. */
internal fun AudioKind.bindings(address: InetAddress?, peers: List<AudioPeer>) = buildMap {
    for (peer in peers) {
        if (address != null) put(AudioBinding(peer.id, address, 0), peer)
        peer.directAudioPort?.let { port ->
            put(AudioBinding(peer.id, null, if (this@bindings == AudioKind.SPEAKER) port + 1 else port), peer)
        }
    }
}

internal class PeerAudioServer(
    context: Context,
    private val kind: AudioKind,
    private val reportFailure: (String) -> Unit,
    private val serve: (AudioPeer, SocketChannel) -> Unit,
) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val workers = ThreadPoolExecutor(0, 8, 30, TimeUnit.SECONDS, SynchronousQueue<Runnable>())
    private val endpoints = mutableMapOf<AudioBinding, Endpoint>()
    private val retryAfter = mutableMapOf<AudioBinding, Long>()
    private var portAddress: InetAddress? = null
    private val ports = mutableMapOf<String, Int>()

    fun update(address: InetAddress?, peers: List<AudioPeer>) {
        check(Looper.myLooper() == Looper.getMainLooper())
        if (address != null && portAddress != address) { ports.clear(); portAddress = address }
        val desired = kind.bindings(address, peers)
        endpoints.keys.filter { it !in desired }.forEach { endpoints.remove(it)?.close() }
        val now = SystemClock.elapsedRealtime()
        retryAfter.entries.removeAll { it.key !in desired || it.value <= now }
        for ((binding, peer) in desired) {
            if (binding in endpoints || binding in retryAfter) continue
            try { endpoints[binding] = Endpoint(binding, peer).also { it.start() } }
            catch (error: Exception) {
                retryAfter[binding] = SystemClock.elapsedRealtime() + 5000
                reportFailure("${kind.label}服务启动失败：${error.message}")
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
                main.post { if (!closed && info.serviceName != name) fail("${kind.label}服务名称冲突") }
            }
            override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) { main.post { registered = false; if (!closed) fail("${kind.label}发现服务失败：$code") } }
            override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
            override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) = Unit
        }
        fun start() {
            try {
                if (binding.address != null) {
                    nsd.registerService(NsdServiceInfo().apply { serviceName = name; serviceType = kind.serviceType; port = server.socket().localPort }, NsdManager.PROTOCOL_DNS_SD, registration)
                    registered = true
                }
                Thread({ accept() }, "Shenglin-${kind.authenticationLabel}-listener").start()
            } catch (error: Exception) { close(); throw error }
        }
        private fun fail(message: String) {
            close(); if (endpoints[binding] === this) endpoints.remove(binding)
            retryAfter[binding] = SystemClock.elapsedRealtime() + 5000; reportFailure(message)
        }
        private fun accept() {
            try {
                while (!closed) {
                    val channel = server.accept()
                    clients.add(channel)
                    if (closed) { channel.close(); clients.remove(channel); break }
                    try {
                        workers.execute {
                            try { serve(peer, channel) }
                            finally { clients.remove(channel); channel.close() }
                        }
                    } catch (_: RejectedExecutionException) { clients.remove(channel); channel.close() }
                }
            } catch (error: Exception) { if (!closed) main.post { if (!closed) fail("${kind.label}连接服务中断：${error.message}") } }
        }
        override fun close() {
            closed = true; server.close(); clients.forEach { it.close() }
            if (registered) { registered = false; try { nsd.unregisterService(registration) } catch (_: IllegalArgumentException) { } }
        }
    }
    override fun close() { endpoints.values.forEach { it.close() }; endpoints.clear(); workers.shutdownNow() }
}
