package local.shenglin

import android.app.Instrumentation
import android.content.*
import android.media.AudioAttributes
import android.media.AudioManager
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Bundle
import android.os.IBinder
import android.os.SystemClock
import local.shenglin.microphone.MicrophoneSharing
import local.shenglin.speaker.SpeakerSharing
import local.shenglin.transport.AudioKind
import local.shenglin.transport.AudioPeer
import local.shenglin.transport.PeerAudioServer
import org.json.JSONArray
import org.json.JSONObject
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import uniffi.shenglin_core.audioOpen
import uniffi.shenglin_core.audioSeal
import uniffi.shenglin_core.audioSessionKey
import uniffi.shenglin_core.authenticationMatches
import uniffi.shenglin_core.authenticationSign
import uniffi.shenglin_core.randomBytes
import uniffi.shenglin_core.serviceName
import uniffi.shenglin_core.sha256

/** 临时配对只用于本机认证客户端；保留原有关系，不保存音频或输出密钥。 */
object AudioRuntimeChecks {
    // Use an isolated preference file and the just-paired Android identity. Never request a permitted stream.
    internal fun checkSelection(test: Instrumentation, peer: AudioPeer) {
        checkListenerIsolation(test)
        val file = "input-check-" + SystemClock.elapsedRealtime()
        val context = object : ContextWrapper(test.targetContext) {
            override fun getSharedPreferences(name: String, mode: Int) = super.getSharedPreferences(file, mode)
        }
        val mic = MicrophoneSharing(context, {}, {})
        val speaker = SpeakerSharing(context) {}
        val address = InetSocketAddress("127.0.0.1", checkNotNull(peer.directAudioPort))
        val output = InetSocketAddress("127.0.0.1", address.port + 1)
        fun list() = Client(address, peer.key).use { client ->
            client.request(JSONObject().put("operation", "list"))
            val rows = client.json().getJSONArray("sources")
            (0 until rows.length()).map { rows.getJSONObject(it).getString("id") }.toSet()
        }
        try {
            test.runOnMainSync {
                mic.update(false, null, listOf(peer))
                speaker.update(false, null, listOf(peer))
            }
            checkClosed(address)
            checkClosed(output)
            test.runOnMainSync { speaker.update(true, null, listOf(peer)) }
            Client(output, peer.key, "speaker").use { it.probe() }
            Client(output, peer.key, "speaker").use { client ->
                val audio = context.getSystemService(AudioManager::class.java)
                val baseline = audio.activePlaybackConfigurations.size
                client.startPlayback()
                client.playPackets(8, silent = true)
                test.waitForIdleSync()
                check(speaker.status == context.getString(R.string.connected_waiting_audio, peer.name))
                check(audio.activePlaybackConfigurations.size == baseline)
            }
            checkClosed(address)
            test.runOnMainSync { mic.update(true, null, listOf(peer)) }
            val all = mic.inputs().keys
            check(all.isNotEmpty() && list() == all)
            if (all.size > 1) {
                val excluded = all.first()
                test.runOnMainSync { mic.select(all - excluded) }
                check(list() == all - excluded)
                Client(address, peer.key).use { client ->
                    client.request(JSONObject().put("operation", "stream").put("sourceID", excluded))
                    check(client.json().getString("error") == context.getString(R.string.mic_denied))
                }
            }
            test.runOnMainSync { mic.select(null); mic.update(false, null, listOf(peer)) }
            checkClosed(address)
            Client(output, peer.key, "speaker").use { it.probe() }
            check(!mic.capturing)
        } finally {
            test.runOnMainSync { mic.close(); speaker.close() }
            context.deleteSharedPreferences(file)
        }
    }

