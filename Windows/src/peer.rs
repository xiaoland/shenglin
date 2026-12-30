use crate::{
    network::Network,
    store::{atomic, Config, Peer, Store},
    wire::*,
};
use anyhow::{ensure, Result};
use serde_json::json;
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
    pub config: Arc<Config>,
    pub recording: Option<bool>,
    sequence_path: PathBuf,
    revision: u64,
    reserved: u64,
    pub online: HashSet<String>,
    pub streams: HashSet<String>,
    pub input: String,
    pub speaker: Option<String>,
}
impl Live {
    pub fn load(store: &Store, config: Config) -> Result<Self> {
        let path = store.0.join("sequence.json");
        let revision = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => 0,
            Err(e) => return Err(e.into()),
        };
        Ok(Self {
            config: Arc::new(config),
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

pub type UpdateRequest = (Vec<u8>, PeerUpdate, bool, Sender<String>);

fn handshake(s: &mut TcpStream, session: &StateSession, stop: &AtomicBool) -> Result<bool> {
    setup(s)?;
    send_line(s, session.challenge())?;
    loop {
        let incoming = line(s, 1024)?;
        ensure!(!stop.load(Ordering::Relaxed), tr!(stopping));
        match session.receive(incoming, now(), 0)? {
            StateEvent::Reply { line } => send_line(s, line)?,
            StateEvent::Connected { wifi } => return Ok(wifi),
            _ => anyhow::bail!(tr!(invalid_step)),
        }
    }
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
    let session = StateSession::new(
        p.key.clone(),
        p.role.clone(),
        p.remote_role().into(),
        Some(net.medium.clone()),
    )?;
    let wifi = handshake(&mut s, &session, stop)?;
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
        let mut sent_state = None;
        let connected_at = Instant::now();
        let elapsed_ms = || connected_at.elapsed().as_millis() as i64;
        while !stop.load(Ordering::Relaxed) {
            let mut current = live.lock().unwrap();
            let config = current.config.clone();
            let state = if config.allows_coordination(wifi) {
                LocalActivity::Monitoring {
                    recording: current.recording,
                }
            } else {
                LocalActivity::Released
            };
            let revision = match session.next_action(elapsed_ms()) {
                StateAction::Disconnect => anyhow::bail!(tr!(ack_timeout)),
                StateAction::Wait { .. } if sent_state == Some(state) => None,
                _ => Some(current.next_revision()?),
            };
            drop(current);
            if let Some(revision) = revision {
                let update =
                    local_update(p.role.clone(), revision, state, now(), None, p.key.clone());
                for line in session.publish(config.name.clone(), Some(update), elapsed_ms())? {
                    send_line(&mut s, line)?;
                }
                sent_state = Some(state);
            }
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
                    let line = String::from_utf8(std::mem::take(&mut buffer))?;
                    match session.receive(line, now(), elapsed_ms())? {
                        StateEvent::Name { name } => {
                            store.change(|c| {
                                if let Some(saved) = c.peers.iter_mut().find(|v| v.key == p.key) {
                                    saved.name = name;
                                }
                                Ok(())
                            })?;
                        }
                        StateEvent::Update { update: u } => {
                            let (tx, rx) = std::sync::mpsc::channel();
                            events.send((p.key.clone(), u.clone(), wifi, tx))?;
                            let response = rx.recv_timeout(Duration::from_secs(2))?;
                            let ack = sign_ack(
                                p.role.clone(),
                                u.revision,
                                u.quiet,
                                response,
                                None,
                                p.key.clone(),
                            );
                            send_line(&mut s, state_ack(ack))?;
                        }
                        StateEvent::Ack { .. } => {}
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
    let request = decode_audio_request(AudioKind::Microphone, wire.read()?)?;
    let config = store.load()?;
    endpoint
        .authorized(&config, p, AudioKind::Microphone)
        .filter(|_| !stop.load(Ordering::Relaxed))
        .ok_or_else(|| anyhow::anyhow!(tr!(inactive_pairing)))?;
    if matches!(request, AudioRequest::Probe) {
        return wire.json(json!({"available":true}));
    }
    let sources = crate::audio::sources()?
        .into_iter()
        .filter(|s| config.selects(&s.id))
        .collect::<Vec<_>>();
    let id = match &request {
        AudioRequest::List => return wire.json(json!({"sources":sources})),
        AudioRequest::Stream { source } => source,
        AudioRequest::Play | AudioRequest::Probe => anyhow::bail!(tr!(mic_operation)),
    };
    ensure!(sources.iter().any(|s| &s.id == id), tr!(not_shared));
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
                if !endpoint.allows_source(&c, p, id) {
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
        let request = decode_audio_request(AudioKind::Speaker, wire.read()?)?;
        let config = store.load()?;
        ensure!(
            endpoint
                .authorized(&config, p, AudioKind::Speaker)
                .is_some()
                && !stop.load(Ordering::Relaxed),
            tr!(not_allowed)
        );
        if matches!(request, AudioRequest::Probe) {
            return wire.json(json!({"available":true}));
        }
        ensure!(
            matches!(request, AudioRequest::Play),
            tr!(speaker_operation)
        );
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
        // Store::load has already assigned validated, non-overlapping port pairs.
        peer.direct_audio_port
            .map(|port| Self::Direct(port + u16::from(kind == AudioKind::Speaker)))
    }

    fn allows_source(self, config: &Config, peer: &Peer, id: &str) -> bool {
        self.authorized(config, peer, AudioKind::Microphone)
            .is_some()
            && config.selects(id)
    }

    // Recheck grants and port ownership after a handshake and during capture.
    fn authorized<'a>(self, config: &'a Config, peer: &Peer, kind: AudioKind) -> Option<&'a Peer> {
        config.peers.iter().find(|saved| {
            saved.key == peer.key
                && config.allows_audio(saved, kind)
                && (matches!(self, Self::Lan(_)) || Self::direct(saved, kind) == Some(self))
        })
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
        let (service, label) = match kind {
            AudioKind::Microphone => ("_shenglin-mic._tcp.local.", tr!(microphone)),
            AudioKind::Speaker => ("_shenglin-spk._tcp.local.", tr!(speaker)),
        };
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
                                        eprintln!("{} {}: {e}", label, p.name);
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
                    service,
                    &format!("{}-{}", p.id(), p.role),
                    listener.local_addr()?.port(),
                )?;
                serve(listener)
            }),
            AudioEndpoint::Direct(port) => direct_listener(port).and_then(serve),
        };
        if let Err(e) = run {
            eprintln!("{}", tr!(service_error, label, e));
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use AudioKind::{Microphone, Speaker};

    #[test]
    fn accepted_audio_connections_follow_current_grants_and_port_ownership() {
        let peer: Peer = serde_json::from_value(json!({
            "key": vec![1; 32], "name": "Mac", "platform": "mac", "role": "initiator",
            "sources": ["mic"], "speakerShared": true, "directAudioPort": 42470
        }))
        .unwrap();
        let mut config = Config {
            peers: vec![peer.clone()],
            ..Config::default()
        };
        config.microphone_enabled = true;
        let lan = AudioEndpoint::Lan("192.168.1.2".parse().unwrap());
        let mic = AudioEndpoint::direct(&peer, Microphone).unwrap();
        let speaker = AudioEndpoint::direct(&peer, Speaker).unwrap();
        assert!(lan.authorized(&config, &peer, Microphone).is_some());
        assert!(mic.authorized(&config, &peer, Microphone).is_some());
        assert!(speaker.authorized(&config, &peer, Speaker).is_none());
        config.speaker_enabled = true;
        assert!(speaker.authorized(&config, &peer, Speaker).is_some());
        assert!(mic.authorized(&config, &peer, Speaker).is_none());
        assert!(mic.allows_source(&config, &peer, "hotplug"));
        config.selected_inputs = Some(vec!["mic".into()]);
        assert!(!mic.allows_source(&config, &peer, "hotplug"));
        config.enabled = false;
        config
            .selected_inputs
            .as_mut()
            .unwrap()
            .push("other".into());
        for path in [lan, mic] {
            assert!(path.allows_source(&config, &peer, "mic"));
            assert!(path.allows_source(&config, &peer, "other"));
        }
        config.selected_inputs.as_mut().unwrap().remove(0);
        for path in [lan, mic] {
            assert!(!path.allows_source(&config, &peer, "mic"));
            assert!(path.allows_source(&config, &peer, "other"));
        }
        assert!(speaker.authorized(&config, &peer, Speaker).is_some());
        config.peers[0].direct_audio_port = Some(42472);
        assert!(mic.authorized(&config, &peer, Microphone).is_none());
        assert!(speaker.authorized(&config, &peer, Speaker).is_none());
        assert!(lan.authorized(&config, &peer, Microphone).is_some());
        config.selected_inputs.as_mut().unwrap().clear();
        assert!(lan.authorized(&config, &peer, Microphone).is_none());
        config.selected_inputs = Some(vec!["mic".into()]);
        config.peers[0] = peer.clone();
        config.peers[0].pending_until = Some(123);
        assert!(lan.authorized(&config, &peer, Microphone).is_none());
        assert!(lan.authorized(&config, &peer, Speaker).is_none());
    }
}
