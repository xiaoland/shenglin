#[macro_use]
mod i18n;
mod audio;
mod microphone;
mod network;
mod peer;
mod store;
mod wire;
use anyhow::{bail, ensure, Result};
use audio::OutputRound;
use peer::AudioEndpoint;
use peer::Live;
use serde::{Deserialize, Serialize};
use serde_json::json;
use shenglin_core::{AudioKind, DemandLedger, LedgerSnapshot, PeerUpdate, QuietTransition};
use std::{
    collections::{HashMap, HashSet},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    time::{Duration, Instant},
};
use store::{atomic, Store};

fn main() {
    if let Err(e) = run() {
        eprintln!("{}", tr!(error, e));
        std::process::exit(1);
    }
}
fn run() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str).unwrap_or("help") {
        "help" | "--help" | "-h" => {
            println!("{}", tr!(help, env!("CARGO_PKG_VERSION")));
            return Ok(());
        }
        "language" => return i18n::language_command(&args[1..]),
        "version" | "--version" | "-V" => {
            println!("shenglin {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        _ => {}
    }
    wasapi::initialize_mta().ok()?;
    let directory = take_option(&mut args, "--data")?
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(std::env::var("PROGRAMDATA").unwrap_or("C:\\ProgramData".into()))
                .join("Shenglin")
        });
    let bind = take_option(&mut args, "--bind")?;
    let command = args.first().map(String::as_str).unwrap_or("");
    if matches!(command, "sources" | "networks") {
        ensure!(args.len() == 1, tr!(extra_arguments, command));
        let value = if command == "sources" {
            serde_json::to_value(audio::sources()?)?
        } else {
            serde_json::to_value(network::networks()?)?
        };
        println!("{}", serde_json::to_string_pretty(&value)?);
        return Ok(());
    }
    let store = Store::new(directory)?;
    match command {
        "probe" => {
            ensure!(args.len() == 3, tr!(probe_usage));
            let seconds: u64 = args[2].parse()?;
            ensure!((1..=60).contains(&seconds), tr!(sample_duration));
            println!("{}", audio::probe(&args[1], seconds)?);
        }
        "status" => print_status(&store)?,
        "microphone" => {
            if args.len() == 2 && matches!(args[1].as_str(), "on" | "off") {
                return store.change(|config| {
                    config.microphone_enabled = args[1] == "on";
                    Ok(())
                });
            }
            if args.len() == 2 && args[1] == "unmount" {
                return store.change(|config| {
                    config.mount = None;
                    Ok(())
                });
            }
            ensure!(
                matches!(
                    (args.get(1).map(String::as_str), args.len()),
                    (Some("sources"), 3) | (Some("mount"), 4)
                ),
                "microphone sources <peer> | mount <peer> <input> | unmount"
            );
            let ip = network::selected(bind.as_deref().map(str::parse).transpose()?)?
                .ok_or_else(|| anyhow::anyhow!(tr!(choose_network)))?
                .ip;
            let config = store.load()?;
            let peer = config
                .peers
                .iter()
                .find(|p| p.id() == args[2] && p.pending_until.is_none())
                .ok_or_else(|| anyhow::anyhow!(tr!(no_active_peer)))?;
            let list = microphone::sources(peer, ip)?;
            if args[1] == "sources" {
                println!("{}", serde_json::to_string(&list)?);
                return Ok(());
            }
            ensure!(
                list.sources.iter().any(|v| v.id == args[3]),
                tr!(not_shared)
            );
            store.change(|config| {
                ensure!(
                    config
                        .peers
                        .iter()
                        .any(|p| p.key == peer.key && p.pending_until.is_none()),
                    tr!(no_active_peer)
                );
                config.mount = Some(microphone::Mount {
                    peer_id: peer.id(),
                    source_id: args[3].clone(),
                });
                Ok(())
            })?;
        }
        "speaker" => set_speaker(&store, &args[1..])?,
        "share" | "unshare" => {
            ensure!(args.len() == 2, tr!(share_usage));
            let all = args[1] == "all";
            let sources = if all { vec![] } else { audio::sources()? };
            store.change(|config| {
                if command == "share" {
                    if all {
                        config.selected_inputs = None;
                    } else {
                        ensure!(sources.iter().any(|s| s.id == args[1]), tr!(input_missing));
                        let selected = config.selected_inputs.get_or_insert_with(Vec::new);
                        if !selected.contains(&args[1]) {
                            selected.push(args[1].clone());
                        }
                    }
                    config.microphone_enabled = true;
                } else if all {
                    config.selected_inputs = Some(vec![]);
                } else {
                    if config.selected_inputs.is_none() {
                        ensure!(sources.iter().any(|s| s.id == args[1]), tr!(input_missing));
                    }
                    let selected = config
                        .selected_inputs
                        .get_or_insert_with(|| sources.into_iter().map(|s| s.id).collect());
                    selected.retain(|source| source != &args[1]);
                }
                Ok(())
            })?;
            println!("{}", tr!(sharing_updated));
        }
        "remove" => {
            ensure!(args.len() == 2, tr!(remove_usage));
            store.change(|config| {
                ensure!(
                    config.peers.iter().any(|peer| peer.id() == args[1]),
                    tr!(peer_missing)
                );
                if config.mount.as_ref().is_some_and(|m| m.peer_id == args[1]) {
                    config.mount = None;
                }
                config.peers.retain(|peer| peer.id() != args[1]);
                Ok(())
            })?;
        }
        "enabled" => {
            ensure!(
                args.len() == 2 && matches!(args[1].as_str(), "on" | "off"),
                tr!(enabled_usage)
            );
            store.change(|config| {
                config.enabled = args[1] == "on";
                Ok(())
            })?;
        }
        "scope" => {
            ensure!(
                args.len() == 2 && matches!(args[1].as_str(), "lan" | "wifi"),
                tr!(scope_usage)
            );
            store.change(|config| {
                config.network_scope = args[1].clone();
                Ok(())
            })?;
        }
        "gain" => {
            ensure!(args.len() == 2, tr!(gain_usage));
            let gain: f32 = args[1].parse()?;
            ensure!(
                gain.is_finite() && (0.0..=0.5).contains(&gain),
                tr!(gain_range)
            );
            store.change(|config| {
                config.gain = gain;
                Ok(())
            })?;
        }
        "name" => {
            ensure!(
                args.len() == 2 && !args[1].trim().is_empty() && args[1].len() <= 24,
                tr!(name_length)
            );
            store.change(|config| {
                config.name = args[1].clone();
                Ok(())
            })?;
        }
        "serve" | "pair" | "discover" => {
            let bind = bind
                .as_deref()
                .map(str::parse)
                .transpose()
                .map_err(|_| anyhow::anyhow!(tr!(bind_address)))?;
            let network = network::selected(bind)?;
            if command == "serve" {
                serve(store, network, bind)?;
            } else {
                let network = network.ok_or_else(|| anyhow::anyhow!(tr!(choose_network)))?;
                wire::with_daemon(network.ip, |daemon| {
                    if command == "discover" {
                        let candidates = wire::discover(daemon, wire::PAIR_SERVICE, None, 5)?;
                        println!("{}", json!(candidates.iter().map(|(name, address)|
                            json!({"name": name, "address": address.to_string()})).collect::<Vec<_>>()));
                    } else {
                        let config = store.load()?;
                        let peer = if args.len() == 1 {
                            wire::pair_server(daemon, network.ip, &config.name)?
                        } else {
                            ensure!(args.len() == 3, tr!(pair_usage));
                            let candidates =
                                wire::discover(daemon, wire::PAIR_SERVICE, Some(&args[1]), 8)?;
                            let address = candidates
                                .first()
                                .ok_or_else(|| anyhow::anyhow!(tr!(no_candidate)))?
                                .1;
                            wire::pair_client(network.ip, address, &config.name, &args[2])?
                        };
                        store.stage(peer.clone())?;
                        println!(
                            "{}",
                            json!({"paired": peer.id(), "name": peer.name, "pending": true})
                        );
                        println!("{}", tr!(activation));
                    }
                    Ok(())
                })?;
            }
        }
        _ => bail!(tr!(unknown_command)),
    }
    Ok(())
}
fn set_speaker(store: &Store, args: &[String]) -> Result<()> {
    match args.first().map(String::as_str) {
        Some(action @ ("on" | "off")) if args.len() == 1 => {
            store.change(|config| {
                config.speaker_enabled = action == "on";
                Ok(())
            })?;
            println!(
                "{}",
                if action == "on" {
                    tr!(speaker_enabled)
                } else {
                    tr!(speaker_disabled)
                }
            );
        }
        _ => bail!(tr!(speaker_usage)),
    }
    Ok(())
}

