# 声邻 Windows

当前开发版，适用于 x64 Windows 10/11。无需 Rust 或编译工具；通过命令行配对、授权麦克风，用 NSSM 管理后台服务。当前可把 Windows 麦克风挂载到 Mac，下方的反向挂载需要开发版和独立驱动。

## 将 Mac 麦克风挂载到 Windows（开发版）

beta.5 已包含接收服务与命令行，发布包不含驱动或测试证书。此功能仅供开发测试。两端都要更新，Windows 需另装[声邻虚拟麦克风驱动](https://github.com/xiaoland/shenglin/blob/v0.2.1-beta.5/Windows/Driver/README.md)，并以 LocalSystem 运行声邻服务。目前一台 Windows 只挂载一个输入，使用局域网自动发现。

1. 在 Mac 声邻的「设置… → 音频设备」开启「共享麦克风」。默认共享全部可用输入，也可以展开列表自行勾选。命令行可用 `shenglin microphone inputs` 查看输入，执行 `shenglin microphone share all` 或 `shenglin microphone share <输入 ID> [更多输入 ID]`。开启后，现有和以后配对的设备都能使用。
2. 在 Windows 管理员终端运行 `shenglin.exe status`，取得对应的 Mac peer ID。运行 `shenglin.exe microphone sources <peer ID>`，再运行 `shenglin.exe microphone mount <peer ID> <输入 ID>`。更换麦克风后需重新挂载。
3. 在录音应用中选择 `Shenglin Microphone`。挂载随服务重启保留，只有打开此输入才请求采集。`status` 的 `microphoneMount` 是保存的选择，`runtime.input` 显示 idle、connecting、streaming 或错误。未连接时只返回静音。
4. 在 Mac 关闭「共享麦克风」或执行 `shenglin microphone unshare` 可撤销授权。Windows 端执行 `shenglin.exe microphone unmount` 清除挂载，驱动仍会列出设备。

## 安装

从 [GitHub Releases](https://github.com/xiaoland/shenglin/releases) 下载 `Shenglin-Windows-x64.zip` 和 `SHA256SUMS.txt`，运行 `Get-FileHash .\Shenglin-Windows-x64.zip -Algorithm SHA256` 与校验文件比较，再完整解压。程序未作 Authenticode 签名，Windows 可能显示未知发布者。

另从 [NSSM 官网](https://nssm.cc/download) 获取 `2.24-101` 或更新构建的 x64 `nssm.exe`，将其目录加入当前 PowerShell 的 `PATH`。安装脚本会把 NSSM 复制到受保护的安装目录，安装成功后不再依赖下载目录。NSSM 为 public domain 软件，参见其[说明](https://nssm.cc/)。

在管理员 PowerShell 中进入解压目录：

```powershell
.\shenglin.exe version
.\shenglin.exe networks
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-windows-service.ps1 -BindAddress 192.168.1.20
```

将示例地址换为 `networks` 列出的本机物理 Wi-Fi 或以太网 IPv4；只有一个物理地址时可省略 `-BindAddress`。若设备使用 DHCP，建议在路由器保留该地址。地址改变后需更新 NSSM 的 `AppParameters` 中 `--bind` 并重启服务。

程序和 NSSM 安装到 `C:\Program Files\Shenglin`，配置、恢复快照及轮转日志位于 `C:\ProgramData\Shenglin`。两个目录仅 SYSTEM 和管理员可访问，配对密钥另由机器 DPAPI 加密。服务以 LocalSystem 延迟自动启动，依赖 Windows Audio；防火墙仅对专用/域网络的本地子网开放 TCP 和 mDNS，公用网络不自动放行。系统“隐私和安全性 → 麦克风”应允许设备和桌面应用使用麦克风。

后续管理仍在管理员 PowerShell 中执行：

```powershell
$shenglin = "$env:ProgramFiles\Shenglin\shenglin.exe"
$nssm = "$env:ProgramFiles\Shenglin\nssm.exe"
& $shenglin status
& $nssm restart Shenglin
```

`status.runtime.running` 表示服务进程持有运行锁，`current` 表示快照新鲜；只有两者均为 `true` 才可把快照视为当前状态。错误记录在 `error.log`，服务输出在 `service.log`，各按 1 MB 轮转。

## 配对与共享

先在 Mac 的“添加设备”中显示验证码，然后在 Windows 执行：

```powershell
& $shenglin discover --bind 192.168.1.20
& $shenglin pair '发现结果中的设备名称' '六位验证码' --bind 192.168.1.20
& $shenglin status
& $shenglin sources
& $shenglin share 'sources 中的输入 ID'
```

服务运行并完成双向认证后，peer 的 `pending` 应为 `false`。也可先运行 `pair --bind 192.168.1.20` 在 Windows 显示验证码，再从 Mac 输入。`microphone on` 开启共享，默认包括当前和以后接入的全部麦克风。`share <输入 ID>` 切换到指定输入并开启共享，重复执行可添加其他输入。`share all` 恢复全部麦克风。现有和以后配对的设备都能使用。

Mac 需要本版 App 和已安装的声邻虚拟麦克风驱动。在“设置… → 专用麦克风”点击“挂载远端麦克风…”，选择 Windows，读取已授权输入并挂载；录音应用选择新增的“声邻 · …”输入。只有录音应用使用该输入时才会采集；静音或停止使用会释放 Windows 上游。断线时 Mac 输入静音，连接恢复后自动重新认证。

`& $shenglin microphone off` 暂停所有输入，`& $shenglin microphone on` 恢复全部已选输入。`& $shenglin unshare '输入 ID'` 从当前列表移除单个输入。取消最后一个勾选后，列表保持为空，开关不变。`status` 中 `shareAllInputs` 为真表示随设备插拔更新，否则只共享 `sharedSources` 指定的输入。`& $shenglin remove 'peer ID'` 取消配对。

## 远程扬声器

Windows 与 Mac 完成配对后，在管理员 PowerShell 中运行以下命令。

```powershell
& $shenglin speaker on
& $shenglin status
```

在 Mac 的「系统设置 → 声音 → 输出」选择「声邻 · Windows 设备名」。Windows 使用开始投放时的默认媒体输出，一次接收一台已配对设备的音频。用 Windows 系统音量调整响度。

执行 `& $shenglin speaker off` 可结束投放并关闭接收。接收开关默认关闭，开启后所有已配对设备都能投放。开关随服务重启保留，独立于自动协同和麦克风共享。

## 跨网音频

麦克风和扬声器开关分别适用于局域网、VPN 和可达的公网地址。从逐设备授权的版本升级时，两项共享默认关闭。用 `status` 核对顶层 `sharedSources` 中保留的输入，确认后可用 `microphone on` 恢复共享。

用 `& $shenglin status` 查看 `peers[].directAudioPort`，这是对应配对设备的麦克风端口，扬声器使用下一端口。已分配的端口不代表正在监听。只有已共享的输入或已开启的扬声器才监听对应端口。

安装脚本的防火墙规则只覆盖本地子网。跨网使用时，请在已有 VPN 或防火墙策略中允许投放设备访问实际需要的 TCP 端口。直连无需转发 mDNS，`--bind` 仍只选择用于局域网配对、发现和音量协同的物理地址。在 Mac「设备」中展开 Windows 设备，点「音频直连…」，填写可达的 IP 或域名和命令显示的两个端口。

## 升级与卸载

升级前退出使用远端输入的录音应用。在管理员 PowerShell 中停止服务，保存原 EXE，再复制新包文件并启动；不要删除 ProgramData，以保留配对和输入选择：

```powershell
& $nssm stop Shenglin
Copy-Item $shenglin "$shenglin.previous" -Force
Copy-Item .\shenglin.exe $shenglin -Force
Copy-Item .\README.md,.\*LICENSE*.txt "$env:ProgramFiles\Shenglin" -Force
& $nssm start Shenglin
& $shenglin version
& $shenglin status
```

若新版本无法运行，停止服务，把 `shenglin.exe.previous` 复制回 `shenglin.exe`，再启动。不要在 NSSM 服务仍运行时覆盖 EXE。首次从旧 PoC 安装迁移到本包，先用原 NSSM 停止并移除服务，再运行新安装脚本；保留 ProgramData 即可保留配对。

卸载时先停止服务，再运行 `& $nssm remove Shenglin confirm`，删除防火墙规则 `Shenglin LAN TCP` 与 `Shenglin mDNS`，最后删除 Program Files 下的 Shenglin 目录。只有确定不再保留配对与授权时才删除 ProgramData 下的数据目录。

## 当前边界

音频为 48 kHz、单声道、20 ms 一包，已验证 Logi C270 输入的采集、静音、撤销授权、服务停启恢复和空闲释放。尚未验收多小时录音、睡眠唤醒、热拔插及所有声卡。音量协同独立于共享授权；`enabled off` 不撤销麦克风授权。Windows 的音量协同只使用局域网，不提供蓝牙协同。混用网线和 Wi-Fi 做音量协同时，各端需选择“同一局域网”；Mac 的“同一 Wi-Fi”条件不会接受 Windows 以太网连接。

完整[使用指南](https://github.com/xiaoland/shenglin/blob/main/manuals/使用指南.md)与[验收记录](https://github.com/xiaoland/shenglin/blob/main/docs/validation.md)随源码维护。
