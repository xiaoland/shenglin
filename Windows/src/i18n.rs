use std::{fs, path::PathBuf, sync::LazyLock};
use windows::Win32::Globalization::GetUserDefaultUILanguage;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Language {
    English,
    Simplified,
    Traditional,
}

fn language(tag: &str) -> Language {
    use Language::*;
    let normalized = tag.to_ascii_lowercase();
    let mut parts = normalized.split(['-', '_']);
    if parts.next() != Some("zh") {
        return English;
    }
    match parts.next() {
        Some("hant" | "hk" | "mo" | "tw") => Traditional,
        _ => Simplified,
    }
}

fn preference_path() -> anyhow::Result<PathBuf> {
    Ok(PathBuf::from(
        std::env::var_os("LOCALAPPDATA").ok_or_else(|| anyhow::anyhow!("LOCALAPPDATA"))?,
    )
    .join("Shenglin")
    .join("language"))
}

fn preference() -> anyhow::Result<String> {
    match fs::read_to_string(preference_path()?) {
        Ok(tag) if matches!(tag.as_str(), "en" | "zh-Hans" | "zh-Hant") => Ok(tag),
        Ok(_) => Ok("system".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok("system".into()),
        Err(e) => Err(e.into()),
    }
}

pub static LANGUAGE: LazyLock<Language> = LazyLock::new(|| {
    if let Ok(tag) = std::env::var("SHENGLIN_LANG") {
        return language(&tag);
    }
    if let Ok(tag) = preference() {
        if tag != "system" {
            return language(&tag);
        }
    }
    // Windows UI LANGIDs for Taiwan, Hong Kong, Macao, PRC and Singapore.
    match unsafe { GetUserDefaultUILanguage() } {
        0x0404 | 0x0c04 | 0x1404 | 0x7c04 => Language::Traditional,
        0x0804 | 0x1004 | 0x0004 => Language::Simplified,
        _ => Language::English,
    }
});

// Compile-check format arguments in every language. Plain labels stay borrowed.
macro_rules! localized {
    ($en:literal, $cn:literal, $tw:literal) => {
        match *crate::i18n::LANGUAGE {
            crate::i18n::Language::English => $en,
            crate::i18n::Language::Simplified => $cn,
            crate::i18n::Language::Traditional => $tw,
        }
    };
    ($en:literal, $cn:literal, $tw:literal, $($arg:expr),+) => {
        match *crate::i18n::LANGUAGE {
            crate::i18n::Language::English => format!($en, $($arg),+),
            crate::i18n::Language::Simplified => format!($cn, $($arg),+),
            crate::i18n::Language::Traditional => format!($tw, $($arg),+),
        }
    };
}

macro_rules! tr {
    (status_write_failed, $error:expr) => { localized!("Could not update status. Retrying: {:#}", "无法更新运行状态，将重试：{:#}", "無法更新執行狀態，將重試：{:#}", $error) };
    (ack_timeout) => { localized!("Device acknowledgment timed out", "设备回执超时", "裝置回執超時") };
    (activation) => { localized!("Pairing activates after the service starts and both devices authenticate. Run status to check.", "服务运行且完成双向认证后激活配对；用 status 查看结果。", "服務執行且完成雙向認證後啟用配對；用 status 檢視結果。") };
    (already_running) => { localized!("Shenglin service is already running", "声邻服务已在运行", "聲鄰服務已在執行") };
    (audio_authentication, $($arg:expr),+) => { localized!("{} authentication failed", "{}认证失败", "{}認證失敗", $($arg),+) };
    (authentication_failed) => { localized!("Device authentication failed", "设备认证失败", "裝置認證失敗") };
    (bind_address) => { localized!("--bind requires the IPv4 address of a physical network adapter", "--bind 需要物理网络 IPv4 地址", "--bind 需要實體網路 IPv4 位址") };
    (buffer_full) => { localized!("Playback buffer full", "播放缓冲已满", "播放緩衝已滿") };
    (choose_network) => { localized!("Run networks, then use --bind to select an active Wi-Fi or Ethernet address", "请用 networks 查看物理网络，再用 --bind 指定活动的 Wi-Fi 或以太网地址", "請用 networks 檢視實體網路，再用 --bind 指定活動的 Wi-Fi 或乙太網路位址") };
    (closed) => { localized!("Connection closed", "连接已关闭", "連線已關閉") };
    (connection_error, $($arg:expr),+) => { localized!("Device connection failed: {}", "设备连接失败：{}", "裝置連線失敗：{}", $($arg),+) };
    (control_too_long) => { localized!("Control message too long", "控制消息过长", "控制訊息過長") };
    (device) => { localized!("Device", "设备", "裝置") };
    (direct_disabled) => { localized!("Cross-network audio disabled", "已关闭跨网音频", "已關閉跨網音訊") };
    (direct_enabled, $($arg:expr),+) => { localized!("Cross-network audio allowed. Microphone TCP {}, speaker TCP {}. Enable each sharing permission separately.", "已允许跨网音频。麦克风 TCP {}，扬声器 TCP {}。各自的共享授权仍需单独开启。", "已允許跨網音訊。麥克風 TCP {}，揚聲器 TCP {}。各自的分享授權仍需單獨開啟。", $($arg),+) };
    (direct_usage) => { localized!("Usage: direct on|off <Mac peer ID>", "用法：direct on|off <Mac peer ID>", "用法：direct on|off <Mac peer ID>") };
    (enabled_usage) => { localized!("Usage: enabled on|off", "用法：enabled on|off", "用法：enabled on|off") };
    (error, $($arg:expr),+) => { localized!("Shenglin: {:#}", "声邻：{:#}", "聲鄰：{:#}", $($arg),+) };
    (expired_pairing) => { localized!("Pairing expired or removed", "配对已过期或移除", "配對已過期或移除") };
    (extra_arguments, $($arg:expr),+) => { localized!("{} takes no additional arguments", "{} 不接受额外参数", "{} 不接受額外參數", $($arg),+) };
    (frame_too_long) => { localized!("Status frame too long", "状态帧过长", "狀態幀過長") };
    (gain_range) => { localized!("Gain must be between 0 and 0.5", "增益必须在0至0.5之间", "增益必須在0至0.5之間") };
    (gain_usage) => { localized!("Usage: gain <0..0.5>", "用法：gain <0..0.5>", "用法：gain <0..0.5>") };
    (help, $($arg:expr),+) => { localized!("Shenglin for Windows {}\nserve | pair [device-name code] | discover | status | sources | networks\nshare|unshare <peer ID> <input ID> | remove <peer ID> | enabled on|off | scope lan|wifi | gain <0..0.5> | name <name>\nspeaker on|off | speaker allow|deny <Mac peer ID>\ndirect on|off <Mac peer ID>\nprobe <input ID> <seconds> | version\nlanguage [system|en|zh-Hans|zh-Hant]\nOptions: --data <private data directory> --bind <local physical adapter IPv4>", "声邻 Windows {}\nserve | pair [设备名称 验证码] | discover | status | sources | networks\nshare|unshare <peer ID> <输入 ID> | remove <peer ID> | enabled on|off | scope lan|wifi | gain <0..0.5> | name <名称>\nspeaker on|off | speaker allow|deny <Mac peer ID>\ndirect on|off <Mac peer ID>\nprobe <输入 ID> <秒数> | version\nlanguage [system|en|zh-Hans|zh-Hant]\n选项：--data <私有数据目录> --bind <本机物理网络 IPv4>", "聲鄰 Windows {}\nserve | pair [裝置名稱 驗證碼] | discover | status | sources | networks\nshare|unshare <peer ID> <輸入 ID> | remove <peer ID> | enabled on|off | scope lan|wifi | gain <0..0.5> | name <名稱>\nspeaker on|off | speaker allow|deny <Mac peer ID>\ndirect on|off <Mac peer ID>\nprobe <輸入 ID> <秒數> | version\nlanguage [system|en|zh-Hans|zh-Hant]\n選項：--data <私有資料目錄> --bind <本機實體網路 IPv4>", $($arg),+) };
    (inactive_pairing) => { localized!("Pairing inactive", "配对未激活", "配對未啟用") };
    (incomplete_authentication) => { localized!("Authentication incomplete", "认证未完成", "認證未完成") };
    (input_missing) => { localized!("Input not found", "输入不存在", "輸入不存在") };
    (invalid_ack) => { localized!("Invalid acknowledgment", "回执无效", "回執無效") };
    (invalid_challenge) => { localized!("Invalid challenge", "挑战无效", "挑戰無效") };
    (invalid_config) => { localized!("Invalid configuration", "配置无效", "設定無效") };
    (invalid_length) => { localized!("Invalid audio frame length", "音频帧长度无效", "音訊幀長度無效") };
    (invalid_mic_request) => { localized!("Invalid microphone request", "麦克风请求无效", "麥克風請求無效") };
    (invalid_packet) => { localized!("Invalid speaker audio packet format", "扬声器音频包格式无效", "揚聲器音訊包格式無效") };
    (invalid_sample) => { localized!("Non-finite audio sample", "非有限音频样本", "非有限音訊樣本") };
    (invalid_speaker_request) => { localized!("Invalid speaker request", "扬声器请求无效", "揚聲器請求無效") };
    (invalid_speaker_sample) => { localized!("Invalid sample in speaker audio", "扬声器音频包含无效样本", "揚聲器音訊包含無效樣本") };
    (invalid_step) => { localized!("Invalid authentication step", "认证步骤无效", "認證步驟無效") };
    (invalid_type) => { localized!("Invalid status message type", "状态消息类型无效", "狀態訊息型別無效") };
    (message_too_long) => { localized!("Network message too long", "网络消息过长", "網路訊息過長") };
    (mic_operation) => { localized!("Unsupported microphone operation", "不支持的麦克风操作", "不支援的麥克風操作") };
    (microphone) => { localized!("Microphone", "麦克风", "麥克風") };
    (missing_input) => { localized!("Missing input device", "缺少输入设备", "缺少輸入裝置") };
    (name_length) => { localized!("Name must be 1–24 bytes", "名称为1至24字节", "名稱為1至24位元組") };
    (name_signature) => { localized!("Invalid name signature", "名称签名错误", "名稱簽署錯誤") };
    (network_changed) => { localized!("Physical network changed. Waiting for the service to rediscover it.", "物理网络已变更；等待服务重新发现网络", "實體網路已變更；等待服務重新發現網路") };
    (network_required) => { localized!("Status connections require a physical network", "状态连接需要物理网络", "狀態連線需要實體網路") };
    (no_active_mac) => { localized!("No active Mac pairing found", "找不到已激活的 Mac 配对", "找不到已啟用的 Mac 配對") };
    (no_active_peer) => { localized!("Active peer not found", "已激活的 peer 不存在", "已啟用的 peer 不存在") };
    (no_candidate) => { localized!("No device found for pairing", "未发现配对设备", "未發現配對裝置") };
    (no_playback_buffer) => { localized!("The default playback device did not provide an audio buffer", "默认播放设备未提供音频缓冲", "預設播放裝置未提供音訊緩衝") };
    (no_port) => { localized!("No audio ports available", "没有可分配的音频端口", "沒有可分配的音訊連接埠") };
    (not_allowed) => { localized!("Reception off or Mac not authorized", "接收已关闭或 Mac 尚未获得授权", "接收已關閉或 Mac 尚未獲得授權") };
    (not_input) => { localized!("Device is not a microphone input", "设备不是麦克风输入", "裝置不是麥克風輸入") };
    (not_shared) => { localized!("Sharing not authorized for this device", "此设备未授权共享", "此裝置未授權分享") };
    (option_missing, $($arg:expr),+) => { localized!("Missing value for {}", "{} 缺少值", "{} 缺少值", $($arg),+) };
    (pair_usage) => { localized!("Usage: pair [device-name code]", "用法：pair [设备名称 验证码]", "用法：pair [裝置名稱 驗證碼]") };
    (pairing_failure, $($arg:expr),+) => { localized!("Pairing failed: {}", "配对失败：{}", "配對失敗：{}", $($arg),+) };
    (pairing_limit) => { localized!("You can pair up to 32 devices", "最多配对32台设备", "最多配對32台裝置") };
    (pairing_timeout) => { localized!("Pairing timed out or no attempts left", "配对超时或尝试次数用尽", "配對超時或嘗試次數用盡") };
    (peer_error, $($arg:expr),+) => { localized!("Device {}: {}", "设备 {}：{}", "裝置 {}：{}", $($arg),+) };
    (peer_missing) => { localized!("Peer not found", "peer 不存在", "peer 不存在") };
    (playback_error, $($arg:expr),+) => { localized!("Playback failed: {}", "播放失败：{}", "播放失敗：{}", $($arg),+) };
    (probe_usage) => { localized!("Usage: probe <input ID> <seconds>", "用法：probe <输入 ID> <秒数>", "用法：probe <輸入 ID> <秒數>") };
    (read_network, $($arg:expr),+) => { localized!("Could not read network interfaces: {}", "无法读取网络接口：{}", "無法讀取網路介面：{}", $($arg),+) };
    (remove_usage) => { localized!("Usage: remove <peer ID>", "用法：remove <peer ID>", "用法：remove <peer ID>") };
    (sample_duration) => { localized!("Sample duration must be 1–60 seconds", "采样时长为1至60秒", "取樣時長為1至60秒") };
    (scope_usage) => { localized!("Usage: scope lan|wifi", "用法：scope lan|wifi", "用法：scope lan|wifi") };
    (secure_directory, $($arg:expr),+) => { localized!("Could not secure the data directory. Use an administrator terminal: {}", "无法保护数据目录；请使用管理员终端：{}", "無法保護資料目錄；請使用管理員終端：{}", $($arg),+) };
    (sequence_exhausted) => { localized!("Sequence numbers exhausted", "序号耗尽", "序號耗盡") };
    (service_error, $($arg:expr),+) => { localized!("{} service failed: {}", "{}服务失败：{}", "{}服務失敗：{}", $($arg),+) };
    (share_usage) => { localized!("Usage: share|unshare <peer ID> <input ID>", "用法：share|unshare <peer ID> <输入 ID>", "用法：share|unshare <peer ID> <輸入 ID>") };
    (sharing_updated) => { localized!("Sharing permissions updated", "共享授权已更新", "分享授權已更新") };
    (speaker) => { localized!("Speaker", "扬声器", "揚聲器") };
    (speaker_busy) => { localized!("Another Mac is streaming audio", "另一台 Mac 正在投放", "另一台 Mac 正在投放") };
    (speaker_disabled) => { localized!("Speaker reception disabled", "扬声器接收已关闭", "揚聲器接收已關閉") };
    (speaker_enabled) => { localized!("Speaker reception enabled", "扬声器接收已开启", "揚聲器接收已開啟") };
    (speaker_operation) => { localized!("Unsupported speaker operation", "不支持的扬声器操作", "不支援的揚聲器操作") };
    (speaker_updated) => { localized!("Speaker access updated", "扬声器授权已更新", "揚聲器授權已更新") };
    (speaker_usage) => { localized!("Usage: speaker on|off or speaker allow|deny <Mac peer ID>", "用法：speaker on|off 或 speaker allow|deny <Mac peer ID>", "用法：speaker on|off 或 speaker allow|deny <Mac peer ID>") };
    (status_signature) => { localized!("Invalid status signature or lease", "状态签名或租约无效", "狀態簽署或租約無效") };
    (stopping) => { localized!("Stopping", "正在停止", "正在停止") };
    (streaming) => { localized!("This input is already streaming to that peer", "此输入已在向该 peer 传输", "此輸入已在向該 peer 傳輸") };
    (timeout) => { localized!("Network operation timed out", "网络操作超时", "網路操作超時") };
    (unconfirmed) => { localized!("Pairing unconfirmed", "配对未确认", "配對未確認") };
    (unknown_command) => { localized!("Unknown command. Run help for usage.", "未知命令；运行 help 查看用法", "未知命令；執行 help 檢視用法") };
}

// The CLI's preference belongs to the interactive user, independent of service data.
pub fn language_command(args: &[String]) -> anyhow::Result<()> {
    match args {
        [] => println!("{}", preference()?),
        [tag] if matches!(tag.as_str(), "system" | "en" | "zh-Hans" | "zh-Hant") => {
            let path = preference_path()?;
            fs::create_dir_all(path.parent().unwrap())?;
            crate::store::atomic(&path, tag.as_bytes())?;
            println!("{tag}");
        }
        _ => anyhow::bail!(localized!(
            "Usage: shenglin language [system|en|zh-Hans|zh-Hant]",
            "用法：shenglin language [system|en|zh-Hans|zh-Hant]",
            "用法：shenglin language [system|en|zh-Hans|zh-Hant]"
        )),
    }
    Ok(())
}
