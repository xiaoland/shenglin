use anyhow::{bail, Result};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use shenglin_core::AudioKind;
use std::{
    fs::{self, File, OpenOptions},
    path::{Path, PathBuf},
};
use windows::Win32::{
    Foundation::{LocalFree, HLOCAL},
    Security::Cryptography::*,
};

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Peer {
    pub key: Vec<u8>,
    pub name: String,
    pub platform: String,
    pub role: String,
    pub pending_until: Option<i64>,
    #[serde(default, rename = "sources", skip_serializing)]
    pub legacy_sources: Vec<String>,
    #[serde(default)]
    pub direct_audio_port: Option<u16>,
}
impl Peer {
    pub fn id(&self) -> String {
        shenglin_core::service_name(self.key.clone())
    }
    pub fn remote_role(&self) -> &str {
        if self.role == "initiator" {
            "responder"
        } else {
            "initiator"
        }
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub name: String,
    pub enabled: bool,
    pub gain: f32,
    pub network_scope: String,
    // The old speakerEnabled flag required additional per-peer grants.
    // Never interpret it as consent to share with every pairing.
    #[serde(default, rename = "receiveAudio")]
    pub speaker_enabled: bool,
    // None follows hotplug. Some(empty) is an explicit selection of no inputs.
    #[serde(default)]
    pub selected_inputs: Option<Vec<String>>,
    #[serde(default, rename = "sharedSources", skip_serializing)]
    pub legacy_inputs: Vec<String>,
    #[serde(default)]
    pub microphone_enabled: bool,
    #[serde(default)]
    pub mount: Option<crate::microphone::Mount>,
    pub peers: Vec<Peer>,
}
impl Config {
    fn restore_inputs(&mut self) {
        // Keep the previous input selection without granting any new pairing access.
        for peer in &mut self.peers {
            for id in std::mem::take(&mut peer.legacy_sources) {
                if peer.pending_until.is_none() && !self.legacy_inputs.contains(&id) {
                    self.legacy_inputs.push(id);
                }
            }
        }
        if !self.legacy_inputs.is_empty() {
            self.selected_inputs = Some(std::mem::take(&mut self.legacy_inputs));
        }
    }

    pub fn selects(&self, id: &str) -> bool {
        self.selected_inputs
            .as_ref()
            .is_none_or(|ids| ids.iter().any(|s| s == id))
    }

    pub fn allows_coordination(&self, wifi: bool) -> bool {
        self.enabled && (self.network_scope == "lan" || wifi)
    }

    pub fn allows_audio(&self, peer: &Peer, kind: AudioKind) -> bool {
        peer.pending_until.is_none()
            && match kind {
                AudioKind::Microphone => {
                    self.microphone_enabled
                        && self
                            .selected_inputs
                            .as_ref()
                            .is_none_or(|ids| !ids.is_empty())
                }
                AudioKind::Speaker => self.speaker_enabled,
            }
    }

