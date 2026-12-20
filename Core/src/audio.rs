use super::{
    authentication_matches, mac, random_bytes, CoreError, Deserialize, Engine, Mutex, Serialize,
    B64,
};
use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use serde_json::json;

const DOMAIN: &[u8] = b"Shenglin-Microphone-v1";
pub const AUDIO_MAX_PLAINTEXT: usize = 16_384;

/// Each direction uses its pairing role, independently of which peer captures audio.
#[uniffi::export]
pub fn audio_session_key(
    key: Vec<u8>,
    server_nonce: Vec<u8>,
    client_nonce: Vec<u8>,
    role: String,
) -> Result<Vec<u8>, CoreError> {
    if key.len() != 32
        || server_nonce.len() != 32
        || client_nonce.len() != 32
        || !matches!(role.as_str(), "initiator" | "responder")
    {
        return Err(CoreError::InvalidMessage);
    }
    let mut context = DOMAIN.to_vec();
    context.extend_from_slice(&server_nonce);
    context.extend_from_slice(&client_nonce);
    context.extend_from_slice(role.as_bytes());
    Ok(mac(&key, &context))
}

fn nonce(sequence: u64) -> [u8; 12] {
    let mut nonce = [0; 12];
    nonce[4..].copy_from_slice(&sequence.to_be_bytes());
    nonce
}

#[uniffi::export]
pub fn audio_seal(key: Vec<u8>, sequence: u64, plaintext: Vec<u8>) -> Result<Vec<u8>, CoreError> {
    if plaintext.is_empty() || plaintext.len() > AUDIO_MAX_PLAINTEXT || sequence == u64::MAX {
        return Err(CoreError::InvalidMessage);
    }
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| CoreError::InvalidMessage)?;
    cipher
        .encrypt(
            Nonce::from_slice(&nonce(sequence)),
            Payload {
                msg: &plaintext,
                aad: DOMAIN,
            },
        )
        .map_err(|_| CoreError::CryptoFailed)
}

