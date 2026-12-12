use std::{path::PathBuf, process::Command};

// 帮助、版本和网络查询必须可在安装前运行，不能先创建或收紧配置目录权限。
#[test]
fn informational_commands_do_not_touch_configuration() {
    let directory = std::env::temp_dir().join(format!("shenglin-cli-check-{}", std::process::id()));
    assert!(!directory.exists());
    for command in ["--help", "--version", "networks"] {
        let output = Command::new(env!("CARGO_BIN_EXE_shenglin"))
            .args([command, "--data"])
            .arg(&directory)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let text = String::from_utf8(output.stdout).unwrap();
        if command == "--version" {
            assert!(text.contains(env!("CARGO_PKG_VERSION")));
        }
        assert!(
            !PathBuf::from(&directory).exists(),
            "{command} created configuration"
        );
    }
}

#[test]
fn language_changes_messages_but_preserves_commands_and_json() {
    for (tag, title, error) in [
        (
            "en-US",
            "Shenglin for Windows",
            "takes no additional arguments",
        ),
        ("zh-CN", "声邻 Windows", "不接受额外参数"),
        ("zh-HK", "聲鄰 Windows", "不接受額外參數"),
        ("zh-Hant-CN", "聲鄰 Windows", "不接受額外參數"),
        ("zh-Hans-TW", "声邻 Windows", "不接受额外参数"),
        (
            "de",
            "Shenglin for Windows",
            "takes no additional arguments",
        ),
    ] {
        let run = |args: &[&str]| {
            Command::new(env!("CARGO_BIN_EXE_shenglin"))
                .env("SHENGLIN_LANG", tag)
                .args(args)
                .output()
                .unwrap()
        };
        let help = String::from_utf8(run(&["help"]).stdout).unwrap();
        assert!(
            help.starts_with(title) && help.contains("--bind"),
            "{tag}: {help}"
        );
        let invalid = run(&["networks", "extra"]);
        assert!(!invalid.status.success());
        let stderr = String::from_utf8(invalid.stderr).unwrap();
        assert!(
            stderr.contains("networks") && stderr.contains(error),
            "{tag}: {stderr}"
        );
        let json: serde_json::Value = serde_json::from_slice(&run(&["networks"]).stdout).unwrap();
        assert!(json.is_array());
    }
}
