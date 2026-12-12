use crate::{
    network::Network,
    store::{atomic, Peer, Store},
    wire::*,
};
use anyhow::{ensure, Result};
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde_json::{json, Value};
use shenglin_core::*;
use std::{
    collections::HashSet,
    io::{BufRead, BufReader},
    net::{TcpListener, TcpStream},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::Sender,
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};

#[derive(Default)]
pub struct Live {
    pub known: bool,
    pub quiet: bool,
    sequence_path: PathBuf,
    revision: u64,
    reserved: u64,
    pub online: HashSet<String>,
    pub streams: HashSet<String>,
    pub speaker: Option<String>,
}
impl Live {
    pub fn load(store: &Store) -> Result<Self> {
        let path = store.0.join("sequence.json");
        let revision = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
            Err(e) => return Err(e.into()),
        };
        Ok(Self {
            sequence_path: path,
            revision,
            reserved: revision,
            ..Default::default()
        })
    }

    fn next_revision(&mut self) -> Result<u64> {
        if self.revision == self.reserved {
            let limit = self
                .revision
                .checked_add(1_000_000)
                .ok_or_else(|| anyhow::anyhow!(tr!(sequence_exhausted)))?;
            atomic(&self.sequence_path, &serde_json::to_vec(&limit)?)?;
            self.reserved = limit;
        }
        self.revision += 1;
        Ok(self.revision)
    }
}

pub type UpdateRequest = (Peer, PeerUpdate, bool, Sender<String>);

