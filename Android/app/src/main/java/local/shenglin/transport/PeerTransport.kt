package local.shenglin.transport

import local.shenglin.R
import local.shenglin.errorText
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkAddress
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import local.shenglin.SecureStore
import local.shenglin.ble.BleProtocol
import local.shenglin.ble.BlePeers
import local.shenglin.core.acceptPersisted
import local.shenglin.core.persistIfChanged
import local.shenglin.core.removePeer
import uniffi.shenglin_core.*
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.ArrayDeque
import java.util.Base64
import java.util.Comparator
import java.util.HashMap
import java.util.HashSet
import java.util.Locale
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/** A registration owns its callbacks until the server closes, including while NSD is starting. */
internal fun NsdManager.advertise(
    name: String, type: String, port: Int, platform: String? = null,
    registered: (String) -> Unit = {}, failed: (Int) -> Unit,
): Closeable {
    val main = Handler(Looper.getMainLooper())
    val service = NsdServiceInfo().apply {
        serviceName = name
        serviceType = type
        this.port = port
        if (platform != null) setAttribute("platform", platform)
    }
    val listener = object : NsdManager.RegistrationListener, Closeable {
        var active = true
        override fun onServiceRegistered(info: NsdServiceInfo) { main.post { if (active) registered(info.serviceName) } }
        override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) { main.post { if (active) failed(code) } }
        override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
        override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) = Unit
        override fun close() {
            active = false
            try { unregisterService(this) } catch (_: RuntimeException) { }
        }
    }
    try { registerService(service, NsdManager.PROTOCOL_DNS_SD, listener) }
    catch (_: RuntimeException) { listener.onRegistrationFailed(service, -1) }
    return listener
}

/** Wi-Fi/Ethernet LAN pairing and authenticated peer state transport. Public methods are main-thread safe. */
class PeerTransport(private val context: Context, private val listener: Listener, private val secureStore: SecureStore) {
    interface Listener {
        fun onDemand(quiet: Boolean, manualTakeover: Boolean): String
        fun onStatus(message: String, isError: Boolean)
        fun onPeersChanged()
        fun onAudioChanged()
    }

    data class Peer(
        val id: String, val name: String, val platform: String,
        val lanConnected: Boolean = false, val bleConnected: Boolean = false,
        val spaceEligible: Boolean = false, val microphoneShared: Boolean = false,
        val pending: Boolean = false, val speakerShared: Boolean = false,
        val directAudioPort: Int? = null,
    )

    companion object {
        private val platforms = setOf("mac", "ipad", "android", "windows")
        private const val LOG_TAG = "ShenglinPeer"
        private const val MAX_LINE = 1024
        private const val PAIR_WINDOW_MS = 120_000L
        private const val HANDSHAKE_MS = 90_000L
        private const val CONNECT_TIMEOUT_MS = 8_000L
        private const val PENDING_TTL_MS = 5 * 60_000L
    }

    private val main = Handler(Looper.getMainLooper())
    private val io: ExecutorService = Executors.newCachedThreadPool()
    private val connectivity = this.context.getSystemService(ConnectivityManager::class.java)
    private val nsd = this.context.getSystemService(NsdManager::class.java)
    private val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
    private val ledger = DemandLedger()
    private val peers = HashMap<String, PeerRecord>()
    private val links get() = peers.values.mapNotNull { it.link }
    private val pairCandidates = HashMap<String, ResolveRequest.Discovery>()
    private val recentLocalPairServices = HashMap<String, LocalPairEndpoint>()
    private val resolveQueue = ArrayDeque<ResolveRequest>()
    private val blePeers: BlePeers

    @Volatile private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val started get() = networkCallback != null
    private data class Lan(val network: Network, val medium: String?, val address: InetAddress?)
    @Volatile private var lan: Lan? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    internal enum class Service(val type: String) { PAIR("_shenglin-pair4._tcp."), STATE("_shenglin._tcp.") }
    private val searches = mutableMapOf<Service, Discovery>()
    internal val pairDiscovery: NsdManager.DiscoveryListener? get() = searches[Service.PAIR]
    internal val stateDiscovery: NsdManager.DiscoveryListener? get() = searches[Service.STATE]
    private val advertised = mutableMapOf<String, NsdServiceInfo>()
    private var activeResolve: ResolveRequest? = null
    private var resolveTimeout: Runnable? = null
    private var pairAdvertisement: PairAdvertisement? = null
    private var pairInitiator: RustPairingInitiator? = null
    private var pairSocket: Socket? = null
    @Volatile private var pairing: PairingState = PairingState.Idle
    private var pairAttempts = 0
    private var enabled = false
    private var localRecording: Boolean? = null
    private var spaceMode = "nearbyOrWiFi"
    private var networkScope = "wifi"
    private var deviceName = "Android"
    private var localRevision = 0uL
    private var lastDemand: Pair<Boolean, Boolean>? = null

    private data class InboundUpdate(
        val path: String, val revision: Long, val known: Boolean, val quiet: Boolean,
        val accepted: Boolean, val spaceAllowed: Boolean, val reason: String,
        val wallMillis: Long, val elapsedMillis: Long,
    )

    init {
        blePeers = BlePeers(this.context, object : BlePeers.Listener {
            override fun localUpdate(peerId: String) = localUpdateFor(peerId)
            override fun receiveUpdate(peerId: String, update: PeerUpdate) = receiveBleUpdate(peerId, update)
            override fun verifiedChanged(peerId: String) { peers[peerId]?.linkChanged() }
            override fun issue(message: String) { postStatus(message, isError = true) }
        })
        try { restore() } catch (_: NumberFormatException) { throw JSONException(context.getString(R.string.invalid_version)) }
    }

    fun start() = runMain {
        if (started) return@runMain
        requestWifi()
        multicastLock = wifi?.createMulticastLock("shenglin-nsd")?.apply { setReferenceCounted(false); acquire() }
        syncBlePeers()
        blePeers.start()
        lastDemand = null
        recomputeDemand()
        main.removeCallbacks(tick)
        main.post(tick)
    }

