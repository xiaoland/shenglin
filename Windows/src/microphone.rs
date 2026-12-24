//! LocalSystem exclusively feeds the Shenglin WaveRT capture filter.
use crate::{peer::Live, store::Peer, wire::*};
use anyhow::{bail, ensure, Result};
use serde::{Deserialize, Serialize};
use shenglin_core::{encode_audio_request, AudioRequest};
use std::{
    fs::{File, OpenOptions},
    net::Ipv4Addr,
    os::windows::io::AsRawHandle,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    thread,
    time::Duration,
};
use windows::{
    core::{GUID, PCWSTR},
    Win32::{
        Devices::DeviceAndDriverInstallation::*, Foundation::HANDLE, Media::KernelStreaming::*,
        System::IO::DeviceIoControl,
    },
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Mount {
    pub peer_id: String,
    pub source_id: String,
}

#[repr(C)]
struct Property {
    set: GUID,
    id: u32,
    flags: u32,
}

struct Driver(File);
impl Driver {
    fn open() -> Result<Self> {
        let mut len = 0;
        let flags = CM_GET_DEVICE_INTERFACE_LIST_PRESENT;
        let mut paths;
        unsafe {
            ensure!(
                CM_Get_Device_Interface_List_SizeW(
                    &mut len,
                    &KSCATEGORY_AUDIO,
                    PCWSTR::null(),
                    flags
                ) == CR_SUCCESS,
                "CM interface size"
            );
            paths = vec![0; len as usize];
            ensure!(
                CM_Get_Device_Interface_ListW(&KSCATEGORY_AUDIO, PCWSTR::null(), &mut paths, flags)
                    == CR_SUCCESS,
                "CM interfaces"
            );
        }
        for entry in paths.split(|c| *c == 0) {
            let path = String::from_utf16_lossy(entry).to_ascii_lowercase();
            if !path.starts_with(r"\\?\root#media#") || !path.ends_with(r"\wavemicin") {
                continue;
            }
            let Ok(file) = OpenOptions::new().read(true).write(true).open(&path) else {
                continue;
            };
            let driver = Self(file);
            if driver.demand().is_ok() {
                return Ok(driver);
            }
        }
        bail!(tr!(driver_unavailable))
    }

    fn control(&self, flags: u32, bytes: &mut [u8]) -> Result<u32> {
        let property = Property {
            set: GUID::from_u128(0x9bb3bf67_6f17_42fd_8b25_3c1636437d92),
            id: 1,
            flags,
        };
        let mut returned = 0;
        // Synchronous KS property request. Both buffers live until completion.
        unsafe {
            DeviceIoControl(
                HANDLE(self.0.as_raw_handle()),
                IOCTL_KS_PROPERTY,
                Some((&property as *const Property).cast()),
                std::mem::size_of::<Property>() as u32,
                Some(bytes.as_mut_ptr().cast()),
                bytes.len() as u32,
                Some(&mut returned),
                None,
            )?;
        }
        Ok(returned)
    }
    fn demand(&self) -> Result<u32> {
        let mut value = [0u8; 4];
        ensure!(
            self.control(KSPROPERTY_TYPE_GET, &mut value)? == 4,
            "Invalid capture state"
        );
        Ok(u32::from_le_bytes(value))
    }
}

fn packet(epoch: u32, frame: &[u8]) -> Result<[u8; 1924]> {
    ensure!(frame.len() == 3841 && frame[0] == 2, tr!(invalid_length));
    let mut data = [0; 1924];
    data[..4].copy_from_slice(&epoch.to_le_bytes());
    for (src, dst) in frame[1..]
        .chunks_exact(4)
        .zip(data[4..].chunks_exact_mut(2))
    {
        let sample = f32::from_le_bytes(src.try_into().unwrap());
        ensure!(sample.is_finite(), tr!(invalid_length));
        dst.copy_from_slice(&((sample * 32768.0) as i16).to_le_bytes());
    }
    Ok(data)
}

fn connect(peer: &Peer, ip: Ipv4Addr) -> Result<AudioWire> {
    let name = format!("{}-{}", peer.id(), peer.remote_role());
    let addresses = with_daemon(ip, |daemon| {
        discover(daemon, "_shenglin-mic._tcp.local.", Some(&name), 2)
    })?;
    for (_, addr) in addresses {
        if let Ok(wire) =
            connect_from(ip, addr).and_then(|socket| AudioWire::microphone(socket, peer))
        {
            return Ok(wire);
        }
    }
    bail!(tr!(input_offline))
}

fn response<T: serde::de::DeserializeOwned>(
    wire: &mut AudioWire,
    request: AudioRequest,
) -> Result<T> {
    wire.write(encode_audio_request(request))?;
    let frame = wire.read()?;
    ensure!(frame.first() == Some(&1), tr!(invalid_length));
    Ok(serde_json::from_slice(&frame[1..])?)
}

#[derive(Serialize, Deserialize)]
pub struct Inputs {
    pub sources: Vec<crate::audio::Source>,
}

pub fn sources(peer: &Peer, ip: Ipv4Addr) -> Result<Inputs> {
    let mut wire = connect(peer, ip)?;
    let mut inputs: Inputs = response(&mut wire, AudioRequest::List)?;
    inputs.sources.retain(|s| {
        !s.id.is_empty()
            && s.id.len() <= 512
            && !s.id.contains('\0')
            && s.sample_rate == 48000
            && s.channels == 1
    });
    Ok(inputs)
}

pub fn spawn(
    peer: Peer,
    ip: Ipv4Addr,
    source: String,
    live: Arc<Mutex<Live>>,
    stop: Arc<AtomicBool>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let run = || -> Result<()> {
            let driver = Driver::open()?;
            while !stop.load(Ordering::Relaxed) {
                let epoch = driver.demand()?;
                if epoch == 0 {
                    live.lock().unwrap().input = "idle".into();
                    thread::sleep(Duration::from_millis(60));
                    continue;
                }
                live.lock().unwrap().input = "connecting".into();
                let mut wire = connect(&peer, ip)?;
                if stop.load(Ordering::Relaxed) || driver.demand()? != epoch {
                    continue;
                }
                let format: serde_json::Value = response(
                    &mut wire,
                    AudioRequest::Stream {
                        source: source.clone(),
                    },
                )?;
                ensure!(
                    format["sampleRate"] == 48000
                        && format["channels"] == 1
                        && format["packetFrames"] == 960
                        && format["encoding"] == "f32le",
                    tr!(invalid_length)
                );
                while !stop.load(Ordering::Relaxed) && driver.demand()? == epoch {
                    let mut pcm = packet(epoch, &wire.read()?)?;
                    if stop.load(Ordering::Relaxed) {
                        break;
                    }
                    driver.control(KSPROPERTY_TYPE_SET, &mut pcm)?;
                    let mut state = live.lock().unwrap();
                    if state.input != "streaming" {
                        state.input = "streaming".into();
                    }
                }
            }
            Ok(())
        };
        while !stop.load(Ordering::Relaxed) {
            if let Err(e) = run() {
                live.lock().unwrap().input = e.to_string();
                thread::sleep(Duration::from_millis(500));
            }
        }
        live.lock().unwrap().input.clear();
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validate_and_clip() {
        let mut data = vec![0; 3841];
        data[0] = 2;
        for (i, x) in [-2f32, -0.5, 0.5, 2.0].iter().enumerate() {
            data[1 + 4 * i..5 + 4 * i].copy_from_slice(&x.to_le_bytes())
        }
        assert_eq!(
            &packet(5, &data).unwrap()[..12],
            &[5, 0, 0, 0, 0, 128, 0, 192, 0, 64, 255, 127]
        );
        data[1..5].copy_from_slice(&f32::NAN.to_le_bytes());
        assert!(packet(5, &data).is_err());
        assert!(packet(5, &data[..3840]).is_err());
    }
}
