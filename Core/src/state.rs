use super::*;

// Only the handshake may issue replies. Application events always carry verified data.
#[derive(Debug, uniffi::Enum)]
pub enum StateEvent {
    Reply { line: String },
    Connected { wifi: bool },
    Name { name: String },
    Update { update: PeerUpdate },
    Ack { ack: PeerAck },
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
enum Frame {
    Challenge {
        nonce: String,
    },
    Proof {
        nonce: String,
        signature: String,
        #[serde(
            default,
            deserialize_with = "evidence",
            skip_serializing_if = "Option::is_none"
        )]
        medium: Option<String>,
        #[serde(
            default,
            rename = "mediumSignature",
            deserialize_with = "evidence",
            skip_serializing_if = "Option::is_none"
        )]
        medium_signature: Option<String>,
    },
    Ready,
    Name {
        name: RustNameClaim,
    },
    Update {
        update: PeerUpdate,
    },
    Ack {
        ack: PeerAck,
    },
}

// A malformed optional medium cannot confer Wi-Fi access or invalidate LAN identity.
fn evidence<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    Ok(serde_json::Value::deserialize(d)?
        .as_str()
        .map(str::to_owned))
}

impl Frame {
    fn line(self) -> String {
        serde_json::to_string(&self).expect("finite state fields")
    }
}

#[derive(Debug, PartialEq, uniffi::Enum)]
pub enum StateAction {
    Wait { millis: i64 },
    Renew { millis: i64 },
    Disconnect,
}

enum Phase {
    Challenge,
    Proof,
    Ready(bool),
    Connected(Published),
}

#[derive(Default)]
struct Published {
    name: String,
    sent: Option<i64>,
}

#[derive(uniffi::Object)]
pub struct StateSession {
    key: Vec<u8>,
    local: String,
    remote: String,
    medium: Option<String>,
    nonce: String,
    phase: Mutex<Phase>,
    proof: LinkProof,
}

impl StateSession {
    // Socket callbacks and the maintenance timer are independent. A late receipt
    // must never revive the connection before the platform gets to close it.
    fn live_phase(
        &self,
        elapsed_millis: i64,
    ) -> Result<std::sync::MutexGuard<'_, Phase>, CoreError> {
        let phase = self.phase.lock().unwrap();
        if self.proof.phase(elapsed_millis) == LinkPhase::Expired {
            return Err(CoreError::Expired);
        }
        Ok(phase)
    }
}

#[uniffi::export]
impl StateSession {
    #[uniffi::constructor]
    pub fn new(
        key: Vec<u8>,
        local: String,
        remote: String,
        medium: Option<String>,
    ) -> Result<Self, CoreError> {
        Ok(Self {
            key,
            local,
            remote,
            medium,
            nonce: B64.encode(random_bytes(16)?),
            phase: Mutex::new(Phase::Challenge),
            proof: LinkProof::default(),
        })
    }

    pub fn challenge(&self) -> String {
        Frame::Challenge {
            nonce: self.nonce.clone(),
        }
        .line()
    }

    /// Only the transport owns the clock and socket. Sending does not extend peer proof.
    pub fn next_action(&self, elapsed_millis: i64) -> StateAction {
        let phase = self.phase.lock().unwrap();
        let Phase::Connected(last) = &*phase else {
            return StateAction::Disconnect;
        };
        let LinkPhase::Verified { remaining_ms } = self.proof.phase(elapsed_millis) else {
            return StateAction::Disconnect;
        };
        const PERIOD: i64 = 5_000;
        match last
            .sent
            .map(|at| at.saturating_add(PERIOD).saturating_sub(elapsed_millis))
        {
            Some(due) if due > 0 => StateAction::Wait {
                millis: due.min(remaining_ms),
            },
            _ => StateAction::Renew {
                millis: PERIOD.min(remaining_ms),
            },
        }
    }

    /// Renaming alone never consumes a revision or postpones the next renewal.
    pub fn publish(
        &self,
        name: String,
        update: Option<PeerUpdate>,
        elapsed_millis: i64,
    ) -> Result<Vec<String>, CoreError> {
        let mut phase = self.live_phase(elapsed_millis)?;
        let Phase::Connected(last) = &mut *phase else {
            return Err(CoreError::WrongStep);
        };
        let mut lines = Vec::new();
        let name = sign_name(name, self.key.clone());
        if last.name != name.name {
            last.name = name.name.clone();
            lines.push(Frame::Name { name }.line());
        }
        if let Some(update) = update {
            last.sent = Some(elapsed_millis);
            self.proof.sent(update.clone());
            lines.push(Frame::Update { update }.line());
        }
        Ok(lines)
    }

    pub fn receive(
        &self,
        line: String,
        now: i64,
        elapsed_millis: i64,
    ) -> Result<StateEvent, CoreError> {
        let frame = serde_json::from_str(&line).map_err(|_| CoreError::InvalidMessage)?;
        let mut phase = self.live_phase(elapsed_millis)?;
        let key = self.key.clone();
        let remote = self.remote.clone();
        let event = match (&*phase, frame) {
            (Phase::Challenge, Frame::Challenge { nonce })
                if B64.decode(&nonce).is_ok_and(|n| n.len() == 16) =>
            {
                let medium = self.medium.clone();
                let medium_signature = medium
                    .as_ref()
                    .map(|m| {
                        network_medium_proof_sign(
                            self.local.clone(),
                            nonce.clone(),
                            m.clone(),
                            key.clone(),
                        )
                    })
                    .transpose()?;
                let signature = wifi_proof_sign(self.local.clone(), nonce.clone(), key);
                *phase = Phase::Proof;
                StateEvent::Reply {
                    line: Frame::Proof {
                        nonce,
                        signature,
                        medium,
                        medium_signature,
                    }
                    .line(),
                }
            }
            (
                Phase::Proof,
                Frame::Proof {
                    nonce,
                    signature,
                    medium,
                    medium_signature,
                },
            ) if nonce == self.nonce
                && wifi_proof_valid(
                    signature.clone(),
                    remote.clone(),
                    nonce.clone(),
                    key.clone(),
                ) =>
            {
                let wifi = self.medium.as_deref() == Some("wifi")
                    && medium.as_deref() == Some("wifi")
                    && medium_signature.is_some_and(|s| {
                        network_medium_proof_valid(s, remote, nonce, "wifi".into(), key)
                    });
                *phase = Phase::Ready(wifi);
                StateEvent::Reply {
                    line: Frame::Ready.line(),
                }
            }
            (Phase::Ready(wifi), Frame::Ready) => {
                let event = StateEvent::Connected { wifi: *wifi };
                self.proof.confirm(elapsed_millis);
                *phase = Phase::Connected(Published::default());
                event
            }
            (Phase::Connected(_), Frame::Name { name })
                if valid_name(name.clone(), key.clone()) =>
            {
                StateEvent::Name { name: name.name }
            }
            (Phase::Connected(_), Frame::Update { update })
                if valid_update(update.clone(), key.clone(), remote.clone(), now) =>
            {
                StateEvent::Update { update }
            }
            (Phase::Connected(_), Frame::Ack { ack })
                if self.proof.accept(
                    ack.clone(),
                    key.clone(),
                    remote.clone(),
                    now,
                    elapsed_millis,
                ) =>
            {
                StateEvent::Ack { ack }
            }
            _ => return Err(CoreError::InvalidMessage),
        };
        Ok(event)
    }
}

#[uniffi::export]
pub fn state_ack(ack: PeerAck) -> String {
    Frame::Ack { ack }.line()
}