    fun stop() = runMain {
        val request = networkCallback ?: return@runMain
        networkCallback = null
        lan = null
        main.removeCallbacks(tick)
        stopPairing(context.getString(R.string.pairing_canceled))
        stopDiscovery()
        multicastLock?.release()
        multicastLock = null
        blePeers.stop()
        val pending = links.toMutableSet()
        recomputeDemand()
        // Keep only this request alive until the last unicast write drains.
        fun finish() {
            try { connectivity.unregisterNetworkCallback(request) } catch (_: RuntimeException) { }
        }
        if (pending.isEmpty()) return@runMain finish()
        val timeout = Runnable {
            pending.forEach(StateLink::stop)
            pending.clear()
            finish()
        }
        main.postDelayed(timeout, 1500)
        pending.forEach { link ->
            link.drain {
                if (!pending.remove(link)) return@drain
                link.stop()
                if (pending.isEmpty()) {
                    main.removeCallbacks(timeout)
                    finish()
                }
            }
        }
    }

    fun setEnabled(value: Boolean) = runMain {
        if (enabled == value) return@runMain
        enabled = value
        peers.values.forEach { it.observeSpace(reset = true) }
        links.forEach(StateLink::sendCurrentState)
        if (!value) ledger.stopResponding(null, nowSeconds()).persistIfChanged(::persist)
        blePeers.publish()
        recomputeDemand()
    }

    fun setSpaceMode(value: String) = runMain {
        val next = if (value == "nearbyAndWiFi") "nearbyAndWiFi" else "nearbyOrWiFi"
        if (spaceMode == next) return@runMain
        spaceMode = next
        refreshSpaceAfterProofChange()
    }

    fun setNetworkScope(value: String) = runMain {
        val next = if (value == "lan") "lan" else "wifi"
        if (networkScope == next) return@runMain
        networkScope = next
        refreshSpaceAfterProofChange()
    }

    fun setDeviceName(value: String) = runMain {
        val cleaned = cleanName(value, "Android", 128)
        if (deviceName == cleaned) return@runMain
        deviceName = cleaned
        saveQuietly()
        links.forEach(StateLink::sendCurrentName)
        publishPeers()
    }

    fun setLocalRecording(value: Boolean?) = runMain {
        if (localRecording == value) return@runMain
        localRecording = value
        links.forEach(StateLink::sendCurrentState)
        blePeers.publish()
    }

    // Volume has already changed. Calling onDemand here would re-enter the same write.
    fun takeOver(): Boolean {
        check(Looper.myLooper() == Looper.getMainLooper())
        ledger.takeOver(nowSeconds())
        persist()
        return ledger.snapshot().manualTakeover
    }
    fun refreshBluetooth() = runMain { syncBlePeers(); if (started) blePeers.start() }

    @Throws(Exception::class)
    fun beginPairing() {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Must run on the main thread" }
        val address = checkNotNull(audioAddress()) { context.getString(R.string.network_required) }
        if (pairing is PairingState.Active) stopPairing(context.getString(R.string.restart_pairing))
        val server = ServerSocket().apply {
            reuseAddress = true
            bind(java.net.InetSocketAddress(address, 0))
        }
        val deadline = SystemClock.elapsedRealtime() + PAIR_WINDOW_MS
        pairing = PairingState.Waiting(pairingCode(), deadline)
        pairAttempts = 0
        pairAdvertisement = PairAdvertisement(server, deadline)
        io.execute { acceptPair(server) }
        main.postDelayed(pairTimeout, PAIR_WINDOW_MS)
    }

    private inner class PairAdvertisement(val server: ServerSocket, deadline: Long) {
        private val initial = LocalPairEndpoint(localAddressesForNetwork() + server.inetAddress, server.localPort, deadline)
        private val requestedName = cleanName(deviceName, "Android", 63)
        private val names = mutableSetOf(requestedName)
        private val registration = nsd.advertise(requestedName, Service.PAIR.type, server.localPort, "android", registered = {
            names.add(it)
            postStatus(context.getString(R.string.awaiting_code))
        }) { code ->
            pairing = PairingState.Failed
            stopPairing(context.getString(R.string.pair_registration_failed, code))
        }

        fun snapshot() = initial.copy(addresses = initial.addresses + localAddressesForNetwork())

        fun stop() {
            // NSD can still report either the requested or the registered name after unregistering.
            val local = snapshot().copy(expiresAt = SystemClock.elapsedRealtime() + 10_000)
            names.forEach { recentLocalPairServices[it.lowercase(Locale.ROOT)] = local }
            registration.close()
            close(server)
            if (pairCandidates.values.removeIf { local.matches(it.resolved) }) publishPeers()
        }
    }

    fun pairingSnapshot() = pairing.at(SystemClock.elapsedRealtime())

    fun cancelPairing() = runMain { pairing = PairingState.Cancelled; stopPairing(context.getString(R.string.pairing_canceled)) }

    fun pair(discoveredId: String, code: String?) = runMain {
        val network = lan?.network
        val offer = pairCandidates[discoveredId]
        if (offer?.resolved == null || network == null) { postStatus(context.getString(R.string.search_again), isError = true); return@runMain }
        if (code == null || !Regex("[0-9]{6}").matches(code)) { postStatus(context.getString(R.string.enter_code), isError = true); return@runMain }
        if (pairing is PairingState.Active) stopPairing(context.getString(R.string.switching_device))
        try {
            val handshake = RustPairingInitiator(code, deviceName, "android", pairingTime())
            pairInitiator = handshake
            pairing = PairingState.Verifying(SystemClock.elapsedRealtime() + HANDSHAKE_MS)
            postStatus(context.getString(R.string.verifying))
            enqueueResolve(ResolveRequest.Pair(offer.query, network, handshake))
            main.postDelayed(pairTimeout, HANDSHAKE_MS)
        } catch (error: Exception) {
            pairing = PairingState.Failed; stopPairing(context.getString(R.string.pair_connection_failed, context.errorText(error)))
        }
    }

