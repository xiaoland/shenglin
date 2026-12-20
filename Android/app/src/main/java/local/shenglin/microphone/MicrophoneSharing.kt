package local.shenglin.microphone

import local.shenglin.R
import local.shenglin.errorText
import local.shenglin.UiMessage
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.io.Closeable
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder
import uniffi.shenglin_core.AudioRequest
import java.util.concurrent.locks.ReentrantLock

import local.shenglin.transport.AudioKind
import local.shenglin.transport.AudioPeer
import local.shenglin.transport.PeerAudioServer
import local.shenglin.transport.PeerAudioWire

/** 配对与网络由 PeerTransport 持有；这里仅提供已授权内置输入的按需音频。 */
internal class MicrophoneSharing(
    private val context: Context,
    private val changed: () -> Unit,
    private val sessionChanged: () -> Unit,
) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val audio = context.getSystemService(AudioManager::class.java)
    private val power = context.getSystemService(PowerManager::class.java)
    private val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
    private val server = PeerAudioServer(context, AudioKind.MICROPHONE, ::report) { _, wire, request -> serve(wire, request) }
    private val captureLock = ReentrantLock()
    @Volatile var ownSession: Int? = null
        private set
    @Volatile private var message = UiMessage(R.string.sharing_off)
    val status get() = message.resolve(context)
    val capturing get() = ownSession != null

    private fun builtin() = audio.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
    fun update(enabled: Boolean, address: InetAddress?, peers: List<AudioPeer>) {
        server.update(address, if (enabled) peers else emptyList())
        if (!enabled) report(R.string.sharing_off)
        else if (address == null && peers.none { it.directAudioPort != null }) report(R.string.waiting_lan)
        else if (peers.isEmpty()) report(R.string.authorize_receiver)
        else if (!capturing && message.id in setOf(R.string.sharing_off, R.string.waiting_lan, R.string.authorize_receiver)) report(R.string.waiting_for_receiver)
    }

    private fun report(id: Int) = report(UiMessage(id))
    private fun report(reason: String) = report(UiMessage(R.string.microphone_error, listOf(reason)))
    private fun report(value: UiMessage) {
        if (message != value) { message = value; main.post(changed) }
    }

    private fun serve(wire: PeerAudioWire, request: AudioRequest) {
        if (request == AudioRequest.List) {
            val sources = JSONArray()
            if (builtin() != null) sources.put(JSONObject().put("id", "android.builtin").put("name", context.getString(R.string.builtin_mic)).put("sampleRate", 48000).put("channels", 1))
            return wire.respond(JSONObject().put("sources", sources))
        }
        require(request is AudioRequest.Stream && request.source == "android.builtin") { context.getString(R.string.mic_denied) }
        check(captureLock.tryLock()) { context.getString(R.string.mic_busy) }
        try { capture(wire) }
        catch (error: Exception) {
            if (wire.isOpen && error !is java.io.IOException) report(error.message ?: context.getString(R.string.capture_failed))
            throw error
        } finally { captureLock.unlock() }
    }

    private fun capture(wire: PeerAudioWire) {
        val input = checkNotNull(builtin()) { context.getString(R.string.mic_unavailable) }
        val min = AudioRecord.getMinBufferSize(48000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        check(min > 0) { context.getString(R.string.mono_unsupported) }
        check(context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED) { context.getString(R.string.mic_revoked) }
        val wake = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "shenglin:microphone")
        val wireless = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "shenglin:microphone")
        val recorder = AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.MIC)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(48000).setChannelMask(AudioFormat.CHANNEL_IN_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(maxOf(min, 960 * 2 * 4)).build()
        try {
            check(wire.isOpen) { context.getString(R.string.sharing_stopped) }
            check(recorder.state == AudioRecord.STATE_INITIALIZED && recorder.setPreferredDevice(input)) { context.getString(R.string.select_mic_failed) }
            ownSession = recorder.audioSessionId
            recorder.startRecording()
            main.post(sessionChanged)
            check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) { context.getString(R.string.recording_denied) }
            wake.acquire(); wireless.acquire()
            report(R.string.sharing_builtin)
            wire.respond(JSONObject().put("sampleRate", 48000).put("channels", 1).put("encoding", "f32le").put("packetFrames", 960))
            val samples = ShortArray(960)
            val packet = ByteBuffer.allocate(1 + 960 * 4).order(ByteOrder.LITTLE_ENDIAN)
            while (wire.isOpen) {
                var offset = 0
                val deadline = SystemClock.elapsedRealtime() + 2000
                while (offset < samples.size) {
                    check(wire.isOpen) { context.getString(R.string.sharing_stopped) }
                    val count = recorder.read(samples, offset, samples.size - offset, AudioRecord.READ_NON_BLOCKING)
                    check(count >= 0) { context.getString(R.string.recording_read_failed, count) }
                    if (count == 0) { check(SystemClock.elapsedRealtime() < deadline) { context.getString(R.string.no_audio) }; Thread.sleep(5) }
                    offset += count
                }
                check(recorder.routedDevice?.id == input.id) { context.getString(R.string.input_changed) }
                if (Build.VERSION.SDK_INT >= 29) check(recorder.activeRecordingConfiguration?.isClientSilenced != true) { context.getString(R.string.system_muted) }
                packet.clear(); packet.put(2); samples.forEach { packet.putFloat(it / 32768f) }
                wire.send(packet.array())
            }
        } finally {
            releaseCaptureResources(
                { if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) recorder.stop() },
                { recorder.release() },
                { ownSession = null },
                { if (wireless.isHeld) wireless.release() },
                { if (wake.isHeld) wake.release() },
                { if (message.id == R.string.sharing_builtin) report(R.string.waiting_for_receiver); main.post(sessionChanged) },
            )
        }
    }

    override fun close() = server.close()
}

/** 一项系统资源释放失败不能阻止其余资源归还；保留异常供调用方报告。 */
internal fun releaseCaptureResources(vararg releases: () -> Unit) {
    var failure: Exception? = null
    releases.forEach { release ->
        try { release() } catch (error: Exception) {
            if (failure == null) failure = error else failure!!.addSuppressed(error)
        }
    }
    failure?.let { throw it }
}
