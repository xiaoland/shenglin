package local.shenglin

import local.shenglin.transport.PeerTransport.Peer
import local.shenglin.transport.PairingState
import android.Manifest
import android.content.*
import android.content.pm.PackageManager
import android.os.*
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.outlined.List
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp

class MainActivity : ComponentActivity() {
    private var service by mutableStateOf<PeerService?>(null)
    private val notificationPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }
    private val microphonePermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) toggleMicrophone(true) else permissionMessage = getString(R.string.mic_permission_denied)
    }
    private val bluetoothPermissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { service?.refreshBluetooth() }
    private var permissionMessage by mutableStateOf<String?>(null)
    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) { service = (binder as PeerService.LocalBinder).service() }
        override fun onServiceDisconnected(name: ComponentName) { service = null }
    }
    override fun attachBaseContext(base: Context) = super.attachBaseContext(AppLanguage.localized(base))
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        bindService(Intent(this, PeerService::class.java), connection, BIND_AUTO_CREATE)
        setContent {
            MaterialTheme(colorScheme = lightColorScheme(primary = Color(0xFF065E6E), secondary = Color(0xFF47676C), tertiary = Color(0xFF535F7D))) {
                val current = service
                val state = current?.state?.collectAsState()?.value ?: ServiceUiState()
                ShenglinApp(state, current, getSharedPreferences("preferences", MODE_PRIVATE), ::toggleEnabled, ::toggleMicrophone, ::toggleSpeaker, ::requestBluetooth)
                permissionMessage?.let { message ->
                    AlertDialog(onDismissRequest = { permissionMessage = null }, title = { Text(getString(R.string.permissions)) }, text = { Text(message) },
                        confirmButton = { TextButton(onClick = { permissionMessage = null }) { Text(getString(R.string.ok)) } })
                }
            }
        }
    }
    override fun onStart() {
        super.onStart()
        // A microphone foreground service must be started while the activity is visible.
        val saved = getSharedPreferences("preferences", MODE_PRIVATE)
        if (saved.getBoolean("enabled", false) || saved.getBoolean("receiveAudio", false) ||
            saved.getBoolean("shareAudioInput", false) && checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            startForegroundService(Intent(this, PeerService::class.java).setAction("RESTORE"))
        }
    }

    private fun toggleEnabled(enabled: Boolean) {
        if (enabled) {
            if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
            startForegroundService(Intent(this, PeerService::class.java))
        } else service?.pause()
    }
    private fun toggleMicrophone(enabled: Boolean) {
        if (!enabled) { service?.stopMicrophone(); return }
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            microphonePermission.launch(Manifest.permission.RECORD_AUDIO); return
        }
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        startForegroundService(Intent(this, PeerService::class.java).setAction("START_MICROPHONE"))
    }
    private fun toggleSpeaker(enabled: Boolean) {
        if (!enabled) { service?.stopSpeaker(); return }
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        startForegroundService(Intent(this, PeerService::class.java).setAction("START_SPEAKER"))
    }
    private fun requestBluetooth() {
        val permissions = if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
        else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        val missing = permissions.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isNotEmpty()) bluetoothPermissions.launch(missing.toTypedArray())
        else {
            service?.refreshBluetooth()
            permissionMessage = getString(R.string.bluetooth_granted)
        }
    }
    override fun onDestroy() { unbindService(connection); super.onDestroy() }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun ShenglinApp(state: ServiceUiState, service: PeerService?, prefs: SharedPreferences, toggle: (Boolean) -> Unit, microphone: (Boolean) -> Unit, speaker: (Boolean) -> Unit, bluetooth: () -> Unit) {
    val context = LocalContext.current
    val focus = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var page by rememberSaveable { mutableStateOf("home") }
    if (page == "add" && service != null) {
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        DisposableEffect(service, lifecycle) {
            val observer = object : DefaultLifecycleObserver {
                override fun onStart(owner: LifecycleOwner) = service.setAddingDevice(true)
                override fun onStop(owner: LifecycleOwner) = service.setAddingDevice(false)
            }
            lifecycle.addObserver(observer)
            onDispose {
                lifecycle.removeObserver(observer)
                service.setAddingDevice(false)
            }
        }
    }
    var parentPage by rememberSaveable { mutableStateOf("devices") }
    var detailId by rememberSaveable { mutableStateOf<String?>(null) }
    var pairId by rememberSaveable { mutableStateOf<String?>(null) }
    var code by rememberSaveable { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var forget by remember { mutableStateOf<Peer?>(null) }
    fun act(action: () -> Unit) { try { action() } catch (failure: Exception) { error = context.errorText(failure) } }
    fun openChild(child: String) { parentPage = page; page = child }
    fun back() {
        if (page == "add" && state.pairing is PairingState.Active) service?.cancelPairing()
        page = parentPage; detailId = null
    }
    LaunchedEffect(page, pairId) { focus.clearFocus(); keyboard?.hide() }
    val nested = page in listOf("add", "detail", "diagnostics")
    BackHandler(nested) { back() }
    PageScaffold(if (page == "detail") "detail/$detailId" else page,
        topBar = {
            TopAppBar(title = { Text(when (page) { "home" -> context.getString(R.string.app_name); "devices" -> context.getString(R.string.devices); "settings" -> context.getString(R.string.coordination_settings); "add" -> context.getString(R.string.add_device); "detail" -> context.getString(R.string.device_details); else -> context.getString(R.string.activity_details) }) },
                navigationIcon = { if (nested) IconButton(onClick = { back() }) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, context.getString(R.string.back)) } },
                actions = { if (page == "devices" && state.peers.isNotEmpty()) IconButton(onClick = { openChild("add") }) { Icon(Icons.Outlined.Add, context.getString(R.string.add_device)) } })
        },
        bottomBar = {
            if (!nested) NavigationBar {
                listOf(Triple("home", context.getString(R.string.home), Icons.Outlined.Home), Triple("devices", context.getString(R.string.devices), Icons.AutoMirrored.Outlined.List), Triple("settings", context.getString(R.string.settings), Icons.Outlined.Settings)).forEach { (id, label, icon) ->
                    NavigationBarItem(selected = page == id, onClick = { page = id }, icon = { Icon(icon, null) }, label = { Text(label) })
                }
            }
        },
    ) { padding ->
        LazyColumn(Modifier.fillMaxSize().padding(padding), contentPadding = PaddingValues(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            when (page) {
                "home" -> {
                    item {
                        Card(Modifier.fillMaxWidth()) { Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                                Column(Modifier.weight(1f)) { Text(context.getString(R.string.auto_coordination), style = MaterialTheme.typography.titleLarge); Text(if (state.enabled) context.getString(R.string.enabled) else context.getString(R.string.paused), style = MaterialTheme.typography.bodyMedium) }
                                Switch(state.enabled, onCheckedChange = toggle, enabled = service != null, modifier = Modifier.semantics { contentDescription = context.getString(R.string.auto_coordination) })
                            }
                            Text(when { !state.enabled -> context.getString(R.string.auto_description); state.recording == true -> context.getString(R.string.recording_here); state.recording == null -> context.getString(R.string.recording_unknown); else -> context.getString(R.string.idle) }, style = MaterialTheme.typography.titleMedium)
                            Text(state.volumeStatus)
                        } }
                    }
                    item { Text(context.getString(R.string.sharing_scope), style = MaterialTheme.typography.bodySmall) }
                    item {
                        Card(Modifier.fillMaxWidth()) { Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Text(context.getString(R.string.share_mic), Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                                Switch(state.microphoneEnabled, onCheckedChange = microphone, enabled = service != null,
                                    modifier = Modifier.semantics { contentDescription = context.getString(R.string.share_mic) })
                            }
                            var expanded by remember { mutableStateOf(false) }
                            val selected = state.inputIDs
                            val summary = selected?.let { ids ->
                                ids.joinToString { state.inputs[it] ?: context.getString(R.string.mic_unavailable) }
                                    .ifEmpty { context.getString(R.string.no_inputs_selected) }
                            } ?: context.getString(R.string.all_microphones)
                            Box {
                                TextButton(onClick = { expanded = true }) {
                                    Text(context.getString(R.string.input_source, summary))
                                    Icon(Icons.Outlined.ArrowDropDown, null)
                                }
                                DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
                                    DropdownMenuItem(text = { Text(context.getString(R.string.all_microphones)) },
                                        modifier = Modifier.semantics { role = Role.Checkbox; toggleableState = ToggleableState(selected == null) },
                                        leadingIcon = { Checkbox(selected == null, null) },
                                        onClick = { service?.selectMicrophones(if (selected == null) emptySet() else null) })
                                    val checked = selected ?: state.inputs.keys
                                    (state.inputs.keys + checked).forEach { id ->
                                        DropdownMenuItem(text = { Text(state.inputs[id] ?: context.getString(R.string.mic_unavailable)) },
                                            modifier = Modifier.semantics { role = Role.Checkbox; toggleableState = ToggleableState(id in checked) },
                                            leadingIcon = { Checkbox(id in checked, null) },
                                            onClick = { service?.selectMicrophones(if (id in checked) checked - id else checked + id) })
                                    }
                                }
                            }
                            if (summary != state.microphoneStatus) Text(state.microphoneStatus)
                            if (state.needsPermission) TextButton(onClick = { microphone(true) }) { Text(context.getString(R.string.permissions)) }
                        } }
                    }
                    item {
                        Card(Modifier.fillMaxWidth()) { Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Text(context.getString(R.string.use_as_speaker), Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                                Switch(state.speakerEnabled, onCheckedChange = speaker, enabled = service != null,
                                    modifier = Modifier.semantics { contentDescription = context.getString(R.string.use_as_speaker) })
                            }
                            Text(state.speakerStatus)
                        } }
                    }
                    item {
                        val eligible = state.peers.count { it.spaceEligible }
                        ListItem(headlineContent = { Text(if (state.peers.isEmpty()) context.getString(R.string.add_first) else context.getString(R.string.paired_count, state.peers.size)) },
                            supportingContent = { Text(if (state.peers.isEmpty()) context.getString(R.string.supported_devices) else context.getString(R.string.eligible_count, eligible)) },
                            trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) }, modifier = Modifier.clickable { if (state.peers.isEmpty()) openChild("add") else page = "devices" })
                    }
                    if (state.statusIsError) item {
                        OutlinedCard { Column(Modifier.padding(16.dp)) { Text(state.status); TextButton(onClick = { openChild("diagnostics") }) { Text(context.getString(R.string.view_details)) } } }
                    }
                    item { OutlinedButton(onClick = { service?.restoreNow() }, Modifier.fillMaxWidth(), enabled = service != null) { Icon(Icons.Outlined.Refresh, null); Spacer(Modifier.width(8.dp)); Text(context.getString(R.string.restore_now)) } }
                }
                "devices" -> {
                    if (state.peers.isEmpty()) item { Text(context.getString(R.string.no_devices_yet), style = MaterialTheme.typography.titleLarge); Text(context.getString(R.string.add_instructions)) }
                    items(state.peers, key = { it.id }) { peer ->
                        OutlinedCard(onClick = { detailId = peer.id; openChild("detail") }, modifier = Modifier.fillMaxWidth()) {
                            ListItem(headlineContent = { Text(peer.name) }, supportingContent = { Text("${context.platform(peer.platform)} · ${if (peer.spaceEligible) context.getString(R.string.proximity_met) else context.getString(R.string.waiting_proximity)}") }, trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) })
                        }
                    }
                    if (state.peers.isEmpty()) item { Button(onClick = { openChild("add") }, Modifier.fillMaxWidth()) { Icon(Icons.Outlined.Add, null); Spacer(Modifier.width(8.dp)); Text(context.getString(R.string.add_device)) } }
                }
                "detail" -> {
                    val peer = state.peers.firstOrNull { it.id == detailId }
                    if (peer == null) item { Text(context.getString(R.string.device_unpaired)); TextButton(onClick = { page = "devices" }) { Text(context.getString(R.string.back_to_devices)) } }
                    else {
                        item { Text(peer.name, style = MaterialTheme.typography.headlineSmall); Text(context.platform(peer.platform)) }
                        item { InfoCard(context.getString(R.string.connection), context.connectionText(peer)); Text(if (peer.spaceEligible) context.getString(R.string.proximity_ready) else context.getString(R.string.proximity_pending), style = MaterialTheme.typography.bodyMedium) }
                        peer.directAudioPort?.let { port ->
                            item {
                                Text(context.getString(R.string.direct_ports, port, port + 1),
                                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        item { OutlinedButton(onClick = { forget = peer }, Modifier.fillMaxWidth()) { Text(context.getString(R.string.unpair), color = MaterialTheme.colorScheme.error) } }
                    }
                }
                "add" -> {
                    item { Text(context.getString(R.string.enter_here_elsewhere), style = MaterialTheme.typography.titleMedium) }
                    item {
                        OutlinedCard(Modifier.fillMaxWidth()) { Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            val pairing = state.pairing
                            if (pairing is PairingState.Waiting) {
                                Text(pairing.code, style = MaterialTheme.typography.displaySmall, fontFamily = FontFamily.Monospace)
                                Text(context.getString(R.string.code_instructions, prefs.getString("name", Build.MODEL)))
                                TextButton(onClick = { service?.cancelPairing() }) { Text(context.getString(R.string.cancel_code)) }
                            } else Button(onClick = { act { service?.beginPairing() } }, enabled = service != null) { Text(context.getString(R.string.show_code)) }
                            context.pairingMessage(pairing)?.let { Text(it, color = if (pairing == PairingState.Failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant) }
                        } }
                    }
                    item { Text(context.getString(R.string.enter_peer_code), style = MaterialTheme.typography.titleMedium); Text(context.getString(R.string.show_code_instructions)) }
                    items(state.discovered, key = { it.id }) { peer ->
                        OutlinedCard(onClick = { pairId = peer.id; code = "" }, enabled = service != null, modifier = Modifier.fillMaxWidth()) {
                            ListItem(headlineContent = { Text(peer.name) }, supportingContent = { Text(context.platform(peer.platform)) }, trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) })
                        }
                    }
                    if (state.discovered.isEmpty()) item { Text(context.getString(R.string.none_discovered), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                }
                "settings" -> item { SettingsContent(prefs, service, bluetooth) { openChild("diagnostics") } }
                "diagnostics" -> {
                    item { InfoCard(context.getString(R.string.device_connections), state.connectionSummary().resolve(context), context.getString(R.string.last_event, state.status)) }
                    item { InfoCard(context.getString(R.string.recording_status), when (state.recording) { true -> context.getString(R.string.recording); false -> context.getString(R.string.idle); null -> context.getString(R.string.unknown_protected) }) }
                    item { InfoCard(context.getString(R.string.microphone_sharing), state.microphoneStatus) }
                    item { InfoCard(context.getString(R.string.remote_speaker), state.speakerStatus) }
                    item { InfoCard(context.getString(R.string.last_volume), state.volumeStatus) }
                    item { Text(context.getString(R.string.recording_details), style = MaterialTheme.typography.bodySmall) }
                }
            }
        }
    }
    val selected = state.discovered.firstOrNull { it.id == pairId }
    if (pairId != null) AlertDialog(onDismissRequest = { pairId = null }, title = { Text(context.getString(R.string.pair_with, selected?.name ?: context.getString(R.string.unknown_device))) },
        text = { OutlinedTextField(code, onValueChange = { code = it.filter { digit -> digit in '0'..'9' }.take(6) }, label = { Text(context.getString(R.string.peer_code)) }, singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword)) },
        confirmButton = { TextButton(enabled = code.length == 6 && selected != null, onClick = { val id = pairId!!; act { service?.pair(id, code) }; pairId = null }) { Text(context.getString(R.string.verify_add)) } },
        dismissButton = { TextButton(onClick = { pairId = null }) { Text(context.getString(R.string.cancel)) } })
    forget?.let { peer -> AlertDialog(onDismissRequest = { forget = null }, title = { Text(context.getString(R.string.unpair_name, peer.name)) }, text = { Text(context.getString(R.string.unpair_warning)) },
        confirmButton = { TextButton(onClick = {
            forget = null
            act {
                checkNotNull(service) { context.getString(R.string.connection_not_ready) }.forget(peer.id)
                page = "devices"
            }
        }) { Text(context.getString(R.string.unpair)) } }, dismissButton = { TextButton(onClick = { forget = null }) { Text(context.getString(R.string.keep)) } }) }
    error?.let { message -> AlertDialog(onDismissRequest = { error = null }, title = { Text(context.getString(R.string.action_failed)) }, text = { Text(message) }, confirmButton = { TextButton(onClick = { error = null }) { Text(context.getString(R.string.ok)) } }) }
}

