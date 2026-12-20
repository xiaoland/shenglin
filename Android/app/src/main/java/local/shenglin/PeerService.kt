package local.shenglin

import android.app.*
import android.content.*
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.content.res.Resources
import local.shenglin.microphone.MicrophoneSharing
import android.media.AudioManager
import android.os.*
import java.io.FileDescriptor
import java.io.PrintWriter
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import local.shenglin.transport.PeerTransport
import local.shenglin.speaker.SpeakerSharing

data class PeerUiState(val id: String, val name: String, val platform: String, val lanConnected: Boolean, val bleConnected: Boolean, val spaceEligible: Boolean = false, val microphoneShared: Boolean = false, val pending: Boolean = false, val speakerShared: Boolean = false, val directAudioPort: Int? = null)

data class ServiceUiState(
    val enabled: Boolean = false,
    val recording: Boolean? = null,
    val status: String = "",
    val volumeStatus: String = "",
    val peers: List<PeerUiState> = emptyList(),
    val discovered: List<PeerUiState> = emptyList(),
    val pairingStatus: String = "idle",
    val pairingCode: String? = null,
    val microphoneEnabled: Boolean = false,
    val microphoneStatus: String = "",
    val microphoneCapturing: Boolean = false,
    val speakerEnabled: Boolean = false,
    val speakerStatus: String = "",
    val statusIsError: Boolean = false,
)

