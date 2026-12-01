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

internal data class AudioPeer(val id: String, val name: String, val key: ByteArray, val role: String)

internal enum class AudioKind(val serviceType: String, val authenticationLabel: String, val label: String) {
    MICROPHONE("_shenglin-mic._tcp.", "microphone", "麦克风"),
    SPEAKER("_shenglin-spk._tcp.", "speaker", "扬声器"),
}

/** Each endpoint represents one authorized relationship on the current physical LAN. */
internal class PeerAudioServer(
    context: Context,
    private val kind: AudioKind,
    private val reportFailure: (String) -> Unit,
    private val serve: (AudioPeer, SocketChannel) -> Unit,
) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val workers = ThreadPoolExecutor(0, 8, 30, TimeUnit.SECONDS, SynchronousQueue<Runnable>())
    private val endpoints = mutableMapOf<String, Endpoint>()
    private var address: InetAddress? = null
    private var retryAfter = 0L
    private var portAddress: InetAddress? = null
    private val ports = mutableMapOf<String, Int>()

    fun update(address: InetAddress?, peers: List<AudioPeer>) {
        check(Looper.myLooper() == Looper.getMainLooper())
        if (address != null && portAddress != address) { ports.clear(); portAddress = address }
        if (this.address != address) {
            endpoints.values.forEach { it.close() }
            endpoints.clear()
            this.address = address
            retryAfter = 0
        }
        val allowed = peers.map { it.id }.toSet()
        endpoints.keys.filter { it !in allowed }.forEach { endpoints.remove(it)?.close() }
        if (address == null || SystemClock.elapsedRealtime() < retryAfter) return
        for (peer in peers.filter { it.id !in endpoints }) {
            try { endpoints[peer.id] = Endpoint(address, peer).also { it.start() } }
            catch (error: Exception) {
                retryAfter = SystemClock.elapsedRealtime() + 5000
                reportFailure("${kind.label}服务启动失败：${error.message}")
                break
            }
        }
    }

    private inner class Endpoint(address: InetAddress, val peer: AudioPeer) : Closeable {
        private val server = ServerSocketChannel.open().apply {
            try {
                socket().reuseAddress = true
                socket().bind(InetSocketAddress(address, ports[peer.id] ?: 0), 8)
                // A stable SRV target avoids old Android mDNS treating a quick re-grant as a name conflict.
                ports[peer.id] = socket().localPort
            } catch (error: Exception) { close(); ports.remove(peer.id); throw error }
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
                nsd.registerService(NsdServiceInfo().apply { serviceName = name; serviceType = kind.serviceType; port = server.socket().localPort }, NsdManager.PROTOCOL_DNS_SD, registration)
                registered = true
                Thread({ accept() }, "Shenglin-${kind.authenticationLabel}-listener").start()
            } catch (error: Exception) { close(); throw error }
        }
        private fun fail(message: String) {
            close(); if (endpoints[peer.id] === this) endpoints.remove(peer.id)
            retryAfter = SystemClock.elapsedRealtime() + 5000; reportFailure(message)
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