    private fun connect(request: ResolveRequest.Dial, service: NsdServiceInfo) {
        io.execute {
            var candidate: Socket? = null
            try {
                val socket = request.network.socketFactory.createSocket()
                candidate = socket
                request.network.bindSocket(socket)
                socket.connect(java.net.InetSocketAddress(service.host, service.port), CONNECT_TIMEOUT_MS.toInt())
                main.post {
                    if (!request.isCurrent()) return@post close(socket)
                    when (request) {
                        is ResolveRequest.Link -> request.link.attach(socket)
                        is ResolveRequest.Pair -> {
                            pairSocket = socket
                            io.execute { pairClient(socket, request.initiator) }
                        }
                    }
                }
            } catch (error: Exception) {
                close(candidate)
                main.post { if (request.isCurrent()) request.failed(context.getString(R.string.pair_connection_failed, context.errorText(error))) }
            }
        }
    }

    private fun ResolveRequest.Dial.failed(message: String) = when (this) {
        is ResolveRequest.Link -> link.retry()
        is ResolveRequest.Pair -> {
            pairing = PairingState.Failed
            stopPairing(message)
        }
    }

    fun forget(id: String) {
        check(Looper.myLooper() == Looper.getMainLooper())
        val record = peers.remove(id) ?: return
        if (!ledger.removePeer(id, nowSeconds(), ::persist)) {
            peers[id] = record
            error(context.getString(R.string.save_unpair_failed))
        }
        listener.onAudioChanged()
        record.link?.stop()
        syncDiscovery()
        pairing = pairing.forget(id)
        syncBlePeers(); publishPeers(); recomputeDemand()
        postStatus(context.getString(R.string.unpaired_name, record.name))
    }

    fun peers(): List<Peer> {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Must read on the main thread" }
        val now = nowSeconds()
        return peers.values.map { record ->
            Peer(record.id, record.name, record.platform, record.online != null, record.ble, record.allows(now),
                AudioKind.MICROPHONE in record.shared, record.pending, AudioKind.SPEAKER in record.shared, record.directAudioPort)
        }.sortedBy { it.name.lowercase(Locale.ROOT) }
    }

    internal fun audioAddress(): InetAddress? = lan?.address
    internal fun audioPeers(kind: AudioKind) = peers.values.filter { kind in it.shared }
        .map { AudioPeer(it.id, it.name, it.key.clone(), it.localRole, it.directAudioPort) }

    private fun audioPeer(id: String, macOnly: Boolean): PeerRecord {
        check(Looper.myLooper() == Looper.getMainLooper())
        val peer = checkNotNull(peers[id]) { context.getString(R.string.no_longer_paired) }
        check(!peer.pending && (!macOnly || peer.platform == "mac")) {
            if (macOnly) context.getString(R.string.finish_mac_pairing) else context.getString(R.string.finish_pairing)
        }
        return peer
    }

    internal fun setShared(id: String, kind: AudioKind, shared: Boolean) {
        val peer = audioPeer(id, macOnly = kind == AudioKind.SPEAKER)
        val previous = peer.shared
        peer.shared = if (shared) previous + kind else previous - kind
        if (!persist()) { peer.shared = previous; error(context.getString(if (kind == AudioKind.MICROPHONE) R.string.mic_save_failed else R.string.speaker_save_failed)) }
        listener.onAudioChanged()
        publishPeers()
    }

    private fun assignAudioPorts() {
        val used = peers.values.mapNotNullTo(mutableSetOf()) { it.directAudioPort }
        for (peer in peers.values) {
            if (!peer.pending && peer.platform == "mac" && peer.directAudioPort == null) {
                peer.directAudioPort = nextAudioPort(used)
                peer.directAudioPort?.let { used.add(it) }
            }
        }
    }

    /** Read-only snapshot for service diagnostics; does not advance a SpaceGate or expose credentials. */
    fun diagnostics(): String {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Must read on the main thread" }
        val now = nowSeconds()
        val snapshot = ledger.snapshot()
        val rows = JSONArray()
        peers.values.sortedBy { it.name.lowercase(Locale.ROOT) }.forEachIndexed { index, peer ->
            val record = snapshot.records[peer.id]
            val evaluation = peer.space
            val inbound = peer.inbound
            rows.put(JSONObject()
                .put("peerIndex", index)
                .put("platform", peer.platform)
                .put("localPairRole", peer.localRole)
                .put("expectedRemoteRole", remoteRole(peer.localRole))
                .put("bleCentral", BleProtocol.central(peer.platform, peer.localRole))
                .put("lanAuthenticated", peer.online != null)
                .put("wifiAuthenticated", peer.online?.wifi == true)
                .put("bleAuthenticated", peer.ble)
                .put("spacePredicate", peer.predicate)
                .put("lastGateAllowed", evaluation?.let { it.lastProof != null })
                .put("lastGatePredicate", evaluation?.predicate)
                .put("lastGateWallMillis", evaluation?.wallMillis)
                .put("leaseRevision", record?.revision?.toLong())
                .put("leaseValidUntil", record?.validUntil)
                .put("leaseRemainingSeconds", record?.validUntil?.let { (it - now).coerceAtLeast(0) })
                .put("lastInbound", inbound?.let { event -> JSONObject()
                    .put("path", event.path)
                    .put("revision", event.revision)
                    .put("known", event.known)
                    .put("quiet", event.quiet)
                    .put("accepted", event.accepted)
                    .put("spaceAllowed", event.spaceAllowed)
                    .put("reason", event.reason)
                    .put("wallMillis", event.wallMillis)
                    .put("elapsedMillis", event.elapsedMillis)
                })
            )
        }
        return JSONObject()
            .put("started", started)
            .put("enabled", enabled)
            .put("networkScope", networkScope)
            .put("spaceMode", spaceMode)
            .put("lanNetworkAvailable", lan != null)
            .put("lanMedium", lan?.medium)
            .put("activeLeaseCount", ledger.activeCount(now).toInt())
            .put("manualTakeover", snapshot.manualTakeover)
            .put("peers", rows)
            .toString()
    }

    fun discovered(): List<Peer> {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Must read on the main thread" }
        return pairCandidates.mapNotNull { (id, offer) ->
            val service = offer.resolved ?: return@mapNotNull null
            Peer(id, service.serviceName ?: context.getString(R.string.nearby_device), discoveredPlatform(service))
        }.sortedBy { it.name.lowercase(Locale.ROOT) }
    }