    // Ports are addresses, not grants. Only shared sources and authorized speakers
    // get workers, regardless of whether the route is LAN or direct.
    fn assign_audio_ports(&mut self) -> Result<()> {
        let mut used = std::collections::HashSet::new();
        for peer in &mut self.peers {
            peer.direct_audio_port = peer.direct_audio_port.filter(|port| {
                peer.pending_until.is_none()
                    && (42470..=49150).contains(port)
                    && port % 2 == 0
                    && used.insert(*port)
            });
        }
        let mut available = (42470..=49150).step_by(2).filter(|p| !used.contains(p));
        for peer in &mut self.peers {
            if peer.pending_until.is_none() && peer.direct_audio_port.is_none() {
                peer.direct_audio_port = Some(
                    available
                        .next()
                        .ok_or_else(|| anyhow::anyhow!(tr!(no_port)))?,
                );
            }
        }
        Ok(())
    }
}
impl Default for Config {
    fn default() -> Self {
        Self {
            name: std::env::var("COMPUTERNAME").unwrap_or("Windows".into()),
            enabled: true,
            gain: 0.2,
            network_scope: "lan".into(),
            speaker_enabled: false,
            selected_inputs: None,
            legacy_inputs: vec![],
            microphone_enabled: false,
            mount: None,
            peers: vec![],
        }
    }
}
#[derive(Clone)]
pub struct Store(pub PathBuf);
impl Store {
    pub fn new(path: PathBuf) -> Result<Self> {
        fs::create_dir_all(&path)?;
        private_acl(&path)?;
        let settings = path.join("settings.bin");
        if settings.exists() {
            private_acl(&settings)?;
        }
        Ok(Self(path))
    }
    fn lock_file(&self, name: &str) -> std::io::Result<File> {
        OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(self.0.join(name))
    }
    fn config_lock(&self) -> Result<File> {
        let f = self.lock_file("config.lock")?;
        f.lock_exclusive()?;
        Ok(f)
    }
    pub fn run_lock(&self) -> Result<File> {
        let f = self.lock_file("run.lock")?;
        f.try_lock_exclusive()
            .map_err(|_| anyhow::anyhow!(tr!(already_running)))?;
        Ok(f)
    }
    pub fn is_running(&self) -> Result<bool> {
        let f = self.lock_file("run.lock")?;
        match f.try_lock_exclusive() {
            Ok(()) => Ok(false),
            Err(e) if e.raw_os_error() == fs2::lock_contended_error().raw_os_error() => Ok(true),
            Err(e) => Err(e.into()),
        }
    }
    pub fn load(&self) -> Result<Config> {
        let _lock = self.config_lock()?;
        self.load_unlocked()
    }
    fn load_unlocked(&self) -> Result<Config> {
        let path = self.0.join("settings.bin");
        if !path.exists() {
            return Ok(Config::default());
        }
        let mut c: Config = serde_json::from_slice(&protect(fs::read(path)?, false)?)?;
        if c.peers.len() > 32
            || !c.gain.is_finite()
            || !(0.0..=0.5).contains(&c.gain)
            || !matches!(c.network_scope.as_str(), "wifi" | "lan")
            || c.peers
                .iter()
                .any(|p| p.key.len() != 32 || !matches!(p.role.as_str(), "initiator" | "responder"))
        {
            bail!(tr!(invalid_config));
        }
        let now = crate::wire::now();
        c.peers
            .retain(|p| p.pending_until.is_none_or(|deadline| deadline > now));
        c.restore_inputs();
        c.assign_audio_ports()?;
        Ok(c)
    }
    pub fn change(&self, change: impl FnOnce(&mut Config) -> Result<()>) -> Result<()> {
        let _lock = self.config_lock()?;
        let mut c = self.load_unlocked()?;
        change(&mut c)?;
        c.assign_audio_ports()?;
        atomic(
            &self.0.join("settings.bin"),
            &protect(serde_json::to_vec(&c)?, true)?,
        )
    }
    pub fn stage(&self, peer: Peer) -> Result<()> {
        self.change(|c| {
            c.peers.retain(|p| p.key != peer.key);
            if c.peers.len() >= 32 {
                bail!(tr!(pairing_limit));
            }
            c.peers.push(peer);
            Ok(())
        })
    }
}
pub fn atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let temp = path.with_extension("tmp");
    {
        use std::io::Write;
        let mut f = File::create(&temp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    fs::rename(temp, path)?;
    Ok(())
}
fn protect(mut bytes: Vec<u8>, encrypt: bool) -> Result<Vec<u8>> {
    let input = CRYPT_INTEGER_BLOB {
        cbData: bytes.len().try_into()?,
        pbData: bytes.as_mut_ptr(),
    };
    let mut output = CRYPT_INTEGER_BLOB::default();
    unsafe {
        if encrypt {
            CryptProtectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_LOCAL_MACHINE | CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )?;
        } else {
            CryptUnprotectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )?;
        }
        let data = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(data)
    }
}