    @JvmStatic fun run(test: Instrumentation, result: Bundle, speaker: Boolean) {
        val context = test.targetContext
        val preferences = context.getSharedPreferences("preferences", Context.MODE_PRIVATE)
        check(!preferences.getBoolean("shareAudioInput", false) && !preferences.getBoolean("receiveAudio", false))
        check(preferences.getString("sharedInputUID", "android.builtin") == "android.builtin")
        val wasEnabled = preferences.getBoolean("enabled", false)
        preferences.edit().putBoolean("enabled", false).commit()
        val key = randomBytes(32u)
        val id = sha256(key).take(8).joinToString("") { "%02x".format(it) }
        val store = SecureStore(context)
        val saved = store.read()
        val root = saved?.let { JSONObject(String(it, Charsets.UTF_8)) } ?: JSONObject()
        val peers = root.optJSONArray("peers") ?: JSONArray().also { root.put("peers", it) }
        peers.put(JSONObject().put("id", id).put("key", Base64.getEncoder().encodeToString(key)).put("role", "responder")
            .put("name", "音频验收客户端").put("platform", "android").put("pending", false))
        store.write(root.toString().toByteArray(Charsets.UTF_8))
        var service: PeerService? = null
        val bound = CountDownLatch(1)
        val binding = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, binder: IBinder) { service = (binder as PeerService.LocalBinder).service(); bound.countDown() }
            override fun onServiceDisconnected(name: ComponentName) = Unit
        }
        var client: Client? = null
        try {
            val activity = test.startActivitySync(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            context.bindService(Intent(context, PeerService::class.java), binding, Context.BIND_AUTO_CREATE)
            check(bound.await(5, TimeUnit.SECONDS)) { "服务绑定超时" }
            if (speaker) {
                checkSpeaker(test, result, service!!, id, key)
                return
            }
            fun state() = service!!.state.value
            test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_MICROPHONE")) }
            await { state().microphoneEnabled }
            checkListenerIsolation(test)
            val direct = directAddress(service!!, id, false)
            Client(direct, key).use { mic ->
                mic.request(JSONObject().put("operation", "play"))
                check(mic.json().getString("error") == context.getString(R.string.unsupported_mic_request))
                check(!state().microphoneCapturing)
            }
            Client(direct, key).use { mic ->
                mic.probe()
                check(!state().microphoneCapturing)
            }
            Client(direct, key).use { mic ->
                mic.stream(); mic.packets(12)
                test.runOnMainSync { service!!.stopMicrophone() }
                await { !state().microphoneCapturing }
                check(runCatching { mic.packets(50) }.exceptionOrNull() is java.io.IOException)
            }
            checkClosed(direct)
            test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_MICROPHONE")) }
            result.putString("direct", "麦克风直连、无采集探测及撤销功能授权通过，继续检查局域网。")
            val nsd = context.getSystemService(NsdManager::class.java)
            val endpoint = resolve(nsd, "${serviceName(key)}-responder")
            Client(endpoint, key).use { list ->
                list.request(JSONObject().put("operation", "list"))
                val sources = list.json().getJSONArray("sources")
                val expected = state().inputs.keys.intersect(state().inputIDs ?: state().inputs.keys)
                check((0 until sources.length()).map { sources.getJSONObject(it).getString("id") }.toSet() == expected)
            }
            check(!state().microphoneCapturing) { "列出输入不能开始采集" }
            test.runOnMainSync { activity.moveTaskToBack(true) }
            SystemClock.sleep(1500)
            client = Client(endpoint, key).also { it.stream(); it.packets(50) }
            await { state().microphoneCapturing && state().recording == false }
            Client(endpoint, key).use { busy ->
                busy.request(JSONObject().put("operation", "stream").put("sourceID", "android.builtin"))
                check(busy.json().getString("error") == context.getString(R.string.mic_busy))
            }
            client.packets(10)
            client.close(); client = null
            await { !state().microphoneCapturing }
            client = Client(endpoint, key).also { it.stream(); it.packets(20) }
            test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java)) }
            await { state().enabled }
            test.runOnMainSync { service!!.pause() }
            check(state().microphoneEnabled && !state().enabled)
            client.packets(20)
            test.runOnMainSync { service!!.stopMicrophone() }
            await { !state().microphoneCapturing }
            client.close(); client = null
            test.startActivitySync(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_MICROPHONE")) }
            val restored = resolve(nsd, "${serviceName(key)}-responder")
            client = Client(restored, key).also { it.stream(); it.packets(20) }
            test.runOnMainSync { service!!.stopMicrophone() }
            await { !state().microphoneCapturing && !state().microphoneEnabled }
            result.putString("stream", "麦克风前台服务、列表不采集、后台首次/再次采集、并发占用拒绝、Float32帧、自身录音排除、暂停协同不断流、撤销/重授与停止释放通过。音频能量未作为此平台测试的断言。\n")
        } finally {
            client?.close()
            test.runOnMainSync {
                if (speaker) service?.stopSpeaker() else service?.stopMicrophone()
                service?.forget(id)
                service?.pause()
            }
            context.unbindService(binding)
            preferences.edit().putBoolean("enabled", wasEnabled).commit()
            if (service == null) {
                val clean = JSONArray()
                for (index in 0 until peers.length()) if (peers.getJSONObject(index).optString("id") != id) clean.put(peers.getJSONObject(index))
                root.put("peers", clean); store.write(root.toString().toByteArray(Charsets.UTF_8))
            }
        }
    }
    private fun checkSpeaker(test: Instrumentation, result: Bundle, service: PeerService, id: String, key: ByteArray) {
        val context = test.targetContext
        val audio = context.getSystemService(AudioManager::class.java)
        fun mediaPlayers() = audio.activePlaybackConfigurations.count { it.audioAttributes.usage == AudioAttributes.USAGE_MEDIA }
        val baseline = mediaPlayers()
        test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_SPEAKER")) }
        await { service.state.value.speakerEnabled }
        check(!service.state.value.enabled && !service.state.value.microphoneEnabled)
        val direct = directAddress(service, id, true)
        Client(direct, key, "speaker").use {
            it.request(JSONObject().put("operation", "list"))
            check(it.json().getString("error") == context.getString(R.string.unsupported_speaker_request))
            check(mediaPlayers() == baseline)
        }
        Client(direct, key, "speaker").use { it.probe() }
        check(mediaPlayers() == baseline)
        Client(direct, key, "speaker").use { client ->
            client.startPlayback()
            client.playPackets(12)
            await { mediaPlayers() > baseline }
            test.runOnMainSync { service.stopSpeaker() }
            await { mediaPlayers() == baseline }
            check(runCatching { client.playPackets(4) }.exceptionOrNull() is java.io.IOException)
        }
        checkClosed(direct)
        test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_SPEAKER")) }
        result.putString("direct", "扬声器直连、无播放探测及撤销功能授权通过，继续检查局域网。")
        val nsd = context.getSystemService(NsdManager::class.java)
        val name = "${serviceName(key)}-responder"
        var endpoint = resolve(nsd, name, "_shenglin-spk._tcp.")
        check(mediaPlayers() == baseline) { "待机时启动了播放" }
        Client(endpoint, key, "speaker").use { client ->
            client.startPlayback()
            client.playPackets(16)
            await { mediaPlayers() > baseline && service.state.value.speakerStatus == context.getString(R.string.playing_from, "音频验收客户端") }
            Client(endpoint, key, "speaker").use { busy ->
                busy.request(JSONObject().put("operation", "play"))
                check(busy.json().getString("error") == context.getString(R.string.speaker_busy))
            }
            test.runOnMainSync { service.stopSpeaker() }
            await { mediaPlayers() == baseline && !service.state.value.speakerEnabled }
            check(runCatching { client.playPackets(4) }.exceptionOrNull() is java.io.IOException)
        }
        test.runOnMainSync { context.startForegroundService(Intent(context, PeerService::class.java).setAction("START_SPEAKER")) }
        endpoint = resolve(nsd, name, "_shenglin-spk._tcp.")
        Client(endpoint, key, "speaker").use { client ->
            client.startPlayback()
            client.playPackets(8)
            test.runOnMainSync { service.stopSpeaker() }
            await { mediaPlayers() == baseline && !service.state.value.speakerEnabled }
        }
        result.putString("stream", "远程扬声器通过真实 NSD、加密立体声包、播放回执、系统媒体播放状态、并发拒绝、撤销和停止验证。\n")
    }

    private fun checkListenerIsolation(test: Instrumentation) {
        val failures = java.util.concurrent.atomic.AtomicInteger()
        ServerSocket(0).use { occupied ->
            val blocked = AudioPeer("busy", "Mac", randomBytes(32u), "responder", occupied.localPort)
            val port = ServerSocket(0).use { it.localPort }
            val other = blocked.copy(id = "other", key = randomBytes(32u), directAudioPort = port)
            val server = PeerAudioServer(test.targetContext, AudioKind.MICROPHONE, { failures.incrementAndGet() }) { _, _, _ -> }
            try {
                test.runOnMainSync {
                    server.update(null, listOf(blocked))
                    server.update(null, listOf(blocked, other))
                }
                test.waitForIdleSync()
                check(failures.get() == 1 && server.failure?.contains(blocked.name) == true) { "一个监听失败后应只延迟重试该监听" }
                Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 500) }
                val released = occupied.localPort
                occupied.close()
                await { failures.get() == 2 }
                check(server.failure == null)
                Socket().use { it.connect(InetSocketAddress("127.0.0.1", released), 500) }
            } finally { test.runOnMainSync { server.close() } }
        }
    }

    private fun directAddress(service: PeerService, id: String, speaker: Boolean): InetSocketAddress {
        val port = service.state.value.peers.single { it.id == id }.directAudioPort
        return InetSocketAddress("127.0.0.1", checkNotNull(port) + if (speaker) 1 else 0)
    }

    private fun checkClosed(endpoint: InetSocketAddress) {
        check(runCatching { Socket().use { it.connect(endpoint, 500) } }.exceptionOrNull() is java.io.IOException)
    }

    private fun await(condition: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + 7000
        while (!condition()) { check(SystemClock.elapsedRealtime() < deadline) { "状态变化超时" }; SystemClock.sleep(50) }
    }
    private fun resolve(nsd: NsdManager, name: String, type: String = "_shenglin-mic._tcp."): InetSocketAddress {
        val found = CountDownLatch(1)
        val endpoint = AtomicReference<InetSocketAddress>()
        var resolving = false
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onServiceLost(info: NsdServiceInfo) = Unit
            override fun onStartDiscoveryFailed(type: String, code: Int) { found.countDown() }
            override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
            override fun onServiceFound(info: NsdServiceInfo) {
                if (info.serviceName != name || resolving) return
                resolving = true
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(info: NsdServiceInfo, code: Int) { found.countDown() }
                    override fun onServiceResolved(info: NsdServiceInfo) { endpoint.set(InetSocketAddress(info.host, info.port)); found.countDown() }
                })
            }
        }
        nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, listener)
        try { check(found.await(15, TimeUnit.SECONDS)) { "发现音频服务超时" }; return checkNotNull(endpoint.get()) { "音频服务解析失败" } }
        finally { nsd.stopServiceDiscovery(listener) }
    }
    private class Client(endpoint: InetSocketAddress, key: ByteArray, protocol: String = "microphone") : AutoCloseable {
        private val socket = Socket().apply { soTimeout = 5000; connect(endpoint, 3000) }
        private val input = DataInputStream(socket.getInputStream())
        private val output = DataOutputStream(socket.getOutputStream())
        private val tx: ByteArray
        private val rx: ByteArray
        private var received = 0uL
        private var sent = 0uL
        init {
            fun line(): JSONObject {
                val bytes = mutableListOf<Byte>()
                while (true) { val byte = input.readByte(); if (byte == 10.toByte()) break; check(bytes.size < 1024); bytes.add(byte) }
                return JSONObject(String(bytes.toByteArray(), Charsets.UTF_8))
            }
            val hello = line()
            check(hello.getInt("version") == 1)
            val server = Base64.getDecoder().decode(hello.getString("nonce")); val client = randomBytes(32u)
            tx = audioSessionKey(key, server, client, "initiator"); rx = audioSessionKey(key, server, client, "responder")
            output.write((JSONObject().put("nonce", Base64.getEncoder().encodeToString(client)).put("proof", authenticationSign("$protocol-open|1", tx)).toString() + "\n").toByteArray())
            check(authenticationMatches(line().getString("proof"), authenticationSign("$protocol-ready|1", rx)))
        }
        fun request(value: JSONObject) = send(byteArrayOf(1) + value.toString().toByteArray(Charsets.UTF_8))
        private fun send(frame: ByteArray) {
            val encrypted = audioSeal(tx, sent++, frame)
            output.writeInt(encrypted.size)
            output.write(encrypted)
        }
        fun probe() {
            request(JSONObject().put("operation", "probe"))
            check(json().getBoolean("available"))
        }
        fun startPlayback() {
            request(JSONObject().put("operation", "play"))
            check(json().getBoolean("ready"))
        }
        fun playPackets(count: Int, silent: Boolean = false) {
            val packet = ByteBuffer.allocate(7681).order(ByteOrder.LITTLE_ENDIAN).put(2)
            repeat(960) {
                val wave = if (silent) 0f else kotlin.math.sin(2 * Math.PI * it / 96).toFloat()
                packet.putFloat(wave * 0.03f).putFloat(wave * 0.015f)
            }
            repeat(count) {
                send(packet.array())
                if (it % 4 == 3) check(next().contentEquals(byteArrayOf(3))) { "播放回执无效" }
                SystemClock.sleep(20)
            }
        }
        private fun next(): ByteArray {
            val size = input.readInt(); check(size in 17..16400)
            val bytes = ByteArray(size); input.readFully(bytes)
            return audioOpen(rx, received++, bytes)
        }
        fun json(): JSONObject { val frame = next(); check(frame[0] == 1.toByte()); return JSONObject(String(frame, 1, frame.size - 1, Charsets.UTF_8)) }
        fun stream() {
            request(JSONObject().put("operation", "stream").put("sourceID", "android.builtin"))
            val format = json()
            check(format.optInt("sampleRate") == 48000 && format.optInt("channels") == 1 && format.optInt("packetFrames") == 960 && format.optString("encoding") == "f32le") { format.toString() }
        }
        fun packets(count: Int) { repeat(count) {
            val packet = next(); check(packet.size == 3841 && packet[0] == 2.toByte()) { "音频帧无效：类型=${packet.firstOrNull()}，长度=${packet.size}" }
            val samples = ByteBuffer.wrap(packet, 1, packet.size - 1).order(ByteOrder.LITTLE_ENDIAN)
            repeat(960) { check(samples.float.isFinite()) }
        } }
        override fun close() = socket.close()
    }
}
