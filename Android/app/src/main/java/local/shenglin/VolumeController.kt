package local.shenglin

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build

/** Owns only a matching volume/route snapshot. External changes relinquish the demand round. */
class VolumeController(private val port: Port) {
    interface Port {
        fun current(): Int
        fun maximum(): Int
        fun fixed(): Boolean = false
        fun route(): String?
        fun set(value: Int)
        fun load(): Snapshot?
        fun save(snapshot: Snapshot?)
    }
    data class Snapshot(val original: Int, val applied: Int, val route: String?)
    private var baselineRoute: String? = null
    private var baselineVolume = 0
    private var round = false
    private var manual = false
    private var result = "alreadyRestored"
    fun result() = result
    private fun outcome(code: String, message: UiMessage): UiMessage { result = code; return message }

    constructor(context: Context, audio: AudioManager) : this(object : Port {
        private val saved = context.getSharedPreferences("volume-recovery", Context.MODE_PRIVATE)
        override fun current() = audio.getStreamVolume(AudioManager.STREAM_MUSIC)
        override fun maximum() = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        override fun fixed() = audio.isVolumeFixed
        override fun route(): String? {
            val devices = if (Build.VERSION.SDK_INT >= 33) {
                audio.getAudioDevicesForAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                    .takeIf { it.isNotEmpty() } ?: return null
            } else {
                audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).filter {
                    it.type != AudioDeviceInfo.TYPE_BUILTIN_EARPIECE && it.type != AudioDeviceInfo.TYPE_TELEPHONY
                }.takeIf { it.size == 1 } ?: return null
            }
            // Before API 33, only a single unambiguous output supplies enough routing evidence.
            return devices.map { "${it.id}:${it.type}:${if (Build.VERSION.SDK_INT >= 28) it.address else ""}" }.sorted().joinToString("|")
        }
        override fun set(value: Int) = audio.setStreamVolume(AudioManager.STREAM_MUSIC, value, 0)
        override fun load() = if (saved.contains("original")) Snapshot(saved.getInt("original", -1), saved.getInt("applied", -1), saved.getString("route", "")) else null
        override fun save(snapshot: Snapshot?) {
            val edit = saved.edit().clear()
            snapshot?.let { edit.putInt("original", it.original).putInt("applied", it.applied).putString("route", it.route) }
            check(edit.commit()) { context.getString(R.string.save_recovery_failed) }
        }
    })
    private fun baseline() { baselineRoute = port.route(); baselineVolume = port.current() }
    private fun changed() = baselineRoute != null && (baselineRoute != port.route() || baselineVolume != port.current())
    fun isManual() = manual
    fun recover(): UiMessage = restore().also { if (result == "preservedManualOrRoute") manual = true }
    @JvmOverloads fun update(demand: Boolean, recording: Boolean?, targetPercent: Int, inheritedManual: Boolean = false): UiMessage {
        try {
            if (inheritedManual) { manual = true; round = true; return preserveAfterRestore() }
            if (!demand) { val message = restore(); round = false; manual = false; baselineRoute = null; return message }
            if (port.fixed()) return outcome("outputUnsupported", UiMessage(R.string.fixed_volume))
            if (port.route() == null) return outcome("outputUnsupported", UiMessage(R.string.unknown_route))
            if (!round) { round = true; baseline() }
            if (changed()) { manual = true; clear(); baseline() }
            if (manual) return preserveAfterRestore()
            if (recording != false) {
                val message = restore(); baseline()
                return if (result == "restoreFailed" || result == "outputUnsupported") message else outcome(
                    if (recording == null) "unknown" else "protectedLocal",
                    if (recording == null) UiMessage(R.string.recording_unavailable) else UiMessage(R.string.recording_protected))
            }
            val now = port.current()
            val wanted = minOf(now, port.maximum() * targetPercent.coerceIn(0, 50) / 100)
            if (wanted == now) return outcome("alreadyBelowTarget", UiMessage(R.string.within_limit))
            val original = port.load()?.original ?: now
            port.save(Snapshot(original, wanted, port.route()))
            port.set(wanted)
            val actual = port.current()
            port.save(Snapshot(original, actual, port.route())); baseline()
            return if (actual <= wanted) outcome("applied", UiMessage(R.string.volume_lowered)) else outcome("setFailed", UiMessage(R.string.volume_rejected))
        } catch (error: RuntimeException) { return outcome("setFailed", UiMessage(R.string.adjustment_failed, listOf(error.javaClass.simpleName))) }
    }
    private fun preserveAfterRestore(): UiMessage {
        val message = restore()
        return if (result == "restoreFailed" || result == "outputUnsupported") message
        else outcome("preservedManualOrRoute", UiMessage(R.string.kept_selection))
    }
    fun restoreNow(): UiMessage {
        val message = restore()
        if (round) manual = true
        try { baseline() } catch (_: RuntimeException) { return outcome("readFailed", UiMessage(R.string.read_failed)) }
        return message
    }
    private fun clear() = port.save(null)
    private fun restore(): UiMessage {
        try {
            val saved = port.load() ?: return outcome("alreadyRestored", UiMessage(R.string.volume_unchanged))
            if (port.fixed()) return outcome("outputUnsupported", UiMessage(R.string.recovery_fixed))
            val route = port.route() ?: return outcome("outputUnsupported", UiMessage(R.string.recovery_unknown))
            if (route != saved.route || port.current() != saved.applied) {
                clear(); return outcome("preservedManualOrRoute", UiMessage(R.string.kept_selection))
            }
            port.set(saved.original)
            if (port.current() != saved.original) return outcome("restoreFailed", UiMessage(R.string.restore_retry))
            clear(); return outcome("restored", UiMessage(R.string.volume_restored))
        } catch (error: RuntimeException) { return outcome("restoreFailed", UiMessage(R.string.restore_failed, listOf(error.javaClass.simpleName))) }
    }
}