fn print_status(store: &Store) -> Result<()> {
    let c = store.load()?;
    let path = store.0.join("status.json");
    let mut runtime = if path.exists() {
        serde_json::from_slice::<serde_json::Value>(&std::fs::read(path)?)?
    } else {
        json!({})
    };
    let running = store.is_running()?;
    runtime["running"] = json!(running);
    runtime["current"] = json!(
        running
            && runtime["updatedAt"]
                .as_i64()
                .is_some_and(|t| (0..=5).contains(&wire::now().saturating_sub(t)))
    );
    println!(
        "{}",
        json!({"version":env!("CARGO_PKG_VERSION"),"name":c.name,"enabled":c.enabled,"gain":c.gain,"networkScope":c.network_scope,"microphoneMount":c.mount,"speakerEnabled":c.speaker_enabled,"shareAllInputs":c.selected_inputs.is_none(),"sharedSources":c.selected_inputs.as_deref().unwrap_or_default(),"microphoneEnabled":c.microphone_enabled,
        "peers":c.peers.iter().map(|p|json!({"id":p.id(),"name":p.name,"platform":p.platform,"pending":p.pending_until.is_some(),"directAudioPort":p.direct_audio_port})).collect::<Vec<_>>(),"runtime":runtime})
    );
    Ok(())
}