fn handshake(s: &mut TcpStream, p: &Peer, medium: &str, stop: &AtomicBool) -> Result<bool> {
    setup(s)?;
    let ours = B64.encode(random_bytes(16)?);
    send(s, &json!({"kind":"challenge","nonce":ours}))?;
    let challenge = receive(s)?;
    ensure!(challenge["kind"] == "challenge", tr!(invalid_step));
    ensure!(!stop.load(Ordering::Relaxed), tr!(stopping));
    let theirs = challenge["nonce"].as_str().unwrap_or("").to_string();
    ensure!(B64.decode(&theirs)?.len() == 16, tr!(invalid_challenge));
    send(
        s,
        &json!({"kind":"proof","nonce":theirs,"signature":wifi_proof_sign(p.role.clone(),theirs.clone(),p.key.clone()),"medium":medium,"mediumSignature":network_medium_proof_sign(p.role.clone(),theirs,medium.into(),p.key.clone())?}),
    )?;
    let proof = receive(s)?;
    ensure!(!stop.load(Ordering::Relaxed), tr!(stopping));
    ensure!(
        proof["kind"] == "proof"
            && proof["nonce"] == ours
            && wifi_proof_valid(
                proof["signature"].as_str().unwrap_or("").into(),
                p.remote_role().into(),
                ours.clone(),
                p.key.clone()
            ),
        tr!(authentication_failed)
    );
    let remote_medium = proof["medium"].as_str().unwrap_or("");
    let wifi = medium == "wifi"
        && remote_medium == "wifi"
        && network_medium_proof_valid(
            proof["mediumSignature"].as_str().unwrap_or("").into(),
            p.remote_role().into(),
            ours,
            remote_medium.into(),
            p.key.clone(),
        );
    send(s, &json!({"kind":"ready"}))?;
    ensure!(receive(s)?["kind"] == "ready", tr!(incomplete_authentication));
    Ok(wifi)
}
fn connected(
    mut s: TcpStream,
    p: &Peer,
    net: &Network,
    store: &Store,
    live: &Mutex<Live>,
    events: &Sender<UpdateRequest>,
    stop: &AtomicBool,
) -> Result<()> {
    let wifi = handshake(&mut s, p, &net.medium, stop)?;
    store.change(|c| {
        let saved = c
            .peers
            .iter_mut()
            .find(|v| v.key == p.key)
            .ok_or_else(|| anyhow::anyhow!(tr!(expired_pairing)))?;
        saved.pending_until = None;
        Ok(())
    })?;
    let id = p.id();
    live.lock().unwrap().online.insert(id.clone());
    let result = (|| {
        s.set_read_timeout(Some(Duration::from_millis(250)))?;
        let mut reader = BufReader::new(s.try_clone()?);
        let mut buffer = vec![];
        let mut last_sent = Instant::now() - Duration::from_secs(5);
        let mut sent_state = None;
        let connected_at = Instant::now();
        let elapsed_ms = || connected_at.elapsed().as_millis() as i64;
        let proof = LinkProof::new();
        let mut last_name = String::new();
        let mut config = store.load()?;
        let mut refreshed = Instant::now();
        while !stop.load(Ordering::Relaxed) {
            if refreshed.elapsed() >= Duration::from_millis(500) {
                config = store.load()?;
                refreshed = Instant::now();
            }
            let allowed = config.enabled && (config.network_scope == "lan" || wifi);
            let mut current = live.lock().unwrap();
            let state = (allowed && current.quiet, !allowed || current.known);
            let changed = sent_state != Some(state);
            let revision = if changed || last_sent.elapsed() >= Duration::from_secs(5) {
                Some(current.next_revision()?)
            } else {
                None
            };
            drop(current);
            if let Some(revision) = revision {
                let update = sign_update(
                    p.role.clone(),
                    revision,
                    state.0,
                    state.1,
                    now() + 20,
                    None,
                    p.key.clone(),
                );
                send(&mut s, &json!({"kind":"update","update":update}))?;
                proof.sent(update);
                last_sent = Instant::now();
                sent_state = Some(state);
                if last_name != config.name {
                    send(
                        &mut s,
                        &json!({"kind":"name","name":sign_name(config.name.clone(),p.key.clone())}),
                    )?;
                    last_name = config.name.clone();
                }
            }
            let elapsed = elapsed_ms();
            ensure!(elapsed < 20_000 || proof.verified(elapsed), tr!(ack_timeout));
            match reader.fill_buf() {
                Ok([]) => return Ok(()),
                Ok(bytes) => {
                    let newline = bytes.iter().position(|b| *b == b'\n');
                    let n = newline.unwrap_or(bytes.len());
                    ensure!(buffer.len() + n <= 1024, tr!(frame_too_long));
                    buffer.extend_from_slice(&bytes[..n]);
                    reader.consume(n + usize::from(newline.is_some()));
                    if newline.is_none() {
                        continue;
                    }
                    let frame: Value = serde_json::from_slice(&buffer)?;
                    buffer.clear();
                    match frame["kind"].as_str() {
                        Some("name") => {
                            let claim: RustNameClaim =
                                serde_json::from_value(frame["name"].clone())?;
                            ensure!(valid_name(claim.clone(), p.key.clone()), tr!(name_signature));
                            store.change(|c| {
                                if let Some(saved) = c.peers.iter_mut().find(|v| v.key == p.key) {
                                    saved.name = claim.name;
                                }
                                Ok(())
                            })?;
                        }
                        Some("update") => {
                            let u: PeerUpdate = serde_json::from_value(frame["update"].clone())?;
                            ensure!(
                                valid_update(
                                    u.clone(),
                                    p.key.clone(),
                                    p.remote_role().into(),
                                    now()
                                ),
                                tr!(status_signature)
                            );
                            let response = if allowed {
                                let (tx, rx) = std::sync::mpsc::channel();
                                events.send((p.clone(), u.clone(), wifi, tx))?;
                                rx.recv_timeout(Duration::from_secs(2))?
                            } else {
                                "paused".into()
                            };
                            send(
                                &mut s,
                                &json!({"kind":"ack","ack":sign_ack(p.role.clone(),u.revision,u.quiet,response,None,p.key.clone())}),
                            )?;
                        }
                        Some("ack") => {
                            let ack: PeerAck = serde_json::from_value(frame["ack"].clone())?;
                            ensure!(
                                proof.accept(
                                    ack,
                                    p.key.clone(),
                                    p.remote_role().into(),
                                    now(),
                                    elapsed_ms()
                                ),
                                tr!(invalid_ack)
                            );
                        }
                        _ => anyhow::bail!(tr!(invalid_type)),
                    }
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) => {}
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    })();
    live.lock().unwrap().online.remove(&id);
    result
}

fn incoming(listener: &TcpListener) -> Result<Option<TcpStream>> {
    match listener.accept() {
        Ok((socket, _)) => Ok(Some(socket)),
        Err(e)
            if matches!(
                e.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
            ) =>
        {
            Ok(None)
        }
        Err(e) => Err(e.into()),
    }
}

pub fn spawn(
    p: Peer,
    net: Network,
    store: Store,
    live: Arc<Mutex<Live>>,
    events: Sender<UpdateRequest>,
    stop: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let run = with_daemon(net.ip, |d| {
            let listener = if p.role == "initiator" {
                let l = TcpListener::bind((net.ip, 0))?;
                l.set_nonblocking(true)?;
                advertise(d, net.ip, STATE_SERVICE, &p.id(), l.local_addr()?.port())?;
                Some(l)
            } else {
                None
            };
            while !stop.load(Ordering::Relaxed) {
                let stream = if let Some(l) = &listener {
                    incoming(l)?
                } else {
                    discover(d, STATE_SERVICE, Some(&p.id()), 2)?
                        .into_iter()
                        .find_map(|(_, addr)| connect_from(net.ip, addr).ok())
                };
                if let Some(s) = stream {
                    if let Err(e) = connected(s, &p, &net, &store, &live, &events, &stop) {
                        eprintln!("{}", tr!(peer_error, p.name, e));
                    }
                }
                thread::sleep(Duration::from_millis(500));
            }
            Ok(())
        });
        if let Err(e) = run {
            eprintln!("{}", tr!(connection_error, e));
        }
    })
}

