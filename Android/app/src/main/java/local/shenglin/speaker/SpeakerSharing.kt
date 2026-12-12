package local.shenglin.speaker

import local.shenglin.R
import local.shenglin.UiMessage
import local.shenglin.errorText
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import local.shenglin.transport.AudioKind
import local.shenglin.transport.AudioPeer
import local.shenglin.transport.PeerAudioServer
import local.shenglin.transport.PeerAudioWire
import org.json.JSONObject
import java.io.Closeable
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.SocketChannel
import java.util.concurrent.atomic.AtomicBoolean

internal class SpeakerSharing(private val context: Context, private val changed: () -> Unit) : Closeable {
    private val main = Handler(Looper.getMainLooper())
    private val power = context.getSystemService(PowerManager::class.java)
    private val server = PeerAudioServer(context, AudioKind.SPEAKER, ::report, ::serve)
    private val inUse = AtomicBoolean()
    private var availability = UiMessage(R.string.reception_off)
    private var message = availability
    val status get() = message.resolve(context)

    fun update(enabled: Boolean, address: InetAddress?, peers: List<AudioPeer>) {
        val waiting = when {
            !enabled -> UiMessage(R.string.reception_off)
            address == null && peers.none { it.directAudioPort != null } -> UiMessage(R.string.waiting_lan)
            peers.isEmpty() -> UiMessage(R.string.authorize_mac)
            else -> UiMessage(R.string.waiting_for_mac)
        }
        if (waiting != availability) {
            availability = waiting
            report(waiting)
        }
        server.update(address, if (enabled) peers else emptyList())
    }

    private fun report(reason: String) = report(UiMessage(R.string.speaker_error, listOf(reason)))
    private fun report(value: UiMessage) {
        if (message != value) {
            message = value
            main.post(changed)
        }
    }

    private fun serve(peer: AudioPeer, channel: SocketChannel) {
        try {
            PeerAudioWire(channel, AudioKind.SPEAKER).use { wire ->
                wire.authenticate(peer.key, peer.role)
                try {
                    val operation = wire.request().getString("operation")
                    if (operation == "probe") {
                        wire.respond(JSONObject().put("available", true))
                        return
                    }
                    require(operation == "play") { context.getString(R.string.unsupported_speaker_request) }
                    check(inUse.compareAndSet(false, true)) { context.getString(R.string.speaker_busy) }
                    try { play(peer, wire, channel) }
                    finally {
                        inUse.set(false)
                        main.post { if (!inUse.get()) report(availability) }
                    }
                } catch (error: Exception) {
                    if (channel.isOpen) wire.respond(JSONObject().put("error", context.errorText(error, R.string.playback_failed).take(120)))
                }
            }
        } catch (_: Exception) { /* 未认证的连接和断线直接关闭。 */ }
    }

    private fun play(peer: AudioPeer, wire: PeerAudioWire, channel: SocketChannel) {
        val mask = AudioFormat.CHANNEL_OUT_STEREO
        val encoding = AudioFormat.ENCODING_PCM_FLOAT
        val min = AudioTrack.getMinBufferSize(SpeakerPcm.sampleRate, mask, encoding)
        check(min > 0) { context.getString(R.string.stereo_unsupported) }
        val wake = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "shenglin:speaker")
        val track = AudioTrack.Builder()
            .setAudioFormat(AudioFormat.Builder().setSampleRate(SpeakerPcm.sampleRate).setChannelMask(mask).setEncoding(encoding).build())
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(min, SpeakerPcm.packetBytes * 4))
            .build()
        try {
            check(channel.isOpen && track.state == AudioTrack.STATE_INITIALIZED) { context.getString(R.string.output_unavailable) }
            wake.acquire()
            track.play()
            check(track.playState == AudioTrack.PLAYSTATE_PLAYING) { context.getString(R.string.playback_denied) }
            wire.respond(JSONObject().put("ready", true))
            main.post { if (channel.isOpen) report(UiMessage(R.string.playing_from, listOf(peer.name))) }
            val samples = FloatArray(SpeakerPcm.samplesPerPacket)
            var packets = 0
            while (channel.isOpen) {
                SpeakerPcm.decode(wire.next(), samples)
                val deadline = SystemClock.elapsedRealtime() + 300
                var offset = 0
                while (offset < samples.size) {
                    check(channel.isOpen && SystemClock.elapsedRealtime() < deadline) { context.getString(R.string.playback_stopped) }
                    val written = track.write(samples, offset, samples.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                    check(written >= 0) { context.getString(R.string.system_playback_failed, written) }
                    if (written == 0) Thread.sleep(4)
                    offset += written
                }
                packets++
                if (packets % SpeakerPcm.acknowledgementInterval == 0) wire.send(byteArrayOf(3))
            }
        } finally {
            try {
                if (track.playState == AudioTrack.PLAYSTATE_PLAYING) track.pause()
                track.flush()
            } finally {
                try { track.release() }
                finally { if (wake.isHeld) wake.release() }
            }
        }
    }

    override fun close() = server.close()
}

internal object SpeakerPcm {
    const val sampleRate = 48000
    const val samplesPerPacket = 960 * 2
    const val packetBytes = samplesPerPacket * 4
    const val acknowledgementInterval = 4

    fun decode(frame: ByteArray, destination: FloatArray) {
        require(frame.size == packetBytes + 1 && frame[0] == 2.toByte()) { "Invalid speaker audio packet format" }
        val bytes = ByteBuffer.wrap(frame, 1, packetBytes).order(ByteOrder.LITTLE_ENDIAN)
        for (index in destination.indices) {
            val sample = bytes.float
            require(sample.isFinite()) { "Invalid sample in speaker audio" }
            destination[index] = sample
        }
    }
}
