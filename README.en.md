<p align="center"><img src="Design/AppIcon.svg" alt="Shenglin" width="88" height="88"></p>
<h1 align="center">Shenglin 声邻</h1>
<p align="center"><strong>Start recording on your Mac. Music on your phone turns down, then comes back when you stop.</strong></p>
<p align="center"><a href="https://github.com/xiaoland/shenglin/releases">Download the beta</a> · <a href="https://github.com/xiaoland/shenglin/commits/main/">Recent changes</a> · <a href="README.md">简体中文</a></p>

Shenglin pairs macOS, Android, iPadOS and Windows devices directly over a local network. The apps support English, Simplified Chinese and Traditional Chinese.

- **Cross-device audio ducking.** Lower the volume of nearby devices during voice typing or calls. On a Mac, keep the call audible while turning down other apps. The browser extension adds per-tab controls.
- **Use your phone as a microphone.** Share a mic from Android, iPad or Windows and select it as a virtual microphone in a Mac meeting or recording app. Capture starts on demand.
- **Use a tablet as a wireless speaker.** Stream Mac audio to an iPad, Android device or Windows PC by selecting it in macOS sound output settings.

## Download and install

Open **Assets** on the [Releases page](https://github.com/xiaoland/shenglin/releases). Each beta package is listed in `SHA256SUMS.txt`.

| Platform | Package | Before you install |
| --- | --- | --- |
| macOS 14+, Apple Silicon | DMG | Drag Shenglin to Applications. Apple may block this development-signed, unnotarized build. Remote speakers require macOS 14.2+. |
| Android 8+, ARM64 or ARMv7 | APK | The release build cannot replace a debug build. Uninstalling removes pairings. |
| iPadOS 17+ | Unsigned IPA | Sign and renew it yourself, for example with AltStore Classic. Recording detection and volume control rely on private APIs that may change. |
| Windows 10/11, x64 | ZIP | Unsigned CLI. Install NSSM and run the bundled service installer as administrator. Using a remote mic on Windows requires a separate experimental driver. |

## Try audio ducking

1. Connect your Mac and Android phone to the same Wi-Fi network. On Android, enable **Auto Coordination**, open **Devices → Add Device** and display the six-digit code.
2. On your Mac, choose **Add Device**, select your phone and enter the code. Check that both devices show a connection.
3. Play music on your phone. Set Shenglin’s media volume limit below the current volume. Start recording on the Mac, then stop. The music should get quieter and return to its previous volume.

Microphone sharing is optional. If your Mac uses Ethernet, choose the LAN option instead of Wi-Fi on both devices.

## Share a microphone or speaker

Install or update the bundled driver in Shenglin’s audio device settings on your Mac. Enable sharing on the device providing the mic or speaker. On iPad, start microphone sharing in the foreground. An iPad cannot play remote audio and capture microphone input at the same time.

**Check your paired devices first.** Each sharing switch grants access to all current and future paired devices that can reach you over LAN, VPN or the internet. By default, microphone sharing includes newly connected mics too. Select individual inputs to limit access. Pausing audio ducking leaves sharing enabled.

Upgrading from per-device permissions to [0.2.1 beta.6](https://github.com/xiaoland/shenglin/releases/tag/v0.2.1-beta.6) keeps pairings and turns both switches off. Re-enable only the features you need.

## Help and development

[Report an issue](https://github.com/xiaoland/shenglin/issues) with both device models, OS and app versions, connection type and steps to reproduce. Remove pairing codes and private addresses before posting.

Detailed docs in Chinese include the [installation guide](manuals/安装与分发.md), [Windows setup](Windows/README.md), [user guide](manuals/使用指南.md), [known limitations](manuals/行为与限制.md), [device tests](docs/validation.md) and [build instructions](manuals/开发与诊断.md).

[MIT license](LICENSE) · [Third-party licenses](third_party)