fn microphone_session(
    s: TcpStream,
    p: &Peer,
    endpoint: AudioEndpoint,
    store: &Store,
    live: &Mutex<Live>,
    stop: &AtomicBool,
) -> Result<()> {
    wasapi::initialize_mta().ok()?;
    let mut wire = AudioWire::accept(s, p, AudioKind::Microphone)?;
    let data = wire.read()?;
    ensure!(data.first() == Some(&1), tr!(invalid_mic_request));
    let request: Value = serde_json::from_slice(&data[1..])?;
    let config = store.load()?;
    let peer = config
        .peers
        .iter()
        .find(|v| {
            v.key == p.key
                && v.pending_until.is_none()
                && endpoint.allowed(v, AudioKind::Microphone)
        })
        .ok_or_else(|| anyhow::anyhow!(tr!(inactive_pairing)))?;
    if request["operation"] == "probe" && !peer.sources.is_empty() {
        return wire.json(json!({"available":true}));
    }
    let sources = crate::audio::sources()?
        .into_iter()
        .filter(|s| peer.sources.contains(&s.id))
        .collect::<Vec<_>>();
    if request["operation"] == "list" {
        wire.json(json!({"sources":sources}))?;
        return Ok(());
    }
    ensure!(request["operation"] == "stream", tr!(mic_operation));
    let id = request["sourceID"]
        .as_str()
        .ok_or_else(|| anyhow::anyhow!(tr!(missing_input)))?;
    ensure!(sources.iter().any(|s| s.id == id), tr!(not_shared));
    // At 48 kHz Float32, 48 KiB covers about 250 ms of unacknowledged speech.
    let buffer = match endpoint {
        AudioEndpoint::Lan(_) => 8192,
        AudioEndpoint::Direct(_) => 48 * 1024,
    };
    socket2::SockRef::from(&wire.stream).set_send_buffer_size(buffer)?;
    wire.stream
        .set_write_timeout(Some(Duration::from_millis(300)))?;
    let stream_id = format!("{}|{}", p.id(), id);
    ensure!(
        live.lock().unwrap().streams.insert(stream_id.clone()),
        tr!(streaming)
    );
    let result = (|| {
        wire.json(json!({"sampleRate":48000,"channels":1,"encoding":"f32le","packetFrames":960}))?;
        let mut checked = Instant::now();
        crate::audio::capture(id, |chunk| {
            if stop.load(Ordering::Relaxed) {
                return Ok(false);
            }
            if checked.elapsed() >= Duration::from_millis(250) {
                let c = store.load()?;
                if !c.peers.iter().any(|v| {
                    v.key == p.key && v.pending_until.is_none() && v.sources.iter().any(|s| s == id)
                }) {
                    return Ok(false);
                }
                checked = Instant::now();
            }
            let mut packet = vec![2];
            packet.extend(chunk);
            wire.write(packet)?;
            Ok(true)
        })
    })();
    live.lock().unwrap().streams.remove(&stream_id);
    result
}