    private val tick = object : Runnable {
        override fun run() {
            if (!started) return
            val now = nowSeconds()
            val expired = ledger.expire(now)
            expired.persistIfChanged(::persist)
            if (expired.transition is QuietTransition.Ended) recomputeDemand()
            if (enabled) {
                links.forEach(StateLink::tick)
                peers.values.forEach { it.observeSpace() }
            }
            var removedPending = false
            peers.values.toList().filter { it.pending && pendingExpired(it.pendingExpiresAtMillis, System.currentTimeMillis()) }.forEach { peer ->
                peer.link?.stop()
                peers.remove(peer.id); removedPending = true
            }
            if (removedPending) { persist(); syncBlePeers(); syncDiscovery(); publishPeers() }
            pairTimeout.run()
            main.postDelayed(this, 1000)
        }
    }

    private val pairTimeout = Runnable {
        if (pairing is PairingState.Active && pairingSnapshot() == PairingState.Expired) {
            pairing = PairingState.Expired
            stopPairing(context.getString(R.string.pairing_expired))
        }
    }

    private fun requestWifi() {
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = changed(network)
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = changed(network)
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) = changed(network)
            override fun onLost(network: Network) { main.post {
                if (networkCallback === this && lan?.network == network) setLan(null)
            } }
            private fun changed(network: Network) { main.post {
                if (networkCallback !== this) return@post
                val capabilities = connectivity.getNetworkCapabilities(network) ?: return@post
                val address = connectivity.getLinkProperties(network)?.linkAddresses?.asSequence()?.map(LinkAddress::getAddress)
                    ?.firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isLinkLocalAddress }
                setLan(Lan(network, medium(capabilities), address))
            } }
        }
        networkCallback = callback
        connectivity.requestNetwork(request, callback)
    }

    private fun setLan(next: Lan?) {
        val old = lan
        if (old == next) return
        lan = next
        stopDiscovery()
        if (pairing is PairingState.Active) {
            val reason = when {
                next == null -> R.string.lan_disconnected
                old?.network == next.network && old.medium == next.medium -> R.string.address_changed
                else -> R.string.route_changed
            }
            stopPairing(context.getString(R.string.pairing_canceled_reason, context.getString(reason)))
        }
        links.forEach(StateLink::stop)
        listener.onAudioChanged()
        refreshSpaceAfterProofChange()
        if (next == null) { postStatus(context.getString(R.string.lan_disconnected)); return }
        if (next.address == null) { postStatus(context.getString(R.string.awaiting_address)); return }
        syncDiscovery()
        peers.values.forEach(::startLink)
        postStatus(context.getString(R.string.searching_paired))
    }

    private fun refreshSpaceAfterProofChange() {
        var shouldPersist = false
        peers.values.forEach { peer ->
            peer.observeSpace(reset = true)
            if (!peer.predicate) { ledger.stopResponding(peer.id, nowSeconds()); shouldPersist = true }
        }
        if (shouldPersist) persist()
        links.forEach(StateLink::sendCurrentState)
        blePeers.publish(); publishPeers(); recomputeDemand()
    }

    private fun medium(capabilities: NetworkCapabilities): String? = when {
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
        else -> null
    }

    // One browse per service on this network. A DNS-SD name is only a hint for dialing.
    private fun syncDiscovery() {
        if (audioAddress() == null) return
        if (pairDiscovery == null) Discovery(Service.PAIR).start()
        if (peers.values.any { !it.listens }) {
            if (stateDiscovery == null) Discovery(Service.STATE).start()
        } else searches[Service.STATE]?.stop()
    }

    private fun stopDiscovery() {
        searches.values.toList().forEach(Discovery::stop)
        resolveQueue.clear()
    }

    private inner class Discovery(val service: Service) : NsdManager.DiscoveryListener {
        fun start() {
            searches[service] = this
            try { nsd.discoverServices(service.type, NsdManager.PROTOCOL_DNS_SD, this) }
            catch (_: RuntimeException) { onStartDiscoveryFailed(service.type, -1) }
        }
        fun stop() {
            if (!searches.remove(service, this)) return
            try { nsd.stopServiceDiscovery(this) } catch (_: RuntimeException) { }
            if (service == Service.PAIR) { pairCandidates.clear(); publishPeers() } else advertised.clear()
        }
        override fun onDiscoveryStarted(serviceType: String) = Unit
        override fun onDiscoveryStopped(serviceType: String) = Unit
        override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
        override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) { main.post {
            if (searches[service] !== this) return@post
            stop()
            if (service == Service.PAIR) postStatus(context.getString(R.string.discovery_failed, errorCode), isError = true)
            else links.filter { it.connecting }.forEach(StateLink::retry)
            main.postDelayed(::syncDiscovery, 2000)
        } }
        override fun onServiceFound(info: NsdServiceInfo) { main.post {
            if (searches[service] !== this || info.serviceType != service.type) return@post
            val name = info.serviceName ?: return@post
            if (service == Service.PAIR) {
                val offer = ResolveRequest.Discovery(info, localPairEndpoint(name), pairCandidates[name]?.resolved)
                pairCandidates[name] = offer
                enqueueResolve(offer)
            } else {
                advertised[name] = info
                links.firstOrNull { it.stateServiceName == name }?.dial()
            }
        } }
        override fun onServiceLost(info: NsdServiceInfo) { main.post {
            if (searches[service] !== this) return@post
            val name = info.serviceName ?: return@post
            if (service == Service.PAIR) {
                if (pairCandidates.remove(name)?.resolved != null) publishPeers()
            } else {
                advertised.remove(name)
                links.firstOrNull { it.stateServiceName == name && it.connecting }?.retry()
            }
        } }
    }

    private fun enqueueResolve(request: ResolveRequest) {
        if (request is ResolveRequest.Pair) resolveQueue.addFirst(request) else resolveQueue.addLast(request)
        startNextResolve()
    }

    private fun startNextResolve() {
        if (activeResolve != null || !started) return
        while (resolveQueue.isNotEmpty()) {
            val request = resolveQueue.removeFirst()
            if (!request.isCurrent()) continue
            activeResolve = request
            val timeout = Runnable { finishResolve(request, null, -1) }
            resolveTimeout = timeout
            main.postDelayed(timeout, CONNECT_TIMEOUT_MS)
            try {
                nsd.resolveService(request.query, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) { main.post { finishResolve(request, null, errorCode) } }
                    override fun onServiceResolved(info: NsdServiceInfo) { main.post { finishResolve(request, info, 0) } }
                })
            } catch (_: RuntimeException) { finishResolve(request, null, -2) }
            return
        }
    }

    private fun finishResolve(request: ResolveRequest, resolved: NsdServiceInfo?, errorCode: Int) {
        if (activeResolve !== request) return
        activeResolve = null
        resolveTimeout?.let(main::removeCallbacks); resolveTimeout = null
        if (request.isCurrent()) when (request) {
            is ResolveRequest.Dial -> when {
                resolved == null -> request.failed(context.getString(R.string.refresh_address_failed, errorCode))
                resolved.host == null || resolved.port <= 0 || request.network != lan?.network ->
                    request.failed(context.getString(R.string.search_address_changed))
                else -> connect(request, resolved)
            }
            is ResolveRequest.Discovery -> if (resolved?.host != null && resolved.port > 0) {
                request.resolved = resolved.takeUnless { request.local?.matches(it) == true }
                publishPeers()
            }
        }
        startNextResolve()
    }

    private fun acceptPair(server: ServerSocket) {
        while (!server.isClosed) {
            val socket = try { server.accept() } catch (_: IOException) { break }
            main.post {
                val window = pairingSnapshot() as? PairingState.Waiting
                if (pairAdvertisement?.server !== server || pairSocket != null || pairAttempts >= 3 || window == null) {
                    close(socket)
                    return@post
                }
                pairAttempts++
                pairSocket = socket
                io.execute { pairServerSocket(socket, window) }
            }
        }
    }

    private fun pairServerSocket(socket: Socket, window: PairingState.Waiting) {
        try {
            socket.soTimeout = HANDSHAKE_MS.toInt()
            val start = decodePairing(readFrame(socket.getInputStream()))
            if (start.version != 4 || start.kind != PairingKind.START || start.platform !in platforms) throw IOException(context.getString(R.string.only_v4))
            if (pairingSnapshot() !== window) throw IOException(context.getString(R.string.window_closed))
            val pending = RustPairingResponder(start, window.code, deviceName, "Android", "android", pairingTime()).use { responder ->
                writeFrame(socket.getOutputStream(), encodePairing(responder.offerFrame()))
                val confirm = decodePairing(readFrame(socket.getInputStream()))
                val finish = responder.receiveConfirm(confirm, pairingTime())
                val key = responder.confirmedKey() ?: throw IOException(context.getString(R.string.key_failed))
                val name = start.name ?: throw IOException(context.getString(R.string.no_pair_name))
                val platform = responder.peerPlatform() ?: throw IOException(context.getString(R.string.no_pair_platform))
                writeFrame(socket.getOutputStream(), encodePairing(finish))
                PeerRecord(key, name, platform, "responder")
            }
            main.post { if (pairSocket === socket && pairingSnapshot() === window) installPending(pending) }
        } catch (error: Exception) {
            main.post { if (pairSocket === socket) postStatus(context.getString(R.string.verification_failed, context.errorText(error)), isError = true) }
        } finally {
            close(socket)
            main.post { if (pairSocket === socket) pairSocket = null }
        }
    }

    private fun pairClient(socket: Socket, session: RustPairingInitiator) {
        try {
            socket.soTimeout = HANDSHAKE_MS.toInt()
            writeFrame(socket.getOutputStream(), encodePairing(session.startFrame()))
            val offer = decodePairing(readFrame(socket.getInputStream()))
            val confirm = session.receiveOffer(offer, pairingTime())
            writeFrame(socket.getOutputStream(), encodePairing(confirm))
            val finish = decodePairing(readFrame(socket.getInputStream()))
            val key = session.receiveFinish(finish, pairingTime())
            val peerName = session.peerName() ?: throw IOException(context.getString(R.string.no_pair_name))
            val peerPlatform = session.peerPlatform() ?: throw IOException(context.getString(R.string.no_pair_platform))
            val pending = PeerRecord(key, peerName, peerPlatform, "initiator")
            main.post { if (pairSocket === socket) installPending(pending) }
        } catch (error: Exception) {
            main.post {
                if (pairSocket !== socket) return@post
                pairing = PairingState.Failed
                stopPairing(context.getString(R.string.verification_failed, context.errorText(error)))
            }
        }
    }

    private fun installPending(peer: PeerRecord) {
        if (peers.containsKey(peer.id)) {
            pairing = PairingState.Activated(peer.id); stopPairing(context.getString(R.string.already_paired)); return
        }
        peer.pendingExpiresAtMillis = System.currentTimeMillis() + PENDING_TTL_MS
        peers[peer.id] = peer
        if (!persist()) {
            pairing = PairingState.Failed; peers.remove(peer.id); stopPairing(context.getString(R.string.pending_save_failed)); publishPeers(); return
        }
        pairing = PairingState.Verified(peer.id)
        stopPairing(context.getString(R.string.securing_connection))
        syncDiscovery()
        startLink(peer)
        publishPeers()
    }

    private fun stopPairing(message: String?) {
        if (pairing is PairingState.Active) pairing = PairingState.Cancelled
        resolveQueue.removeIf { it is ResolveRequest.Pair }
        main.removeCallbacks(pairTimeout)
        pairAdvertisement?.stop()
        pairAdvertisement = null
        close(pairSocket); pairSocket = null
        pairInitiator?.close(); pairInitiator = null
        if (message != null) postStatus(message, isError = pairing == PairingState.Failed)
    }

    private fun discoveredPlatform(service: NsdServiceInfo): String {
        val value = service.attributes["platform"] ?: return ""
        val platform = String(value, StandardCharsets.UTF_8)
        return if (platform in platforms) platform else ""
    }

    private fun localPairEndpoint(name: String): LocalPairEndpoint? {
        pairAdvertisement?.let { return it.snapshot() }
        val now = SystemClock.elapsedRealtime()
        recentLocalPairServices.values.removeIf { it.expiresAt <= now }
        return recentLocalPairServices[name.lowercase(Locale.ROOT)]
    }

    private fun localAddressesForNetwork(): Set<InetAddress> {
        val addresses = HashSet<InetAddress>()
        lan?.address?.let(addresses::add)
        val properties = lan?.network?.let(connectivity::getLinkProperties)
        properties?.linkAddresses?.map(LinkAddress::getAddress)?.filterNot(InetAddress::isLoopbackAddress)?.forEach(addresses::add)
        return addresses
    }

    private fun startLink(peer: PeerRecord) {
        val path = lan ?: return
        if (peers[peer.id] !== peer || peer.link != null) return
        StateLink(peer, path, path.address ?: return).apply { peer.link = this; start() }
    }

    private fun activate(peer: PeerRecord): Boolean {
        val deadline = peer.pendingExpiresAtMillis
        peer.pendingExpiresAtMillis = 0
        assignAudioPorts()
        if (!persist()) {
            peer.directAudioPort = null
            peer.pendingExpiresAtMillis = deadline
            postStatus(context.getString(R.string.pairing_save_retry), isError = true)
            return false
        }
        postStatus(context.getString(R.string.verified_both))
        pairing = pairing.activate(peer.id)
        syncBlePeers()
        return true
    }

    private fun receiveBleUpdate(peerId: String, update: PeerUpdate): PeerAck {
        val peer = peers[peerId]
        require(peer != null && !peer.pending) { context.getString(R.string.unknown_ble_device) }
        return acceptRemoteUpdate(peer, update, "ble")
    }

    private fun acceptRemoteUpdate(peer: PeerRecord, update: PeerUpdate, path: String): PeerAck {
        val now = nowSeconds()
        val allowed = peer.allows(now)
        val accepted = if (allowed) update else signUpdate(update.origin, update.revision, false, true, update.validUntil, null, peer.key)
        val change = ledger.acceptPersisted(accepted, peer.id, remoteRole(peer.localRole), peer.key, now, ::persist)
        val reason = when {
            change == null -> "storageFailed"
            !enabled -> "paused"
            !allowed -> "outsideSpace"
            !change.accepted -> "ledgerRejected"
            !update.known -> "remoteStateUnknown"
            else -> "accepted"
        }
        peer.inbound = InboundUpdate(
            path, update.revision.toLong(), update.known, update.quiet, change?.accepted == true, allowed, reason,
            System.currentTimeMillis(), SystemClock.elapsedRealtime(),
        )
        if (change == null) return signAck(peer.localRole, update.revision, update.quiet, reason, null, peer.key)
        val volumeResult = dispatchDemand(true)
        val result = when {
            !allowed -> reason
            !volumeResult.isNullOrEmpty() -> volumeResult
            !update.known -> "unknown"
            update.quiet -> "applied"
            else -> "restored"
        }
        return signAck(peer.localRole, update.revision, update.quiet, result, null, peer.key)
    }

    private fun localUpdateFor(peerId: String): PeerUpdate {
        val peer = peers[peerId]
        require(started && peer != null && !peer.pending) { context.getString(R.string.ble_device_unavailable) }
        return localUpdate(peer)
    }

    private fun localUpdate(peer: PeerRecord): PeerUpdate {
        localRevision = maxOf(localRevision + 1uL, System.currentTimeMillis().toULong())
        val now = nowSeconds()
        val update = localUpdate(peer.localRole, localRevision, peer.space.activity(localRecording, now), now, null, peer.key)
        check(persist()) { context.getString(R.string.status_save_failed) }
        return update
    }

    private fun syncBlePeers() {
        val active = peers.values.filterNot(PeerRecord::pending).map { BlePeers.Peer(it.id, it.key, it.platform, it.localRole) }
        blePeers.setPeers(active)
    }

    private fun recomputeDemand() { dispatchDemand(false) }

    private fun dispatchDemand(force: Boolean): String? {
        val quiet = enabled && ledger.activeCount(nowSeconds()) > 0u
        val manual = ledger.snapshot().manualTakeover
        val demand = quiet to manual
        if (!force && demand == lastDemand) return null
        lastDemand = demand
        return listener.onDemand(quiet, manual)
    }

    private fun publishPeers() = listener.onPeersChanged()
    private fun postStatus(status: String, isError: Boolean = false) = main.post { listener.onStatus(status, isError) }
    private fun runMain(action: () -> Unit) { if (Looper.myLooper() == Looper.getMainLooper()) action() else main.post(action) }
    private fun logFailure(stage: String, error: Exception) { Log.w(LOG_TAG, "$stage failed (${error.javaClass.simpleName})") }

    private fun restore() {
        val encoded = secureStore.read() ?: return
        val root = JSONObject(String(encoded, StandardCharsets.UTF_8))
        deviceName = root.optString("name", deviceName)
        localRevision = root.optString("localRevision", "0").toULong()
        var expiredPending = false
        val array = root.optJSONArray("peers")
        if (array != null) for (index in 0 until array.length()) {
            val item = array.getJSONObject(index)
            val key = Base64.getDecoder().decode(item.getString("key"))
            val role = item.getString("role")
            val platform = item.getString("platform")
            if (key.size != 32 || role !in setOf("initiator", "responder") || platform !in platforms) throw JSONException(context.getString(R.string.invalid_record))
            val pending = item.optBoolean("pending", false)
            val expiresAt = item.optLong("pendingExpiresAtMillis", 0)
            if (pending && pendingExpired(expiresAt, System.currentTimeMillis())) { expiredPending = true; continue }
            val peer = PeerRecord(key, item.getString("name"), platform, role).apply {
                pendingExpiresAtMillis = if (pending) expiresAt else 0
                if (!pending) {
                    if (item.optBoolean("microphoneShared")) shared += AudioKind.MICROPHONE
                    if (platform == "mac") {
                        if (item.optBoolean("speakerShared")) shared += AudioKind.SPEAKER
                        directAudioPort = item.optInt("directAudioPort").takeIf { it in 42470..49150 && it % 2 == 0 }
                    }
                }
            }
            if (peer.id != item.getString("id")) throw JSONException(context.getString(R.string.invalid_id))
            peers[peer.id] = peer
        }
        assignAudioPorts()
        ledger.restoreFrom(root, nowSeconds())
        if (expiredPending) persist()
    }

    private fun persist(): Boolean = try {
        val root = JSONObject()
            .put("name", deviceName)
            .put("localRevision", localRevision.toString())
        val array = JSONArray()
        peers.values.forEach { peer ->
            array.put(JSONObject()
                .put("id", peer.id).put("name", peer.name).put("platform", peer.platform)
                .put("role", peer.localRole).put("key", Base64.getEncoder().encodeToString(peer.key))
                .put("pending", peer.pending).put("pendingExpiresAtMillis", peer.pendingExpiresAtMillis)
                .put("microphoneShared", AudioKind.MICROPHONE in peer.shared)
                .put("speakerShared", AudioKind.SPEAKER in peer.shared)
                .put("directAudioPort", peer.directAudioPort))
        }
        root.put("peers", array)
        val records = JSONObject()
        val snapshot = ledger.snapshot()
        snapshot.records.forEach { (id, record) ->
            records.put(id, JSONObject()
                .put("revision", record.revision.toString())
                .put("validUntil", record.validUntil ?: JSONObject.NULL))
        }
        root.put("ledger", JSONObject().put("records", records).put("manualTakeover", snapshot.manualTakeover))
        secureStore.write(root.toString().toByteArray(StandardCharsets.UTF_8))
        true
    } catch (error: Exception) {
        postStatus(context.getString(R.string.pairing_save_failed, context.errorText(error)), isError = true)
        false
    }

    private fun saveQuietly() { if (peers.isNotEmpty()) persist() }
    private fun close(closeable: Closeable?) { try { closeable?.close() } catch (_: IOException) { } }
    private fun pairingTime() = nowSeconds().toDouble()
    private fun nowSeconds() = System.currentTimeMillis() / 1000L
    private fun remoteRole(role: String) = if (role == "initiator") "responder" else "initiator"

    private fun cleanName(value: String?, fallback: String, maxBytes: Int): String {
        val source = value.orEmpty()
        val filtered = buildString {
            source.codePoints().forEach { cp ->
                if (!Character.isISOControl(cp) && Character.getType(cp) != Character.FORMAT.toInt()) appendCodePoint(cp)
            }
        }
        var result = filtered.trim()
        while (result.toByteArray(StandardCharsets.UTF_8).size > maxBytes) {
            result = result.substring(0, result.offsetByCodePoints(result.length, -1))
        }
        return result.ifEmpty { fallback }
    }

    private fun fingerprint(key: ByteArray): String = sha256(key).take(8).joinToString("") { "%02x".format(Locale.ROOT, it.toInt() and 255) }

    private fun readFrame(input: InputStream): String {
        val bytes = ByteArrayOutputStream()
        while (true) {
            val value = input.read()
            if (value == -1) throw IOException(context.getString(R.string.closed))
            if (value == '\n'.code) return bytes.toByteArray().decodeToString(throwOnInvalidSequence = true)
            if (bytes.size() >= MAX_LINE) throw IOException(context.getString(R.string.message_too_large))
            bytes.write(value)
        }
    }

    private fun writeFrame(output: OutputStream, line: String) {
        val data = line.toByteArray(StandardCharsets.UTF_8)
        if (data.size > MAX_LINE) throw IOException(context.getString(R.string.message_too_large))
        output.write(data); output.write('\n'.code); output.flush()
    }

    private inner class PeerRecord(key: ByteArray, name: String, val platform: String, val localRole: String) {
        val key = key.clone()
        val id = fingerprint(key)
        val listens = localRole == "initiator"
        var name = cleanName(name, platform, 128)
        var pendingExpiresAtMillis = 0L
        val pending get() = pendingExpiresAtMillis != 0L
        var link: StateLink? = null
        val online get() = link?.online
        val ble get() = blePeers.isVerified(id)
        val predicate get() = spacePredicate(spaceMode == "nearbyAndWiFi", ble,
            networkScopeAllows(networkScope != "lan", online != null, online?.wifi == true))
        var space: SpaceEvidence? = null
        var inbound: InboundUpdate? = null

        fun allows(now: Long) = space?.allows(now) == true

        fun observeSpace(reset: Boolean = false) {
            space = if (enabled && !pending) SpaceEvidence.observe(if (reset) null else space, predicate, System.currentTimeMillis()) else null
        }

        fun linkChanged() {
            observeSpace()
            link?.sendCurrentState()
            blePeers.publish()
            publishPeers()
            recomputeDemand()
        }

        var shared = emptySet<AudioKind>()
        var directAudioPort: Int? = null
    }

    private sealed class ResolveRequest(val query: NsdServiceInfo) {
        class Discovery(query: NsdServiceInfo, val local: LocalPairEndpoint?, var resolved: NsdServiceInfo?) : ResolveRequest(query)
        sealed class Dial(query: NsdServiceInfo, val network: Network) : ResolveRequest(query)
        class Pair(query: NsdServiceInfo, network: Network, val initiator: RustPairingInitiator) : Dial(query, network)
        class Link(query: NsdServiceInfo, val link: StateLink) : Dial(query, link.path.network)
    }

    private fun ResolveRequest.isCurrent() = when (this) {
        // A lost or re-advertised name invalidates even a lookup already in flight.
        is ResolveRequest.Discovery -> pairCandidates[query.serviceName] === this
        is ResolveRequest.Pair -> initiator === pairInitiator
        is ResolveRequest.Link -> link.connecting
    }

    private fun LocalPairEndpoint.matches(service: NsdServiceInfo?) = service != null && matches(service.host, service.port)

    // Only the main thread changes phases. Workers post results with the original socket.
    private inner class StateLink(val peer: PeerRecord, val path: Lan, val address: InetAddress) {
        val stateServiceName = serviceName(peer.key)
        private val writer = Executors.newSingleThreadExecutor { task -> Thread(task, "shenglin-peer-writer").apply { isDaemon = true } }
        private var server: ServerSocket? = null
        private var registration: Closeable? = null
        private var phase: LinkPhase = LinkPhase.Waiting
        val online get() = phase as? LinkPhase.Online

        fun start() {
            try {
                if (peer.listens) startServer() else dial()
            } catch (error: Exception) {
                postStatus(context.getString(R.string.lan_listen_failed, context.errorText(error)), isError = true)
                retry()
            }
        }

        private fun detach() {
            if (peer.link !== this) return
            peer.link = null
            registration?.close()
            close(server)
        }

        fun stop() {
            detach()
            close(phase.socket)
            phase = LinkPhase.Closed
            writer.shutdownNow()
        }

        fun drain(completion: () -> Unit) {
            detach()
            phase = LinkPhase.Draining(phase.socket)
            writer.execute { main.post(completion) }
        }

        fun retry() {
            stop()
            main.postDelayed({ startLink(peer) }, 2000)
        }

        private fun startServer() {
            val listener = ServerSocket()
            server = listener
            listener.reuseAddress = true
            listener.bind(java.net.InetSocketAddress(address, 0))
            fun advertiseState() {
                registration = nsd.advertise(stateServiceName, Service.STATE.type, listener.localPort) { code ->
                    postStatus(context.getString(R.string.lan_register_failed, code), isError = true)
                    registration?.close()
                    main.postDelayed({ if (peer.link === this) advertiseState() }, 2000)
                }
            }
            advertiseState()
            io.execute {
                while (!listener.isClosed) {
                    val candidate = try { listener.accept() } catch (_: IOException) { break }
                    if (candidate.inetAddress.isLoopbackAddress || candidate.localAddress != address) close(candidate)
                    else main.post { if (phase == LinkPhase.Waiting) attach(candidate) else close(candidate) }
                }
            }
        }

        fun dial() {
            if (peer.listens || phase != LinkPhase.Waiting) return
            val info = advertised[stateServiceName] ?: return
            phase = LinkPhase.Connecting
            enqueueResolve(ResolveRequest.Link(info, this))
        }

        val connecting get() = phase == LinkPhase.Connecting

        fun attach(socket: Socket) {
            val handshake = LinkPhase.Handshake(socket)
            phase = handshake
            main.postDelayed({ if (phase === handshake) disconnect(socket) }, CONNECT_TIMEOUT_MS)
            io.execute { readLoop(socket) }
        }

        private fun readLoop(socket: Socket) {
            try {
                val session = StateSession(peer.key, peer.localRole, remoteRole(peer.localRole), path.medium)
                try {
                    val challenge = session.challenge()
                    main.post { if (phase.accepts(socket)) send(socket, challenge) }
                    val input = socket.getInputStream()
                    while (!socket.isClosed) {
                        val event = session.receive(readFrame(input), nowSeconds(), SystemClock.elapsedRealtime())
                        main.post { if (phase.accepts(socket)) receive(socket, session, event) }
                    }
                } finally {
                    // All events and outbound calls using this session finish before it is released.
                    main.post { disconnect(socket); session.close() }
                }
            } catch (error: Exception) {
                logFailure("state-read", error)
                main.post { disconnect(socket) }
            }
        }

        private fun receive(socket: Socket, session: StateSession, event: StateEvent) {
            when (event) {
                is StateEvent.Reply -> send(socket, event.line)
                is StateEvent.Connected -> {
                    if (peer.pending && !activate(peer)) { retry(); return }
                    phase = LinkPhase.Online(socket, session, event.wifi)
                    sendCurrentName()
                    peer.linkChanged()
                }
                is StateEvent.Name -> if (peer.name != event.name) {
                    peer.name = event.name
                    persist()
                    publishPeers()
                }
                is StateEvent.Update -> {
                    val ack = acceptRemoteUpdate(peer, event.update, "lan")
                    transmit { stateAck(ack) }
                }
                is StateEvent.Ack -> Unit
            }
        }

        fun tick() {
            val current = online ?: return
            when (current.session.nextAction(SystemClock.elapsedRealtime())) {
                StateAction.Disconnect -> disconnect(current.socket)
                is StateAction.Renew -> sendCurrentState()
                is StateAction.Wait -> Unit
            }
        }

        fun sendCurrentState() = transmit { it.update(localUpdate(peer), SystemClock.elapsedRealtime()) }
        fun sendCurrentName() = transmit { it.name(deviceName) }

        private fun transmit(frame: (StateSession) -> String?) {
            val current = online ?: return
            try { frame(current.session)?.let { send(current.socket, it) } }
            catch (error: Exception) { logFailure("state-build", error); disconnect(current.socket) }
        }

        private fun send(socket: Socket, frame: String) {
            writer.execute {
                try { writeFrame(socket.getOutputStream(), frame) }
                catch (error: Exception) { logFailure("state-write", error); main.post { disconnect(socket) } }
            }
        }

        private fun disconnect(socket: Socket) {
            if (!phase.accepts(socket)) return
            val verified = online != null
            close(socket)
            if (peer.listens) phase = LinkPhase.Waiting else retry()
            if (verified) peer.linkChanged()
        }
    }
}

internal fun DemandLedger.restoreFrom(root: JSONObject, now: Long) {
    val ledger = root.optJSONObject("ledger")
    val source = ledger ?: root.optJSONObject("revisions") ?: return
    val rows = ledger?.optJSONObject("records")
    if (rows == null) {
        // Both older layouts only retained revision counters. The ledger also carried non-string metadata.
        val ids = source.keys().asSequence().filter { ledger == null || source.opt(it) is String }
        loadSnapshot(LedgerSnapshot(ids.associateWith { DemandRecord(source.getString(it).toULong(), null) }, false))
        return
    }
    val saved = rows.keys().asSequence().associateWith { id ->
        val row = rows.getJSONObject(id)
        val expiry = if (row.isNull("validUntil")) null else row.getLong("validUntil")
        DemandRecord(row.getString("revision").toULong(), expiry)
    }
    restore(LedgerSnapshot(saved, source.optBoolean("manualTakeover", false)), now)
}