@Composable private fun PageScaffold(
    page: String,
    topBar: @Composable () -> Unit,
    bottomBar: @Composable () -> Unit,
    content: @Composable (PaddingValues) -> Unit,
) {
    rememberSaveableStateHolder().SaveableStateProvider(page) {
        Scaffold(topBar = topBar, bottomBar = bottomBar, content = content)
    }
}

@Composable private fun SettingsContent(prefs: SharedPreferences, service: PeerService?, bluetooth: () -> Unit, diagnostics: () -> Unit) {
    val context = LocalContext.current
    var target by remember { mutableFloatStateOf(prefs.getInt("target", 20).toFloat()) }
    var scope by remember { mutableStateOf(prefs.getString("networkScope", "wifi")!!) }
    var space by remember { mutableStateOf(prefs.getString("space", "nearbyOrWiFi")!!) }
    var name by rememberSaveable { mutableStateOf(prefs.getString("name", Build.MODEL)!!) }
    var savedName by remember { mutableStateOf(prefs.getString("name", Build.MODEL)!!) }
    val validName = name.trim().let { it.isNotEmpty() && it.codePointCount(0, it.length) <= 40 }
    Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
        LanguagePicker()
        HorizontalDivider()
        Text(context.getString(R.string.when_others_record), style = MaterialTheme.typography.titleMedium)
        Text(context.getString(R.string.volume_limit, target.toInt()))
        Slider(target, onValueChange = { target = it }, onValueChangeFinished = { service?.setTarget(target.toInt()) }, valueRange = 0f..50f, steps = 49,
            modifier = Modifier.semantics { contentDescription = context.getString(R.string.volume_limit_label, target.toInt()) })
        Text(context.getString(R.string.volume_explanation), style = MaterialTheme.typography.bodySmall)
        HorizontalDivider()
        Text(context.getString(R.string.proximity), style = MaterialTheme.typography.titleMedium)
        Text(context.getString(R.string.network), style = MaterialTheme.typography.labelLarge)
        Choice(context.getString(R.string.same_wifi), scope == "wifi") { scope = "wifi"; service?.setNetworkScope(scope) }
        Choice(context.getString(R.string.same_lan), scope == "lan", context.getString(R.string.wired_allowed)) { scope = "lan"; service?.setNetworkScope(scope) }
        Text(context.getString(R.string.combine_bluetooth), style = MaterialTheme.typography.labelLarge)
        Choice(context.getString(R.string.either_required), space == "nearbyOrWiFi") { space = "nearbyOrWiFi"; service?.setSpace(space) }
        Choice(context.getString(R.string.both_required), space == "nearbyAndWiFi") { space = "nearbyAndWiFi"; service?.setSpace(space) }
        Text(context.getString(R.string.network_explanation), style = MaterialTheme.typography.bodySmall)
        OutlinedButton(onClick = bluetooth, Modifier.fillMaxWidth()) { Text(context.getString(R.string.check_bluetooth)) }
        HorizontalDivider()
        OutlinedTextField(name, onValueChange = { name = it }, label = { Text(context.getString(R.string.this_device_name)) }, singleLine = true,
            supportingText = { Text(if (validName) context.getString(R.string.name_visible) else context.getString(R.string.name_length)) }, isError = !validName, modifier = Modifier.fillMaxWidth())
        Button(onClick = { name = name.trim(); service?.setName(name); savedName = name }, enabled = validName && name.trim() != savedName && service != null) { Text(context.getString(R.string.save_name)) }
        ListItem(headlineContent = { Text(context.getString(R.string.activity_details)) }, supportingContent = { Text(context.getString(R.string.activity_description)) },
            trailingContent = { Icon(Icons.AutoMirrored.Outlined.KeyboardArrowRight, null) }, modifier = Modifier.clickable(onClick = diagnostics))
    }
}
@Composable private fun LanguagePicker() {
    val activity = checkNotNull(LocalActivity.current)
    val context = LocalContext.current
    var expanded by remember { mutableStateOf(false) }
    var language by remember { mutableStateOf(AppLanguage.current(context)) }
    Box {
        OutlinedButton(onClick = { expanded = true }, modifier = Modifier.fillMaxWidth()) {
            Text(context.getString(R.string.language))
            Spacer(Modifier.weight(1f))
            Text(language.title(context))
            Icon(Icons.Outlined.ArrowDropDown, null)
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            AppLanguage.entries.forEach { option ->
                DropdownMenuItem(text = { Text(option.title(context)) }, onClick = {
                    expanded = false
                    language = option
                    option.select(activity)
                }, trailingIcon = { if (language == option) Icon(Icons.Outlined.Check, null) })
            }
        }
    }
}

