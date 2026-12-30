package local.shenglin

import local.shenglin.transport.PeerTransport.Peer
import local.shenglin.transport.PairingState
import android.app.*
import android.content.*
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.content.res.Resources
import local.shenglin.microphone.MicrophoneSharing
import android.media.AudioManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.os.*
import java.io.FileDescriptor
import java.io.PrintWriter
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import local.shenglin.transport.PeerTransport
import uniffi.shenglin_core.QuietDemand
import local.shenglin.speaker.SpeakerSharing

data class ServiceUiState(
    val enabled: Boolean = false,
    val recording: Boolean? = null,
    val status: String = "",
    val volumeStatus: String = "",
    val peers: List<Peer> = emptyList(),
    val discovered: List<Peer> = emptyList(),
    val pairing: PairingState = PairingState.Idle,
    val microphoneEnabled: Boolean = false,
    val microphoneStatus: String = "",
    val microphoneCapturing: Boolean = false,
    val speakerEnabled: Boolean = false,
    val speakerStatus: String = "",
    val statusIsError: Boolean = false,
    val inputs: Map<String, String> = emptyMap(),
    val inputIDs: Set<String>? = null,
    val needsPermission: Boolean = false,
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
    private val demand get() = transport?.demand ?: QuietDemand.IDLE
    private var enabled = false
    private var microphoneEnabled = false
    private var speakerEnabled = false
    private val deviceChanges = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(added: Array<out AudioDeviceInfo>) = inputsChanged()
        override fun onAudioDevicesRemoved(removed: Array<out AudioDeviceInfo>) = inputsChanged()
    }
    private fun inputsChanged() { refreshAudio(); publish() }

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
            observer.sample(); handler.postDelayed(this, 1000)
        }
    }
    override fun dump(fd: FileDescriptor, writer: PrintWriter, args: Array<out String>?) {
        // This read-only snapshot does not navigate the UI. Binder delivery may wake
        // the process: avoid repeated dumps during lock-screen tests. Never include
        // pairing codes, keys or user device names here.
        val snapshot = state.value
        val current = demand
        writer.println("enabled=${snapshot.enabled} recording=${snapshot.recording} demand=${current != QuietDemand.IDLE} manual=${current == QuietDemand.MANUAL}")
        writer.println("volumeResult=${if (::volume.isInitialized) volume.result() else "uninitialized"} volumeStatus=${snapshot.volumeStatus}")
        writer.println("tickCount=$tickCount maxTickGapMs=$maxTickGapMs tickAgeMs=${if (lastTickElapsed == 0L) -1 else SystemClock.elapsedRealtime() - lastTickElapsed}")
        writer.println("microphoneEnabled=${snapshot.microphoneEnabled} microphoneCapturing=${snapshot.microphoneCapturing} microphoneStatus=${snapshot.microphoneStatus}")
        writer.println("speakerEnabled=${snapshot.speakerEnabled}")
        writer.println("transport=${transport?.diagnostics() ?: "unavailable"}")
        snapshot.peers.forEachIndexed { index, peer ->
            writer.println("peer[$index] platform=${peer.platform} lan=${peer.lanConnected} ble=${peer.bleConnected} spaceEligible=${peer.spaceEligible}")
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
        volumeStatus = volume.restoreNow()
        microphone = MicrophoneSharing(this, ::publish) { observer.sample() }
        speaker = SpeakerSharing(this, ::publish)
        audio.registerAudioDeviceCallback(deviceChanges, handler)
        observer = RecordingObserver(audio, handler, { microphone.ownSession }) { value ->
            recording = value
            transport?.setLocalRecording(value)
            reconcile()
        }
        try {
            transport = PeerTransport(this, object : PeerTransport.Listener {
                override fun onDemand(started: Boolean): String {
                    reconcile(started)
                    return if (enabled) volume.result() else "paused"
                }
                override fun onStatus(message: String, isError: Boolean) {
                    status = { message }
                    statusIsError = isError
                    publish()
                }
                override fun onPeersChanged() = publish()
                override fun onAudioChanged() = refreshAudio()
            }, SecureStore(this))
            transport?.apply {
                if (volume.preservedSelection) takeOver()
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
                val restoring = intent?.action == "RESTORE"
                val startMicrophone = intent?.action == "START_MICROPHONE" || (restoring &&
                    preferences.getBoolean("shareAudioInput", false) &&
                    checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED)
                val startSpeaker = intent?.action == "START_SPEAKER" || (restoring && preferences.getBoolean("receiveAudio", false))
                val startCoordination = if (restoring) preferences.getBoolean("enabled", false) else intent?.action == null
                try {
                    promote(microphoneEnabled || startMicrophone, speakerEnabled || startSpeaker)
                    if (startupFailed) { stopForeground(STOP_FOREGROUND_REMOVE); foreground = false; stopSelf(); return START_NOT_STICKY }
                    if (startMicrophone) microphoneEnabled = true
                    if (startSpeaker) speakerEnabled = true
                    if (startCoordination && !enabled) {
                        enabled = true; status = { getString(R.string.connecting_peers) }
                        transport?.setEnabled(true)
                    }
                    if (!restoring) {
                        val key = if (startMicrophone) "shareAudioInput" else if (startSpeaker) "receiveAudio" else "enabled"
                        preferences.edit().putBoolean(key, true).apply()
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
        updateLifetime(); reconcile()
    }
    fun selectMicrophones(ids: Set<String>?) {
        microphone.select(ids)
        inputsChanged()
    }

    fun stopMicrophone() {
        preferences.edit().putBoolean("shareAudioInput", false).apply()
        microphoneEnabled = false
        microphone.update(false, null, emptyList())
        if (enabled || speakerEnabled) promote(false, speakerEnabled)
        updateLifetime(); reconcile()
    }
    fun stopSpeaker() {
        preferences.edit().putBoolean("receiveAudio", false).apply()
        speakerEnabled = false
        speaker.update(false, null, emptyList())
        if (enabled || microphoneEnabled) promote(microphoneEnabled, false)
        updateLifetime(); publish()
    }
    private var addingDevice = false

    fun setAddingDevice(visible: Boolean) {
        addingDevice = visible
        // Pairing can use the bound activity without starting recording observation or a foreground service.
        if (!running) {
            if (visible) transport?.start() else transport?.stop()
        }
        publish()
    }

    private fun updateLifetime() {
        val active = enabled || microphoneEnabled || speakerEnabled
        if (active && !running) {
            running = true; transport?.start(); observer.start(); handler.post(tick)
        } else if (!active) {
            running = false; handler.removeCallbacks(tick); observer.stop()
            if (!addingDevice) transport?.stop()
            stopForeground(STOP_FOREGROUND_REMOVE); foreground = false; notificationText = ""; stopSelf()
        }
    }
    private fun reconcile(started: Boolean = false) {
        if (!::volume.isInitialized) return
        val current = demand
        volumeStatus = volume.update(current, if (microphone.capturing) true else recording, preferences.getInt("target", 20), started)
        if (current == QuietDemand.AUTOMATIC && volume.preservedSelection) transport?.takeOver()
        publish()
    }
    private fun refreshAudio() {
        val peers = transport ?: return
        if (microphoneEnabled) microphone.update(true, peers.audioAddress(), peers.audioPeers())
        if (speakerEnabled) speaker.update(true, peers.audioAddress(), peers.audioPeers())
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
        val wantsInput = preferences.getBoolean("shareAudioInput", false)
        val needsPermission = wantsInput && checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED
        mutableState.value = ServiceUiState(enabled, recording, status(), volumeStatus.resolve(this),
            transport?.peers().orEmpty(), transport?.discovered().orEmpty(),
            transport?.pairingSnapshot() ?: PairingState.Idle, wantsInput,
            if (needsPermission) getString(R.string.mic_permission_denied) else microphone.status,
            microphone.capturing, preferences.getBoolean("receiveAudio", false), speaker.status, statusIsError,
            microphone.inputs(), microphone.selection, needsPermission)
        val text = "$enabled|$microphoneEnabled|${microphone.status}|$speakerEnabled|${speaker.status}"
        if (foreground && text != notificationText) { notificationText = text; getSystemService(NotificationManager::class.java).notify(1, notification(microphoneEnabled, speakerEnabled)) }
    }
    fun restoreNow() {
        volumeStatus = volume.restoreNow()
        transport?.takeOver()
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
    fun forget(id: String) { checkNotNull(transport) { getString(R.string.connection_not_ready) }.forget(id) }
    fun refreshBluetooth() { transport?.refreshBluetooth(); publish() }
    private fun requireTransport(): PeerTransport {
        return checkNotNull(transport) { getString(R.string.connection_not_ready) }
    }
    override fun onBind(intent: Intent): IBinder = binder
    override fun onDestroy() {
        preferences.unregisterOnSharedPreferenceChangeListener(languageChanged)
        microphoneEnabled = false; speakerEnabled = false
        getSystemService(AudioManager::class.java).unregisterAudioDeviceCallback(deviceChanges)
        enabled = false
        addingDevice = false
        transport?.setEnabled(false)
        updateLifetime()
        reconcile()
        microphone.close(); speaker.close(); super.onDestroy()
    }
}