fn take_option(args: &mut Vec<String>, name: &str) -> Result<Option<String>> {
    if let Some(i) = args.iter().position(|s| s == name) {
        ensure!(i + 1 < args.len(), tr!(option_missing, name));
        args.remove(i);
        Ok(Some(args.remove(i)))
    } else {
        Ok(None)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum WorkerKind {
    State,
    Input,
    Audio(AudioKind, AudioEndpoint),
}

fn serve(
    store: Store,
    net: Option<network::Network>,
    bind: Option<std::net::Ipv4Addr>,
) -> Result<()> {
    let _lock = store.run_lock()?;
    let stop = Arc::new(AtomicBool::new(false));
    let ctrl = stop.clone();
    ctrlc::set_handler(move || ctrl.store(true, Ordering::Relaxed))?;
    let ledger = DemandLedger::new();
    let ledger_path = store.0.join("ledger.json");
    let initial = store.load()?;
    if ledger_path.exists() {
        restore_ledger(
            &ledger,
            serde_json::from_slice(&std::fs::read(&ledger_path)?)?,
            &initial,
            net.as_ref(),
            wire::now(),
        );
    }
    let live = Arc::new(Mutex::new(Live::load(&store, initial)?));
    let mut volume = audio::Volume::new(store.clone())?;
    let (tx, rx) = mpsc::channel();
    let mut workers: HashMap<(String, WorkerKind), (Arc<AtomicBool>, std::thread::JoinHandle<()>)> =
        HashMap::new();
    let mut previous_mount = None;
    let mut last_status = Instant::now() - Duration::from_secs(2);
    let mut status_failed = false;
    let mut saved_ledger = vec![];
    println!(
        "{}",
        json!({"serving":net.as_ref().map(|n| n.ip),"medium":net.as_ref().map(|n| &n.medium),"pid":std::process::id()})
    );
    let result = (|| -> Result<()> {
        while !stop.load(Ordering::Relaxed) {
            let config = Arc::new(store.load()?);
            let observation = audio::recording_pids();
            let known = observation.is_ok();
            let empty = HashSet::new();
            let pids = observation.as_ref().unwrap_or(&empty);
            {
                let mut current = live.lock().unwrap();
                if current.config.network_scope != config.network_scope
                    || current.config.enabled != config.enabled
                {
                    ledger.stop_responding(None, wire::now());
                }
                current.config = config.clone();
                current.recording = known.then_some(!pids.is_empty());
            }
            let mut desired = HashMap::new();
            for p in &config.peers {
                let id = p.id();
                if net.is_some() {
                    desired.insert((id.clone(), WorkerKind::State), p);
                    if p.pending_until.is_none()
                        && config.mount.as_ref().is_some_and(|m| m.peer_id == id)
                    {
                        desired.insert((id.clone(), WorkerKind::Input), p);
                    }
                }
                for kind in [AudioKind::Microphone, AudioKind::Speaker] {
                    if !config.allows_audio(p, kind) {
                        continue;
                    }
                    let lan = net.as_ref().map(|n| AudioEndpoint::Lan(n.ip));
                    for endpoint in lan.into_iter().chain(AudioEndpoint::direct(p, kind)) {
                        desired.insert((id.clone(), WorkerKind::Audio(kind, endpoint)), p);
                    }
                }
            }
            workers.retain(|key, (stop, handle)| {
                if (!desired.contains_key(key)
                    || (key.1 == WorkerKind::Input && previous_mount != config.mount))
                    && !stop.swap(true, Ordering::Relaxed)
                    && key.1 == WorkerKind::State
                {
                    ledger.stop_responding(Some(key.0.clone()), wire::now());
                    live.lock().unwrap().online.remove(&key.0);
                }
                // A stopping listener keeps its slot until it has closed its sessions.
                !handle.is_finished()
            });
            previous_mount = config.mount.clone();
            for ((id, kind), p) in desired {
                workers.entry((id, kind)).or_insert_with(|| {
                    let stop = Arc::new(AtomicBool::new(false));
                    let handle = match kind {
                        WorkerKind::Input => microphone::spawn(
                            p.clone(),
                            net.as_ref().unwrap().ip,
                            config.mount.as_ref().unwrap().source_id.clone(),
                            live.clone(),
                            stop.clone(),
                        ),
                        WorkerKind::State => peer::spawn(
                            p.clone(),
                            net.clone().expect(tr!(network_required)),
                            store.clone(),
                            live.clone(),
                            tx.clone(),
                            stop.clone(),
                        ),
                        WorkerKind::Audio(kind, endpoint) => peer::spawn_audio(
                            p.clone(),
                            kind,
                            endpoint,
                            store.clone(),
                            live.clone(),
                            stop.clone(),
                        ),
                    };
                    (stop, handle)
                });
            }
            let mut replies = vec![];
            let mut started = false;
            while let Ok((key, update, wifi, reply)) = rx.try_recv() {
                if let Some(change) = apply_update(&ledger, &config, key, update, wifi, wire::now())
                {
                    started |= change == QuietTransition::Started;
                    replies.push(reply);
                } else {
                    let _ = reply.send("paused".into());
                }
            }
            let remote = ledger.expire(wire::now()).active_count;
            let round = match (config.enabled, pids.is_empty(), remote, started) {
                (false, ..) | (_, true, 0, _) => OutputRound::Idle,
                (_, true, _, true) => OutputRound::Started,
                _ => OutputRound::Active,
            };
            let applied = volume.apply(round, known, pids, config.gain);
            let response = applied.as_ref().copied().unwrap_or("unavailable");
            for reply in replies {
                let _ = reply.send(response.to_string());
            }
            let snapshot = serde_json::to_vec(&PersistedLedger {
                snapshot: ledger.snapshot(),
                policy: net.as_ref().map(|n| LedgerPolicy::new(&config, n)),
            })?;
            if snapshot != saved_ledger {
                atomic(&ledger_path, &snapshot)?;
                saved_ledger = snapshot;
            }
            if last_status.elapsed() >= Duration::from_secs(1) {
                ensure!(network::selected(bind)? == net, tr!(network_changed));
                // Release the session lock before touching disk. Only the ledger is needed for recovery.
                let status = {
                    let l = live.lock().unwrap();
                    json!({
                        "pid": std::process::id(), "updatedAt": wire::now(), "known": known,
                        "recordingPIDs": pids, "online": l.online, "microphoneStreams": l.streams,
                        "input":l.input,"speakerPeer": l.speaker, "remoteDemands": ledger.active_count(wire::now()),
                        "volume": response,
                        "error": applied.err().or_else(|| observation.err()).map(|e| e.to_string()),
                    })
                };
                match atomic(&store.0.join("status.json"), status.to_string().as_bytes()) {
                    Ok(()) => status_failed = false,
                    Err(error) => {
                        if !status_failed {
                            eprintln!("{}", tr!(status_write_failed, error));
                        }
                        status_failed = true;
                    }
                }
                last_status = Instant::now();
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        Ok(())
    })();
    let restored = volume.apply(OutputRound::Idle, true, &HashSet::new(), 1.0);
    for (flag, _) in workers.values() {
        flag.store(true, Ordering::Relaxed);
    }
    for (_, handle) in workers.into_values() {
        let _ = handle.join();
    }
    restored?;
    result
}

#[derive(Serialize, Deserialize, PartialEq)]
struct LedgerPolicy {
    enabled: bool,
    scope: String,
    ip: std::net::Ipv4Addr,
    medium: String,
}
impl LedgerPolicy {
    fn new(config: &store::Config, net: &network::Network) -> Self {
        Self {
            enabled: config.enabled,
            scope: config.network_scope.clone(),
            ip: net.ip,
            medium: net.medium.clone(),
        }
    }
}
#[derive(Serialize, Deserialize)]
struct PersistedLedger {
    #[serde(flatten)]
    snapshot: LedgerSnapshot,
    #[serde(default)]
    policy: Option<LedgerPolicy>,
}
fn restore_ledger(
    ledger: &DemandLedger,
    mut saved: PersistedLedger,
    config: &store::Config,
    net: Option<&network::Network>,
    now: i64,
) {
    let same_policy =
        net.is_some_and(|n| saved.policy.as_ref() == Some(&LedgerPolicy::new(config, n)));
    let peers: HashSet<_> = config
        .peers
        .iter()
        .filter(|p| p.pending_until.is_none())
        .map(|p| p.id())
        .collect();
    for (id, record) in &mut saved.snapshot.records {
        if !same_policy || !peers.contains(id) {
            record.valid_until = None;
        }
    }
    ledger.restore(saved.snapshot, now);
}

fn apply_update(
    ledger: &DemandLedger,
    config: &store::Config,
    key: Vec<u8>,
    update: PeerUpdate,
    wifi: bool,
    now: i64,
) -> Option<QuietTransition> {
    let peer = config
        .peers
        .iter()
        .find(|p| p.key == key && p.pending_until.is_none())?;
    let responding = config.allows_coordination(wifi);
    let change = ledger.accept(
        update,
        peer.id(),
        peer.remote_role().into(),
        key,
        now,
        responding,
    );
    responding.then_some(change.transition)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restart_revalidates_offline_peer_removal_and_scope_changes() {
        let p = store::Peer {
            key: vec![7; 32],
            name: "test".into(),
            platform: "mac".into(),
            role: "initiator".into(),
            pending_until: None,
            legacy_sources: vec![],
            direct_audio_port: None,
        };
        let mut config = store::Config::default();
        config.peers.push(p.clone());
        let net = network::Network {
            ip: "192.168.1.2".parse().unwrap(),
            name: "test".into(),
            medium: "wifi".into(),
        };
        let snapshot = LedgerSnapshot {
            records: HashMap::from([(
                p.id(),
                shenglin_core::DemandRecord {
                    revision: 17,
                    valid_until: Some(120),
                },
            )]),
            manual_takeover: true,
        };
        let ledger = DemandLedger::new();
        let restore = |config: &store::Config| {
            restore_ledger(
                &ledger,
                PersistedLedger {
                    snapshot: snapshot.clone(),
                    policy: Some(LedgerPolicy::new(&store::Config::default(), &net)),
                },
                config,
                Some(&net),
                100,
            )
        };
        restore(&config);
        assert_eq!(ledger.active_count(100), 1);
        assert!(ledger.snapshot().manual_takeover);
        config.peers.clear();
        restore(&config);
        assert_eq!(ledger.active_count(100), 0);
        assert_eq!(ledger.snapshot().records[&p.id()].revision, 17);
        config.peers.push(p);
        config.network_scope = "wifi".into();
        restore(&config);
        assert_eq!(ledger.active_count(100), 0);
    }
    #[test]
    fn queued_state_cannot_restore_removed_or_disallowed_relationship() {
        let p = store::Peer {
            key: vec![7; 32],
            name: "test".into(),
            platform: "mac".into(),
            role: "initiator".into(),
            pending_until: None,
            legacy_sources: vec![],
            direct_audio_port: None,
        };
        let ledger = DemandLedger::new();
        let mut c = store::Config::default();
        let deliver = |config: &store::Config, wifi, revision| {
            let update = shenglin_core::sign_update(
                "responder".into(),
                revision,
                true,
                true,
                120,
                None,
                p.key.clone(),
            );
            apply_update(&ledger, config, p.key.clone(), update, wifi, 100).is_some()
        };
        assert!(!deliver(&c, true, 1));
        assert!(ledger.snapshot().records.is_empty());
        c.peers.push(p.clone());
        c.peers[0].pending_until = Some(130);
        assert!(!deliver(&c, true, 2));
        assert!(ledger.snapshot().records.is_empty());
        c.peers[0].pending_until = None;
        assert!(deliver(&c, false, 3));
        assert_eq!(ledger.active_count(100), 1);
        c.network_scope = "wifi".into();
        assert!(!deliver(&c, false, 4));
        assert!(deliver(&c, true, 4));
        assert_eq!(ledger.active_count(100), 0);
        assert!(deliver(&c, true, 5));
        assert_eq!(ledger.active_count(100), 1);
        c.enabled = false;
        assert!(!deliver(&c, true, 6));
        c.enabled = true;
        assert!(deliver(&c, true, 6));
        assert_eq!(ledger.active_count(100), 0);
        assert!(deliver(&c, true, 7));
        assert_eq!(ledger.active_count(100), 1);
    }
}
