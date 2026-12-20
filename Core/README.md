# 声邻共同核心

`shenglin_core` 实现各端共用的协议和协同规则。Windows 直接调用 Rust，Swift 和 Kotlin 通过 UniFFI 生成的绑定调用。各端原生应用负责网络、蓝牙回调、录音观察、音量操作和持久化。核心的期限判断使用调用方传入的时间。

配对继续调用 `NativePAKE/NativePAKE.c` 和仓库锁定版本的 BoringSSL。角色标识、v3/v4 transcript、HMAC/HKDF、wire 字段及旧关系密钥保持兼容。`RustPairingInitiator`、`RustPairingResponder` 和 `DemandLedger` 的内部可变状态由互斥锁保护；单个 PAKE context 仍只消费一次。

`DemandLedger` 保存每个来源的修订号、租约期限和手动接管标志。Swift 与 Kotlin 各自保留一个运行中的 Rust 账本，恢复时加载已保存的快照。Swift 仅在状态改变时保存新的 `LedgerSnapshot`，空闲检查不创建账本或写盘。需要在恢复时处理过期请求的调用方使用 `restore`。`QuietTransition` 区分未变化、已更新、开始和结束。部分请求过期需要保存，只有最后一个请求结束才携带手动接管结果。未知录音状态推进修订号，但不续租也不清除仍有效需求。停止响应保留修订号，防止旧包重新触发。

`space_lease` 根据本次证据和上次有效时间计算宽限期，证据过期或时钟回拨时清除旧值。各端用 `LocalActivity` 区分已释放和正在监测。仅在监测期间允许报告录音未知，暂停或不满足空间规则时发送明确的释放状态。各端对已激活设备的附近请求校验原消息。Windows 服务统一判断网络范围和暂停状态，连接线程从服务读取同一份配置与录音状态。有效但不允许响应的请求只推进修订号并清除该来源的租约，重新进入范围后须收到新请求。

每条局域网连接创建一个 `StateSession`，负责双向认证、设备名去重和待确认版本。它与蓝牙共用 `LinkProof`，回执必须匹配未过期请求的修订号和静音状态。协议中的绝对期限使用系统时间，链路超时使用调用方的单调时钟。断线即丢弃会话，原生端负责隔离过期回调。

麦克风和扬声器各自授权。原生端选择可用的局域网或直连地址，限制读写时长、帧长度和并发连接数。`AudioSession` 校验服务与方向对应的密钥证明，认证完成后维护双向帧序号。`AudioRequest` 只允许麦克风列出和采集输入、扬声器播放音频，两者都接受授权探测。

## 构建与验证

在仓库根目录运行 `scripts/build-rust-core.sh macos|ios|both|android|all|test`。脚本固定 Cargo 缓存和产物在仓库的 `local/`（本项目位于 Work SSD），使用锁文件，先生成绑定再构建应用使用的无 CLI feature 库。`ios` 当前仅指 arm64 真机；脚本不构建 iOS 模拟器。

`android` 保留原应用的 arm64-v8a、armeabi-v7a、x86、x86_64 四种 ABI；`android-libs` 只重建这些原生库，适用于绑定接口不变的打包修正，不会重生成绑定或触及 Apple 产物。构建前需安装对应 Rust target：`aarch64-linux-android`、`armv7-linux-androideabi`、`i686-linux-android`、`x86_64-linux-android`。

生成的 Swift 源码、头文件与 module map 位于 `local/rust-bindings/swift`，Kotlin 源码位于 `local/rust-bindings/kotlin`。原生库位于 `local/rust-target/<target>/release`。这些都是可重建产物，不提交到版本库。Android 默认使用 `ANDROID_HOME` 下的 `ndk/30.0.14904198`。未设置 `ANDROID_HOME` 时，SDK 目录默认为 `$HOME/Library/Android/sdk`。可用 `ANDROID_NDK_HOME` 指定其他已安装的 NDK。

`tests/fixtures/legacy-vectors.json` 来自迁移前真实 Swift 实现。兼容测试覆盖其签名和 Unicode 名称、UInt64 高位、unknown/手动接管/租约恢复、配对双方成功与拒绝，以及链路 ACK 的重放和过期。三端安装、已有关系恢复和真实音量验收由仓库的集成流程完成，Rust 单测不能替代这些检查。