fn speaker_session(
    s: TcpStream,
    p: &Peer,
    endpoint: AudioEndpoint,
    store: &Store,
    live: &Mutex<Live>,
    stop: &AtomicBool,
) -> Result<()> {
    let mut wire = AudioWire::accept(s, p, AudioKind::Speaker)?;
    wire.stream
        .set_write_timeout(Some(Duration::from_millis(300)))?;
    let result = (|| {
        let frame = wire.read()?;
        ensure!(frame.first() == Some(&1), tr!(invalid_speaker_request));
        let request: Value = serde_json::from_slice(&frame[1..])?;
        let config = store.load()?;
        ensure!(
            config.speaker_enabled
                && config.peers.iter().any(|saved| saved.key == p.key
                    && saved.speaker_granted()
                    && endpoint.allowed(saved, AudioKind::Speaker))
                && !stop.load(Ordering::Relaxed),
            tr!(not_allowed)
        );
        if request["operation"] == "probe" {
            return wire.json(json!({"available":true}));
        }
        ensure!(request["operation"] == "play", tr!(speaker_operation));
        {
            let mut live = live.lock().unwrap();
            ensure!(live.speaker.is_none(), tr!(speaker_busy));
            live.speaker = Some(p.id());
        }
        let played = (|| -> Result<()> {
            wasapi::initialize_mta().ok()?;
            let mut output = crate::audio::SpeakerPlayback::new()?;
            wire.json(json!({"ready":true}))?;
            let mut packets = 0;
            while !stop.load(Ordering::Relaxed) {
                let frame = wire.read()?;
                if stop.load(Ordering::Relaxed) {
                    break;
                }
                output.write(crate::audio::speaker_pcm(&frame)?)?;
                packets += 1;
                if packets == 4 {
                    wire.write(vec![3])?;
                    packets = 0;
                }
            }
            Ok(())
        })();
        live.lock().unwrap().speaker = None;
        played
    })();
    if let Err(error) = &result {
        if !stop.load(Ordering::Relaxed) {
            let _ = wire.json(
                json!({"error":tr!(playback_error, error).chars().take(120).collect::<String>()}),
            );
        }
    }
    result
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub enum AudioEndpoint {
    Lan(std::net::Ipv4Addr),
    Direct(u16),
}

impl AudioEndpoint {
    pub fn direct(peer: &Peer, kind: AudioKind) -> Option<Self> {
        let base = peer.direct_audio_port?;
        if peer.platform != "mac" || !(42470..=49150).contains(&base) || base % 2 != 0 {
            return None;
        }
        Some(Self::Direct(base + u16::from(kind == AudioKind::Speaker)))
    }

    // Permissions can change between accepting a connection and receiving its first request.
    fn allowed(self, peer: &Peer, kind: AudioKind) -> bool {
        matches!(self, Self::Lan(_)) || Self::direct(peer, kind) == Some(self)
    }
}

fn direct_listener(port: u16) -> Result<TcpListener> {
    let socket = socket2::Socket::new(
        socket2::Domain::IPV6,
        socket2::Type::STREAM,
        Some(socket2::Protocol::TCP),
    )?;
    socket.set_only_v6(false)?;
    socket.bind(&std::net::SocketAddr::from(([0u16; 8], port)).into())?;
    socket.listen(8)?;
    Ok(socket.into())
}

pub fn spawn_audio(
    p: Peer,
    kind: AudioKind,
    endpoint: AudioEndpoint,
    store: Store,
    live: Arc<Mutex<Live>>,
    stop: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let session = match kind {
            AudioKind::Microphone => microphone_session,
            AudioKind::Speaker => speaker_session,
        };
        let serve = |listener: TcpListener| -> Result<()> {
            listener.set_nonblocking(true)?;
            let mut sessions: Vec<(thread::JoinHandle<()>, TcpStream)> = vec![];
            let result = (|| -> Result<()> {
                while !stop.load(Ordering::Relaxed) {
                    sessions.retain(|(handle, _)| !handle.is_finished());
                    if let Some(s) = incoming(&listener)? {
                        if sessions.len() < 8 {
                            let socket = s.try_clone()?;
                            let (p, store, live, stop) =
                                (p.clone(), store.clone(), live.clone(), stop.clone());
                            let handle = thread::spawn(move || {
                                if let Err(e) = session(s, &p, endpoint, &store, &live, &stop) {
                                    if !stop.load(Ordering::Relaxed) {
                                        eprintln!("{} {}: {e}", kind.label(), p.name);
                                    }
                                }
                            });
                            sessions.push((handle, socket));
                        }
                    }
                    thread::sleep(Duration::from_millis(50));
                }
                Ok(())
            })();
            stop.store(true, Ordering::Relaxed);
            for (_, s) in &sessions {
                let _ = s.shutdown(std::net::Shutdown::Both);
            }
            for (h, _) in sessions {
                let _ = h.join();
            }
            result
        };
        let run = match endpoint {
            AudioEndpoint::Lan(ip) => with_daemon(ip, |d| {
                let listener = TcpListener::bind((ip, 0))?;
                advertise(
                    d,
                    ip,
                    kind.service(),
                    &format!("{}-{}", p.id(), p.role),
                    listener.local_addr()?.port(),
                )?;
                serve(listener)
            }),
            AudioEndpoint::Direct(port) => direct_listener(port).and_then(serve),
        };
        if let Err(e) = run {
            eprintln!("{}", tr!(service_error, kind.label(), e));
        }
    })
}
