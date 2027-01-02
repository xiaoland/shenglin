<p align="center"><img src="Design/AppIcon.svg" alt="Shenglin" width="88" height="88"></p>
<h1 align="center">Shenglin 声邻</h1>
<p align="center"><a href="https://github.com/xiaoland/shenglin/releases">Download the beta</a> · <a href="https://github.com/xiaoland/shenglin/commits/main/">Recent changes</a> · <a href="README.md">简体中文</a></p>

Shenglin lets you control volume and share microphones and speakers across macOS, Windows, Android and iPadOS.

If you listen to music on your phone while working on your Mac, Shenglin can turn the music down when you start dictating and restore the volume when you finish. This is called *audio ducking*.

You can also record on your Mac using your phone’s microphone, or play audio from your Mac through your iPad’s speakers.

## Installation

Shenglin is in beta. Open **Assets** on the [Releases page](https://github.com/xiaoland/shenglin/releases) to find the installers and their SHA-256 checksums in `SHA256SUMS.txt`.

| System | Package | Installation notes |
| --- | --- | --- |
| macOS 14 or later (Apple Silicon) | DMG | Drag Shenglin to Applications. macOS may block the app because it has a development signature and hasn’t been notarized. |
| Android 8 or later (ARM64 or ARMv7) | APK | The release build can’t replace a debug build. Uninstalling the debug build removes your pairings. |
| iPadOS 17 or later | Unsigned IPA | Sign the app yourself, for example with AltStore Classic. Free Apple accounts require periodic renewal of the app signature. |
| Windows 10 or 11 (x64) | ZIP | The unsigned command-line app uses NSSM to run as a service. Using a remote microphone on Windows requires a separate experimental driver. |

The iPad app uses private APIs to detect recording and adjust volume. An iPadOS update could affect either feature.

If you upgrade from a version with per-device permissions such as 0.2.1 beta.5 to [beta.7](https://github.com/xiaoland/shenglin/releases/tag/v0.2.1-beta.7), Shenglin keeps your pairings but turns off microphone and speaker sharing. Turn each feature back on as needed.

## Lower the volume on your phone when your Mac starts recording

You can pair devices directly over your local network. You don’t need to share your microphone for volume control.

1. Connect your Mac and Android phone to the same Wi-Fi network and open Shenglin on both.
2. On your phone, turn on **Auto Coordination**. Open **Devices → Add Device** and choose to display a pairing code.
3. On your Mac, click **Add Device**, select your phone and enter the six-digit code. Check that both devices show a connection.

Play music on your phone and start recording on your Mac. If the music is louder than the media volume limit you set in Shenglin, the volume will drop to that limit. Stop recording and the original volume should return.

If you don’t hear a difference, check the limit in Shenglin on your phone. For example, if the volume and the limit are both at 20%, try lowering the limit to 10%. If your Mac uses Ethernet, select LAN on both devices.

### Using Shenglin on a Mac alone

On macOS 14.2 or later, Shenglin can lower the volume of other apps during a call while keeping the call at its original volume. If you use the same browser for calls and music, the browser extension lets you specify which tabs to turn down.

## Using another device’s microphone or speakers on your Mac

Pair your Mac with an Android device, iPad or Windows PC. In Shenglin on the Mac, open the audio device settings and install or update the included driver.

**Review your paired devices before sharing.** All paired devices, including ones you add later, can use the microphone or speakers you share. They can also connect over a VPN or the internet if the network allows it. Pausing automatic volume control leaves sharing on.

### Record with your phone’s microphone

Turn on **Share microphone** on your phone and grant microphone access. By default, Shenglin shares all microphones, including any you connect later. You can select individual microphones instead.

On your Mac, choose the virtual microphone listed under your phone’s name in the recording app. Your phone starts recording only when the app uses that microphone.

### Play Mac audio through your iPad

On your iPad, turn on **Use as Remote Speaker**. On your Mac, go to **System Settings → Sound → Output** and select the Shenglin device named after your iPad. This requires macOS 14.2 or later.

To use the iPad’s microphone, stop remote playback first. Keep Shenglin open in the foreground on your iPad until recording starts.

## Documentation and support

Shenglin supports English, Simplified Chinese and Traditional Chinese. The [installation guide](manuals/安装与分发.md), [Windows instructions](Windows/README.md), [user guide](manuals/使用指南.md), [known limitations](manuals/行为与限制.md), [device test results](docs/validation.md) and [build instructions](manuals/开发与诊断.md) are in Chinese.

When [reporting an issue](https://github.com/xiaoland/shenglin/issues), describe what you tried, what you expected and what happened. Include the device models, OS versions, Shenglin versions and connection type. Remove pairing codes and private network addresses before posting.

[MIT license](LICENSE) · [Third-party licenses](third_party)