#[uniffi::export]
pub fn audio_open(key: Vec<u8>, sequence: u64, ciphertext: Vec<u8>) -> Result<Vec<u8>, CoreError> {
    if ciphertext.len() <= 16 || ciphertext.len() > AUDIO_MAX_PLAINTEXT + 16 || sequence == u64::MAX
    {
        return Err(CoreError::InvalidMessage);
    }
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|_| CoreError::InvalidMessage)?;
    cipher
        .decrypt(
            Nonce::from_slice(&nonce(sequence)),
            Payload {
                msg: &ciphertext,
                aad: DOMAIN,
            },
        )
        .map_err(|_| CoreError::CryptoFailed)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum AudioKind {
    Microphone,
    Speaker,
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum SessionService {
    Audio { kind: AudioKind },
    Coordination,
}

impl SessionService {
    fn proof(self, stage: &str, key: &[u8]) -> String {
        let kind = match self {
            Self::Audio {
                kind: AudioKind::Microphone,
            } => "microphone",
            Self::Audio {
                kind: AudioKind::Speaker,
            } => "speaker",
            Self::Coordination => "coordination",
        };
        B64.encode(mac(key, format!("{kind}-{stage}|1").as_bytes()))
    }
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(tag = "operation", rename_all = "lowercase")]
pub enum AudioRequest {
    Probe,
    List,
    Stream {
        #[serde(rename = "sourceID")]
        source: String,
    },
    Play,
}

#[uniffi::export]
pub fn decode_audio_request(kind: AudioKind, frame: Vec<u8>) -> Result<AudioRequest, CoreError> {
    let Some((&1, json)) = frame.split_first() else {
        return Err(CoreError::InvalidMessage);
    };
    let request = serde_json::from_slice(json).map_err(|_| CoreError::InvalidMessage)?;
    match (kind, &request) {
        (_, AudioRequest::Probe)
        | (AudioKind::Microphone, AudioRequest::List | AudioRequest::Stream { .. })
        | (AudioKind::Speaker, AudioRequest::Play) => Ok(request),
        _ => Err(CoreError::InvalidMessage),
    }
}

#[uniffi::export]
pub fn encode_audio_request(request: AudioRequest) -> Vec<u8> {
    let mut frame = vec![1];
    serde_json::to_writer(&mut frame, &request).expect("audio requests only contain strings");
    frame
}

#[derive(Deserialize)]
struct Challenge {
    version: u8,
    nonce: String,
}
#[derive(Deserialize)]
struct Open {
    nonce: String,
    proof: String,
}
#[derive(Deserialize)]
struct Ready {
    proof: String,
}

fn parse<T: serde::de::DeserializeOwned>(line: &str) -> Result<T, CoreError> {
    serde_json::from_str(line).map_err(|_| CoreError::InvalidMessage)
}

#[derive(Clone)]
struct Keys {
    tx: Vec<u8>,
    rx: Vec<u8>,
}
impl Keys {
    fn derive(
        key: Vec<u8>,
        role: String,
        server: Vec<u8>,
        client: Vec<u8>,
    ) -> Result<Self, CoreError> {
        let remote = if role == "initiator" {
            "responder"
        } else {
            "initiator"
        };
        Ok(Self {
            tx: audio_session_key(key.clone(), server.clone(), client.clone(), role)?,
            rx: audio_session_key(key, server, client, remote.into())?,
        })
    }
}

// Only a completed mutual proof creates a record stream. A fresh connection starts both counters at zero.
enum Phase {
    Server {
        key: Vec<u8>,
        role: String,
        nonce: Vec<u8>,
    },
    Client(Keys),
    Active {
        keys: Keys,
        sent: u64,
        received: u64,
    },
}

#[derive(uniffi::Object)]
pub struct AudioSession {
    first: String,
    service: SessionService,
    phase: Mutex<Phase>,
}

#[uniffi::export]
impl AudioSession {
    #[uniffi::constructor]
    pub fn server(service: SessionService, key: Vec<u8>, role: String) -> Result<Self, CoreError> {
        let nonce = random_bytes(32)?;
        let first = json!({"version":1,"nonce":B64.encode(&nonce)}).to_string();
        Ok(Self {
            first,
            service,
            phase: Mutex::new(Phase::Server { key, role, nonce }),
        })
    }

    #[uniffi::constructor]
    pub fn client(
        service: SessionService,
        key: Vec<u8>,
        role: String,
        challenge: String,
    ) -> Result<Self, CoreError> {
        let hello: Challenge = parse(&challenge)?;
        if hello.version != 1 {
            return Err(CoreError::InvalidMessage);
        }
        let server = B64
            .decode(hello.nonce)
            .map_err(|_| CoreError::InvalidMessage)?;
        let nonce = random_bytes(32)?;
        let keys = Keys::derive(key, role, server, nonce.clone())?;
        let first =
            json!({"nonce":B64.encode(nonce),"proof":service.proof("open",&keys.tx)}).to_string();
        Ok(Self {
            first,
            service,
            phase: Mutex::new(Phase::Client(keys)),
        })
    }

    pub fn first_line(&self) -> String {
        self.first.clone()
    }

    pub fn finish(&self, line: String) -> Result<Option<String>, CoreError> {
        let mut phase = self.phase.lock().unwrap();
        let (keys, reply) = match &*phase {
            Phase::Server { key, role, nonce } => {
                let open: Open = parse(&line)?;
                let client = B64
                    .decode(open.nonce)
                    .map_err(|_| CoreError::InvalidMessage)?;
                let keys = Keys::derive(key.clone(), role.clone(), nonce.clone(), client)?;
                if !authentication_matches(open.proof, self.service.proof("open", &keys.rx)) {
                    return Err(CoreError::CryptoFailed);
                }
                let reply = json!({"proof":self.service.proof("ready",&keys.tx)}).to_string();
                (keys, Some(reply))
            }
            Phase::Client(keys) => {
                let ready: Ready = parse(&line)?;
                if !authentication_matches(ready.proof, self.service.proof("ready", &keys.rx)) {
                    return Err(CoreError::CryptoFailed);
                }
                (keys.clone(), None)
            }
            Phase::Active { .. } => return Err(CoreError::WrongStep),
        };
        *phase = Phase::Active {
            keys,
            sent: 0,
            received: 0,
        };
        Ok(reply)
    }

    pub fn seal(&self, frame: Vec<u8>) -> Result<Vec<u8>, CoreError> {
        let mut phase = self.phase.lock().unwrap();
        let Phase::Active { keys, sent, .. } = &mut *phase else {
            return Err(CoreError::WrongStep);
        };
        let cipher = audio_seal(keys.tx.clone(), *sent, frame)?;
        *sent += 1;
        let mut record = (cipher.len() as u32).to_be_bytes().to_vec();
        record.extend(cipher);
        Ok(record)
    }

    pub fn open(&self, cipher: Vec<u8>) -> Result<Vec<u8>, CoreError> {
        let mut phase = self.phase.lock().unwrap();
        let Phase::Active { keys, received, .. } = &mut *phase else {
            return Err(CoreError::WrongStep);
        };
        let frame = audio_open(keys.rx.clone(), *received, cipher)?;
        *received += 1;
        Ok(frame)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn audio_request_requires_a_control_frame_and_stream_source() {
        let decode = |frame: &[u8]| decode_audio_request(AudioKind::Microphone, frame.to_vec());
        assert!(matches!(
            decode(b"\x01{\"operation\":\"stream\",\"sourceID\":\"mic\"}"),
            Ok(AudioRequest::Stream { source }) if source == "mic"
        ));
        assert!(decode(b"\x01{\"operation\":\"stream\"}").is_err());
        assert!(decode(b"\x02{\"operation\":\"play\"}").is_err());
        assert!(decode(b"").is_err());
    }

    #[test]
    fn records_require_mutual_proof_and_are_ordered_in_each_direction() {
        use SessionService::*;
        let microphone = Audio {
            kind: AudioKind::Microphone,
        };
        let server = AudioSession::server(microphone, vec![1; 32], "responder".into()).unwrap();
        let client = |service, role: &str| {
            AudioSession::client(service, vec![1; 32], role.into(), server.first_line()).unwrap()
        };
        for wrong in [
            client(Coordination, "initiator"),
            client(
                Audio {
                    kind: AudioKind::Speaker,
                },
                "initiator",
            ),
            client(microphone, "responder"),
        ] {
            assert!(server.finish(wrong.first_line()).is_err());
            assert!(server.seal(vec![1]).is_err());
        }
        let client = client(microphone, "initiator");
        let ready = server.finish(client.first_line()).unwrap().unwrap();
        assert!(server.finish(client.first_line()).is_err());
        assert!(client.seal(vec![1]).is_err());
        assert!(client.finish(r#"{"proof":"wrong"}"#.into()).is_err());
        assert!(client.finish(ready).unwrap().is_none());
        for (tx, rx) in [(&client, &server), (&server, &client)] {
            let frame = tx.seal(vec![3]).unwrap();
            assert_eq!(frame[..4], 17u32.to_be_bytes());
            let cipher = frame[4..].to_vec();
            assert!(tx.open(cipher.clone()).is_err());
            assert_eq!(rx.open(cipher.clone()).unwrap(), [3]);
            assert!(rx.open(cipher).is_err());
        }
    }

    #[test]
    fn records_bind_session_direction_sequence_and_contents() {
        let key =
            audio_session_key(vec![7; 32], vec![1; 32], vec![2; 32], "initiator".into()).unwrap();
        let other =
            audio_session_key(vec![7; 32], vec![1; 32], vec![2; 32], "responder".into()).unwrap();
        let record = audio_seal(key.clone(), 0, b"microphone".to_vec()).unwrap();
        assert_eq!(
            audio_open(key.clone(), 0, record.clone()).unwrap(),
            b"microphone"
        );
        assert!(audio_open(other, 0, record.clone()).is_err());
        assert!(audio_open(key.clone(), 1, record.clone()).is_err());
        let fresh =
            audio_session_key(vec![7; 32], vec![3; 32], vec![2; 32], "initiator".into()).unwrap();
        assert!(audio_open(fresh, 0, record.clone()).is_err());
        let mut corrupt = record;
        corrupt[0] ^= 1;
        assert!(audio_open(key.clone(), 0, corrupt).is_err());
        assert!(audio_seal(key, 0, vec![0; AUDIO_MAX_PLAINTEXT + 1]).is_err());
    }
}
