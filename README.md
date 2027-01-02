<p align="center"><img src="Design/AppIcon.svg" alt="声邻" width="88" height="88"></p>
<h1 align="center">声邻 Shenglin</h1>
<p align="center"><strong>一台设备开始录音，身边的音乐自动调低。录音结束，音量恢复。</strong></p>
<p align="center">Cross-device audio ducking, virtual microphones and remote speakers</p>
<p align="center">
  <a href="https://github.com/xiaoland/shenglin/releases"><img alt="最新版本（含预发布）" src="https://img.shields.io/github/release-pre/xiaoland/shenglin"></a>
  <a href="https://github.com/xiaoland/shenglin/commits/main/"><img alt="最近提交" src="https://img.shields.io/github/last-commit/xiaoland/shenglin"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>
<p align="center"><strong><a href="https://github.com/xiaoland/shenglin/releases">下载 Beta 版</a></strong> · <a href="manuals/安装与分发.md">安装指南</a> · <a href="docs/validation.md">真机测试</a> · <a href="README.en.md">English</a></p>

声邻让 macOS、Android、iPadOS 和 Windows 设备通过局域网直接配对。只想自动调低音量？配对后就能用，无需共享麦克风。

- **跨设备自动降音量**　你在 Mac 上开始语音输入，手机或 iPad 上的音乐就会变轻。只用一台 Mac 时，也能保留通话声音，调低其他应用的音量。安装扩展后，还能单独控制[浏览器标签页](manuals/使用指南.md#浏览器网页)的音量。
- **把手机当电脑麦克风**　在 Android、iPad 或 Windows 上开启麦克风共享，就能在 Mac 的录音或会议应用里选择对应的虚拟麦克风。应用开始使用时才请求采集。
- **把平板当无线音箱**　在 Mac 的系统声音输出里选择已开启接收的 iPad、Android 或 Windows 设备。[远程扬声器](manuals/使用指南.md#远程扬声器)也支持通过 VPN 直连。

## 下载与安装

在 [Releases](https://github.com/xiaoland/shenglin/releases) 展开 **Assets**，下载两台设备各自的安装包。当前为测试版，发布页附有更新说明和校验文件 `SHA256SUMS.txt`。

| 平台 | 安装包 | 安装前须知 |
| --- | --- | --- |
| [macOS 14+](manuals/安装与分发.md#macos) · Apple Silicon | DMG | 开发签名，未经 Apple 公证。远程扬声器需要 macOS 14.2+。 |
| [Android 8+](manuals/安装与分发.md#android) · ARM64 / ARMv7 | APK | 发布版无法覆盖调试版，卸载会丢失配对。 |
| [iPadOS 17+](manuals/安装与分发.md#ipados) | 未签名 IPA | 需自行签名并定期续签。录音检测与音量控制依赖私有接口，系统更新可能影响功能。 |
| [Windows 10/11](Windows/README.md) · x64 | ZIP | 未签名的命令行版，需另装 NSSM。在 Windows 上使用远端麦克风仅供开发测试，需另装测试驱动。 |

## 第一次试用

1. 让 Mac 和 Android 手机连上同一个 Wi-Fi，打开声邻。在手机首页开启「自动协同」，进入「设备 → 添加设备」，显示六位验证码。
2. 在 Mac 的「设备」中点「添加设备…」，选中手机并输入验证码。确认两端都显示已连接。
3. 在手机上播放音乐，把声邻的媒体音量上限设得比当前音量低。在 Mac 上开始录音，听听手机音量是否降低，再停止录音，确认音量恢复。

其他组合见[配对指南](manuals/使用指南.md#配对与应用排除)。如果 Mac 插着网线，请把网络条件从「同一 Wi-Fi」改为「同一局域网」。

## 共享麦克风或扬声器

在 Mac 的「设置 → 音频设备」安装或更新声邻驱动，再到提供麦克风或扬声器的设备上开启对应共享。iPad 需在前台开始提供麦克风，播放远程音频时无法同时采集。

> **开启前请核对配对列表。** 当前和以后配对的所有设备都能通过可达的局域网、VPN 或公网使用已开启的功能。默认共享全部麦克风，包括以后接入的输入，也可以只勾选需要的几支。暂停自动协同不会关闭共享。

从 0.2.1 beta.5 等逐设备授权版本升级到 [beta.6](https://github.com/xiaoland/shenglin/releases/tag/v0.2.1-beta.6) 时，配对保留，两项共享默认关闭，需要手动重新开启。

## 文档与反馈

- [使用指南](manuals/使用指南.md) · [界面语言](manuals/使用指南.md#界面语言) · [音频直连](manuals/使用指南.md#音频直连) · [隐私与已知限制](manuals/行为与限制.md)
- [真机测试记录](docs/validation.md)列出了测试设备、实测结果和待验证场景。[提交记录](https://github.com/xiaoland/shenglin/commits/main/)可查看发布后的改动。
- [反馈问题](https://github.com/xiaoland/shenglin/issues)时，请注明两端的设备型号、系统和声邻版本、连接方式及复现步骤。请隐去配对码和私人网络地址。
- [源码构建与诊断](manuals/开发与诊断.md) · [图标素材](Design/README.md) · [MIT 许可证](LICENSE) · [第三方许可](third_party)
