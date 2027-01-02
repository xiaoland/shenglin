<p align="center"><img src="Design/AppIcon.svg" alt="声邻" width="88" height="88"></p>
<h1 align="center">声邻 Shenglin</h1>
<p align="center">
  <a href="https://github.com/xiaoland/shenglin/releases"><img alt="最新版本（含预发布）" src="https://img.shields.io/github/release-pre/xiaoland/shenglin"></a>
  <a href="https://github.com/xiaoland/shenglin/commits/main/"><img alt="最近提交" src="https://img.shields.io/github/last-commit/xiaoland/shenglin"></a>
  <a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>
<p align="center"><strong><a href="https://github.com/xiaoland/shenglin/releases">下载 Beta 版</a></strong> · <a href="manuals/安装与分发.md">安装指南</a> · <a href="docs/validation.md">真机测试</a> · <a href="README.en.md">English</a></p>

声邻是一款跨设备音量控制与音频共享工具，支持 macOS、Windows、Android 和 iPadOS。

当你在 Mac 上使用语音输入时，声邻会自动调低手机或平板上正在播放的音乐。语音输入结束后，音量就会恢复。

你也可以用手机的麦克风在 Mac 上录音，或通过 iPad 的扬声器播放 Mac 上的声音。

## 下载与安装

声邻目前处于 Beta 测试阶段。请在[发布页](https://github.com/xiaoland/shenglin/releases)的 **Assets** 下下载对应的安装包。每个版本的更新说明都在同一页，安装包的 SHA-256 校验值见 `SHA256SUMS.txt`。

| 系统 | 安装包 | 安装说明 |
| --- | --- | --- |
| [macOS 14 及以上](manuals/安装与分发.md#macos)（Apple Silicon） | DMG | 应用使用开发证书签名，尚未通过 Apple 公证，系统可能会阻止打开。 |
| [Android 8 及以上](manuals/安装与分发.md#android)（ARM64、ARMv7） | APK | 发布版无法直接覆盖调试版。卸载调试版会删除配对记录。 |
| [iPadOS 17 及以上](manuals/安装与分发.md#ipados) | 未签名 IPA | 需要自行签名。如果使用免费 Apple 账号，还需要定期续签。 |
| [Windows 10 或 11](Windows/README.md)（x64） | ZIP | 目前只提供命令行版，程序未经签名。安装后台服务需要 NSSM。使用远端麦克风需另装测试驱动，仅供开发测试。 |

iPad 版依赖系统私有接口来检测录音和调节音量。升级 iPadOS 后，这两项功能可能会受到影响。

如果你之前用的是 0.2.1 beta.5 等需要逐台设备授权的版本，升级到 [beta.7](https://github.com/xiaoland/shenglin/releases/tag/v0.2.1-beta.7) 后，配对记录会保留。麦克风和扬声器共享需要重新开启。

## 让手机在电脑录音时自动调低音量

Mac 和 Android 手机可以直接通过局域网配对。自动调节音量不需要开启麦克风共享。

1. 将 Mac 和手机连到同一个 Wi-Fi，在两台设备上打开声邻。
2. 在手机首页开启「自动协同」，进入「设备 → 添加设备」，选择显示验证码。
3. 在 Mac 上打开「设备 → 添加设备…」，选中手机，输入手机上显示的六位验证码。等两边都显示「已连接」后，就可以试用了。

在手机上播放一首歌，然后在 Mac 上开始录音。声邻会把手机的媒体音量降到你设定的上限，停止录音后再恢复原来的音量。

如果手机音量已经低于或等于上限，声邻就不会调整音量。比如，手机音量和上限都是 20% 时，可以在手机的「设置 → 其他设备录音时」里把上限调到 10%，再试一次。

如果 Mac 通过网线联网，请在两台设备上都选择「同一局域网」。其他设备的配对方法见[使用指南](manuals/使用指南.md#配对与应用排除)。

### 只在 Mac 上使用

即使没有配对其他设备，声邻也能在你通话时调低其他应用的音量，同时保持通话音量不变。这项功能需要 macOS 14.2 或更高版本。通话和音乐都在浏览器里时，可以用[浏览器扩展](manuals/使用指南.md#浏览器网页)分别指定通话和播放音乐的标签页。

## 在 Mac 上使用其他设备的麦克风和扬声器

与 Mac 配对的 Android 设备、iPad 和 Windows 电脑都可以提供麦克风和扬声器。先在 Mac 上打开声邻，进入「设置 → 音频设备」，安装或更新随附的驱动。

**开启共享前，请先检查配对列表。** 所有已配对的设备都可以使用你共享的麦克风或扬声器，包括以后新配对的设备。只要网络互通，即使不在附近，它们也可以通过 VPN 或公网连接。暂停自动协同后，共享仍然有效。

### 用手机的麦克风录音

在手机上打开「共享麦克风」，允许声邻使用麦克风。默认会共享所有麦克风，包括以后接入的麦克风。你也可以在列表里单独勾选。

打开 Mac 上的录音应用，在输入设备中选择「声邻 · 设备名 · 麦克风名」。只有当应用使用这个虚拟麦克风时，手机才会开始录音。

### 用 iPad 播放 Mac 上的声音

在 iPad 上打开「用作远程扬声器」，然后在 Mac 的「系统设置 → 声音 → 输出」中选择「声邻 · 设备名」。这项功能需要 macOS 14.2 或更高版本。

如果想改用 iPad 的麦克风，请先停止远程播放。开始录音时，声邻需要在 iPad 前台运行。

## 文档与反馈

[使用指南](manuals/使用指南.md)介绍了如何[切换语言](manuals/使用指南.md#界面语言)、设置应用例外和[跨网络连接设备](manuals/使用指南.md#音频直连)。要了解哪些功能已经在真机上验证过，可以查看[测试记录](docs/validation.md)和[行为与限制](manuals/行为与限制.md)。

遇到问题时，欢迎在 [GitHub Issues](https://github.com/xiaoland/shenglin/issues) 里描述你做了什么、预期会发生什么，以及实际看到的结果。请附上两台设备的型号、系统版本、声邻版本和连接方式，记得隐去配对码和私人网络地址。

[源码构建与诊断](manuals/开发与诊断.md) · [最近提交](https://github.com/xiaoland/shenglin/commits/main/) · [图标素材](Design/README.md) · [MIT 许可证](LICENSE) · [第三方许可](third_party)