// Machine DPAPI is shared by the service and administrator CLI; ACLs restrict decryption access.
fn private_acl(path: &Path) -> Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows::{
        core::{w, PCWSTR},
        Win32::Security::{Authorization::*, *},
    };
    let path: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
    unsafe {
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            w!("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"),
            1,
            &mut descriptor,
            None,
        )?;
        let result = SetFileSecurityW(
            PCWSTR(path.as_ptr()),
            DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
            descriptor,
        )
        .ok();
        LocalFree(Some(HLOCAL(descriptor.0)));
        result.map_err(|e| anyhow::anyhow!(tr!(secure_directory, e)))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn old_profile_cannot_grant_access_to_all_devices() {
        let mut old = serde_json::to_value(Config::default()).unwrap();
        old.as_object_mut().unwrap().remove("receiveAudio");
        old["speakerEnabled"] = true.into();
        old["peers"] = serde_json::json!([{"key":vec![3;32],"name":"Mac","platform":"mac",
            "role":"initiator","speakerShared":true,"sources":["usb"]}]);
        let mut saved: Config = serde_json::from_value(old).unwrap();
        saved.restore_inputs();
        assert!(!saved.speaker_enabled && !saved.microphone_enabled);
        assert_eq!(saved.selected_inputs.as_ref().unwrap(), &["usb"]);
        assert!(!saved.allows_audio(&saved.peers[0], AudioKind::Microphone));
        assert_eq!(saved.peers.len(), 1);
    }

    #[test]
    fn legacy_empty_default_and_explicit_empty_have_different_grants() {
        let mut saved = serde_json::to_value(Config::default()).unwrap();
        saved.as_object_mut().unwrap().remove("selectedInputs");
        saved["sharedSources"] = serde_json::json!([]);
        let mut config: Config = serde_json::from_value(saved.clone()).unwrap();
        config.restore_inputs();
        assert!(config.selects("new"));
        config.selected_inputs = Some(vec![]);
        let mut restored: Config =
            serde_json::from_value(serde_json::to_value(config).unwrap()).unwrap();
        restored.restore_inputs();
        assert!(!restored.selects("new"));
        saved["sharedSources"] = serde_json::json!(["front", "usb"]);
        let mut custom: Config = serde_json::from_value(saved).unwrap();
        custom.restore_inputs();
        assert!(custom.selects("front") && custom.selects("usb") && !custom.selects("new"));
    }

    #[test]
    fn audio_ports_follow_confirmed_peers_and_preserve_grants() {
        let first: Peer = serde_json::from_value(serde_json::json!({
            "key": vec![1; 32], "name": "Mac", "platform": "mac", "role": "initiator"
        }))
        .unwrap();
        let mut second = first.clone();
        second.key = vec![2; 32];
        second.pending_until = Some(123);
        let mut config = Config {
            peers: vec![first.clone(), second.clone()],
            ..Config::default()
        };
        config.assign_audio_ports().unwrap();
        assert_eq!(config.peers[0].direct_audio_port, Some(42470));
        assert_eq!(config.peers[1].direct_audio_port, None);
        assert!(!config.allows_audio(&first, AudioKind::Microphone));
        assert!(config.selects("usb"));
        config.selected_inputs = Some(vec!["usb".into()]);
        assert!(!config.selects("new"));
        config.microphone_enabled = true;
        config.speaker_enabled = true;
        for kind in [AudioKind::Microphone, AudioKind::Speaker] {
            assert!(config.allows_audio(&first, kind));
            assert!(!config.allows_audio(&second, kind));
        }
        config.peers[1].pending_until = None;
        config.assign_audio_ports().unwrap();
        assert_eq!(config.peers[1].direct_audio_port, Some(42472));
        config.peers.remove(0);
        config.assign_audio_ports().unwrap();
        assert_eq!(config.peers[0].direct_audio_port, Some(42472));
        assert!(config.allows_audio(&config.peers[0], AudioKind::Speaker));
        assert!(config.allows_audio(&config.peers[0], AudioKind::Microphone));
        config.peers[0].platform = "android".into();
        config.assign_audio_ports().unwrap();
        assert_eq!(config.peers[0].direct_audio_port, Some(42472));
        assert!(config.allows_audio(&config.peers[0], AudioKind::Speaker));
    }
}