class PeerService : Service() {
    inner class LocalBinder : Binder() { fun service() = this@PeerService }
    private val handler = Handler(Looper.getMainLooper())
    private val binder = LocalBinder()
    private lateinit var observer: RecordingObserver
    private lateinit var volume: VolumeController
    private lateinit var preferences: SharedPreferences
    var transport: PeerTransport? = null
        private set
    private var recording: Boolean? = null
    private var statusIsError = false
    private var status: () -> String = { getString(R.string.connect_when_enabled) }
        set(value) { field = value; statusIsError = false }
    private var volumeStatus = UiMessage(R.string.volume_unchanged)
    private var demand = false
    private var inheritedManual = false
    private var enabled = false
    private var microphoneEnabled = false
    private var speakerEnabled = false
    private var running = false
    private var foreground = false
    private var notificationText = ""
    private lateinit var microphone: MicrophoneSharing
    private lateinit var speaker: SpeakerSharing
    private var startupFailed = false
    private val mutableState = MutableStateFlow(ServiceUiState())
    val state = mutableState.asStateFlow()
    @Volatile private var lastTickElapsed = 0L
    @Volatile private var tickCount = 0L
    @Volatile private var maxTickGapMs = 0L
    private val tick = object : Runnable {
        override fun run() {
            val now = SystemClock.elapsedRealtime()
            if (lastTickElapsed != 0L) maxTickGapMs = maxOf(maxTickGapMs, now - lastTickElapsed)
            lastTickElapsed = now; tickCount++
            refreshAudio()
            observer.sample(); handler.postDelayed(this, 1000)
        }
    }
    override fun dump(fd: FileDescriptor, writer: PrintWriter, args: Array<out String>?) {
        // This read-only snapshot does not navigate the UI. Binder delivery may wake
        // the process: avoid repeated dumps during lock-screen tests. Never include
        // pairing codes, keys or user device names here.
        val snapshot = state.value
        writer.println("enabled=${snapshot.enabled} recording=${snapshot.recording} demand=$demand manual=$inheritedManual")
        writer.println("volumeResult=${if (::volume.isInitialized) volume.result() else "uninitialized"} volumeStatus=${snapshot.volumeStatus}")
        writer.println("tickCount=$tickCount maxTickGapMs=$maxTickGapMs tickAgeMs=${if (lastTickElapsed == 0L) -1 else SystemClock.elapsedRealtime() - lastTickElapsed}")
        writer.println("microphoneEnabled=${snapshot.microphoneEnabled} microphoneCapturing=${snapshot.microphoneCapturing} microphoneStatus=${snapshot.microphoneStatus}")
        writer.println("speakerEnabled=${snapshot.speakerEnabled}")
        writer.println("transport=${transport?.diagnostics() ?: "unavailable"}")
        snapshot.peers.forEachIndexed { index, peer ->
            writer.println("peer[$index] platform=${peer.platform} lan=${peer.lanConnected} ble=${peer.bleConnected} spaceEligible=${peer.spaceEligible} microphoneShared=${peer.microphoneShared}")
        }
    }
    // A foreground service survives activity recreation. Swap only its translated
    // resources on older Android, leaving recording and transport sessions intact.
    @Volatile private var languageResources: Resources? = null
    override fun getResources(): Resources = languageResources ?: super.getResources()
    private val languageChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == AppLanguage.KEY) {
            languageResources = AppLanguage.localized(baseContext).resources
            refreshLanguage()
        }
    }

    override fun onCreate() {
        super.onCreate()
        preferences = getSharedPreferences("preferences", MODE_PRIVATE)
        if (Build.VERSION.SDK_INT < 33) {
            languageResources = AppLanguage.localized(baseContext).resources
            preferences.registerOnSharedPreferenceChangeListener(languageChanged)
        }
        val audio = getSystemService(AudioManager::class.java)
        volume = VolumeController(this, audio)
        volumeStatus = volume.recover()
        microphone = MicrophoneSharing(this, ::publish) { observer.sample() }
        speaker = SpeakerSharing(this, ::publish)
        observer = RecordingObserver(audio, handler, { microphone.ownSession }) { value ->
            recording = value
            transport?.setLocalRecording(value)
            reconcile()
        }
        try {
            transport = PeerTransport(this, object : PeerTransport.Listener {
                override fun onDemand(quiet: Boolean, manualTakeover: Boolean): String {
                    demand = quiet; inheritedManual = manualTakeover; reconcile()
                    return if (enabled) volume.result() else "paused"
                }
                override fun onStatus(message: String, isError: Boolean) {
                    status = { message }
                    statusIsError = isError
                    publish()
                }
                override fun onPeersChanged() { refreshAudio(); publish() }
            }, SecureStore(this))
            transport?.apply {
                if (volume.isManual()) inheritedManual = takeOver()
                setDeviceName(preferences.getString("name", Build.MODEL)!!)
                setSpaceMode(preferences.getString("space", "nearbyOrWiFi")!!)
                setNetworkScope(preferences.getString("networkScope", "wifi")!!)
            }
        } catch (error: Exception) { startupFailed = true; status = { getString(R.string.startup_failed, errorText(error)) }; statusIsError = true }
        publish()
    }
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            "STOP" -> pause()
            "STOP_MICROPHONE" -> stopMicrophone()
            "STOP_SPEAKER" -> stopSpeaker()
            else -> {
                val startMicrophone = intent?.action == "START_MICROPHONE"
                val startSpeaker = intent?.action == "START_SPEAKER"
                try {
                    promote(microphoneEnabled || startMicrophone, speakerEnabled || startSpeaker)
                    if (startupFailed) { stopForeground(STOP_FOREGROUND_REMOVE); foreground = false; stopSelf(); return START_NOT_STICKY }
                    if (startMicrophone) microphoneEnabled = true
                    else if (startSpeaker) speakerEnabled = true
                    else {
                        enabled = true; status = { getString(R.string.connecting_peers) }
                        preferences.edit().putBoolean("enabled", true).apply()
                        transport?.setEnabled(true)
                    }
                    updateLifetime()
                    refreshAudio()
                } catch (error: RuntimeException) {
                    status = { getString(R.string.service_failed, errorText(error)) }
                    statusIsError = true
                    if (!running) { stopForeground(STOP_FOREGROUND_REMOVE); foreground = false; stopSelf() }
                }
            }
        }
        publish()
        return START_NOT_STICKY
    }
    private fun notification(sharing: Boolean, receiving: Boolean): Notification {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val builder = Notification.Builder(this, "peers").setSmallIcon(android.R.drawable.ic_lock_silent_mode_off)
            .setContentTitle(when {
                sharing && receiving -> getString(R.string.notification_both)
                sharing -> getString(R.string.notification_mic)
                receiving -> getString(R.string.notification_speaker)
                else -> getString(R.string.notification_auto)
            })
            .setContentText(if (receiving) speaker.status else if (sharing) microphone.status else getString(R.string.notification_summary))
            .setContentIntent(open).setOngoing(true)
        if (enabled || (!sharing && !receiving)) {
            val stop = PendingIntent.getService(this, 1, Intent(this, PeerService::class.java).setAction("STOP"), PendingIntent.FLAG_IMMUTABLE)
            builder.addAction(Notification.Action.Builder(null, getString(R.string.pause_coordination), stop).build())
        }
        if (sharing) {
            val stop = PendingIntent.getService(this, 2, Intent(this, PeerService::class.java).setAction("STOP_MICROPHONE"), PendingIntent.FLAG_IMMUTABLE)
            builder.addAction(Notification.Action.Builder(null, getString(R.string.stop_sharing), stop).build())
        }
        if (receiving) {
            val stop = PendingIntent.getService(this, 3, Intent(this, PeerService::class.java).setAction("STOP_SPEAKER"), PendingIntent.FLAG_IMMUTABLE)
            builder.addAction(Notification.Action.Builder(null, getString(R.string.stop_receiving), stop).build())
        }
        return builder.build()
    }
    private fun updateChannel() {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("peers", getString(R.string.channel_name), NotificationManager.IMPORTANCE_LOW))
    }
    private fun promote(sharing: Boolean, receiving: Boolean) {
        updateChannel()
        if (Build.VERSION.SDK_INT >= 29) {
            val types = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or
                (if (sharing && Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0) or
                (if (receiving) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK else 0)
            startForeground(1, notification(sharing, receiving), types)
        } else startForeground(1, notification(sharing, receiving))
        foreground = true
    }
    fun pause() {
        enabled = false
        if (!startupFailed) status = { getString(R.string.auto_paused) }
        preferences.edit().putBoolean("enabled", false).apply()
        transport?.setEnabled(false)
        demand = false; updateLifetime(); reconcile()
    }
    fun stopMicrophone() {
        microphoneEnabled = false
        microphone.update(false, null, emptyList())
        if (enabled || speakerEnabled) promote(false, speakerEnabled)
        updateLifetime(); reconcile()
    }
    fun stopSpeaker() {
        speakerEnabled = false
        speaker.update(false, null, emptyList())
        if (enabled || microphoneEnabled) promote(microphoneEnabled, false)
        updateLifetime(); publish()
    }
    private fun updateLifetime() {
        val active = enabled || microphoneEnabled || speakerEnabled
        if (active && !running) {
            running = true; transport?.start(); observer.start(); handler.post(tick)
        } else if (!active) {
            running = false; handler.removeCallbacks(tick); observer.stop(); transport?.stop()
            stopForeground(STOP_FOREGROUND_REMOVE); foreground = false; notificationText = ""; stopSelf()
        }
    }
    private fun reconcile() {
        if (!::volume.isInitialized) return
        volumeStatus = volume.update(enabled && demand, if (microphone.capturing) true else recording, preferences.getInt("target", 20), inheritedManual)
        if (volume.isManual() && !inheritedManual) inheritedManual = transport?.takeOver() == true
        publish()
    }
    private fun refreshAudio() {
        val peers = transport ?: return
        if (microphoneEnabled) microphone.update(true, peers.audioAddress(), peers.microphonePeers())
        if (speakerEnabled) speaker.update(true, peers.audioAddress(), peers.speakerPeers())
    }
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        refreshLanguage()
    }
    private fun refreshLanguage() {
        notificationText = ""
        if (foreground) updateChannel()
        publish()
    }
    private fun publish() {
        val pairing = transport?.pairingSnapshot()
        mutableState.value = ServiceUiState(enabled, recording, status(), volumeStatus.resolve(this),
            transport?.peers()?.map { it.uiState() } ?: emptyList(), transport?.discovered()?.map { it.uiState() } ?: emptyList(),
            pairing?.status ?: "idle", pairing?.code, microphoneEnabled, microphone.status, microphone.capturing, speakerEnabled, speaker.status, statusIsError)
        val text = "$enabled|$microphoneEnabled|${microphone.status}|$speakerEnabled|${speaker.status}"
        if (foreground && text != notificationText) { notificationText = text; getSystemService(NotificationManager::class.java).notify(1, notification(microphoneEnabled, speakerEnabled)) }
    }
    fun restoreNow() {
        volumeStatus = volume.restoreNow()
        inheritedManual = transport?.takeOver() == true
        publish()
    }
    fun setTarget(percent: Int) { preferences.edit().putInt("target", percent.coerceIn(0, 50)).apply(); reconcile() }
    fun setName(name: String) {
        preferences.edit().putString("name", name).apply(); transport?.setDeviceName(name); publish()
    }
    fun setSpace(mode: String) { preferences.edit().putString("space", mode).apply(); transport?.setSpaceMode(mode); publish() }
    fun setNetworkScope(scope: String) {
        require(scope == "wifi" || scope == "lan") { getString(R.string.unknown_network) }
        preferences.edit().putString("networkScope", scope).apply(); transport?.setNetworkScope(scope); publish()
    }
    fun beginPairing() { requireTransport().beginPairing(); publish() }
    fun cancelPairing() { transport?.cancelPairing(); publish() }
    fun pair(id: String, code: String) { requireTransport().pair(id, code); publish() }
    fun setMicrophoneShared(id: String, shared: Boolean) { transport?.setMicrophoneShared(id, shared); publish() }
    fun forget(id: String) { checkNotNull(transport) { getString(R.string.connection_not_ready) }.forget(id); publish() }
    fun setDirectAudio(id: String, enabled: Boolean) { checkNotNull(transport).setDirectAudio(id, enabled); publish() }
    fun setSpeakerShared(id: String, shared: Boolean) { transport?.setSpeakerShared(id, shared); publish() }
    fun refreshBluetooth() { transport?.refreshBluetooth(); publish() }
    private fun requireTransport(): PeerTransport {
        check(enabled || microphoneEnabled || speakerEnabled) { getString(R.string.enable_features) }
        return checkNotNull(transport) { getString(R.string.connection_not_ready) }
    }
    override fun onBind(intent: Intent): IBinder = binder
    override fun onDestroy() {
        preferences.unregisterOnSharedPreferenceChangeListener(languageChanged)
        microphoneEnabled = false; speakerEnabled = false
        pause(); microphone.close(); speaker.close(); super.onDestroy()
    }
}

private fun PeerTransport.Peer.uiState() = PeerUiState(id, name, platform, lanConnected, bleConnected, spaceEligible, microphoneShared, pending, speakerShared, directAudioPort)