@Composable private fun Choice(label: String, selected: Boolean, description: String? = null, action: () -> Unit) {
    Row(Modifier.fillMaxWidth().selectable(selected, onClick = action, role = Role.RadioButton).padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        RadioButton(selected, null); Spacer(Modifier.width(12.dp)); Column { Text(label); description?.let { Text(it, style = MaterialTheme.typography.bodySmall) } }
    }
}
@Composable private fun InfoCard(title: String, body: String, note: String? = null) {
    OutlinedCard(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(body)
            if (note != null) Text(note, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

internal fun ServiceUiState.connectionSummary(): UiMessage {
    val paired = peers.filterNot { it.pending }
    if (paired.isEmpty()) return if (peers.isEmpty()) UiMessage(R.string.no_paired_devices) else UiMessage(R.string.pending_pairing)
    val connected = paired.count { it.lanConnected || it.bleConnected }
    return UiMessage(R.string.connection_summary, listOf(connected, paired.size))
}
private fun Context.platform(value: String) = when (value) { "mac" -> "Mac"; "ipad" -> "iPad"; "android" -> "Android"; "windows" -> "Windows"; else -> getString(R.string.unknown_device) }
private fun Context.connectionText(peer: Peer) = when { peer.lanConnected && peer.bleConnected -> getString(R.string.both_verified); peer.lanConnected -> getString(R.string.lan_verified); peer.bleConnected -> getString(R.string.bluetooth_verified); else -> getString(R.string.awaiting_activation) }
private fun Context.pairingMessage(state: PairingState): String? = when (state) {
    PairingState.Idle, is PairingState.Waiting -> null
    is PairingState.Verifying -> getString(R.string.verifying_code)
    is PairingState.Verified -> getString(R.string.code_verified)
    is PairingState.Activated -> getString(R.string.pairing_complete)
    PairingState.Cancelled -> getString(R.string.pairing_canceled)
    PairingState.Expired -> getString(R.string.code_expired)
    PairingState.Failed -> getString(R.string.pairing_incomplete)
}
