# 声邻的功能需求与公理设计矩阵

**结论**　在下列 20 项运行时功能、同一行列顺序下，基线 `042d34a` 有 16 个主对角线上方的非零项，且存在双向依赖。重构后的 20 × 20 矩阵主对角线全非零，上方为零，下方仍有 83 项。它满足独立性公理中的顺序解耦条件。举例来说，先确定哪些输入应用受保护，再决定背景增益，最后执行增益。改变执行器无需反过来调整保护规则。

## 范围和判据

从[产品要求](../prd/index.md)、[使用指南](../../manuals/使用指南.md)和[跨端技术契约](index.md)提取用户能观察到的结果，再用四端、浏览器扩展和驱动的实现校对。总目标是让已配对设备按需共享声音、协同调音，并把设备选择、授权和手动音量控制留给用户。这里覆盖运行时产品。签名、安装和升级流程、OS 权限、网络可达性与硬件格式作为部署或运行约束。

按 [MIT 课程的设计矩阵分类，第 38 页](https://ocw.mit.edu/courses/esd-86-models-data-and-inference-for-socio-technical-systems-spring-2007/ac00ac5922ad6b6916623f857e590803_lec20.pdf#page=38)，行是功能需求 FR，列是设计参数 DP。定性判断 `A[i,j]` 时固定其他参数、外部事件和进入本次处理前的状态，改变 DP j 的规则或实现，观察 FR i 的判定、动作或可用性是否会直接改变。任一受支持平台存在该影响就标为非零。只计直接影响，传递影响可以沿依赖路径追踪。共用文件、线程或数据结构本身不计为影响。

- 对角阵可以独立调节。下三角阵须从上到下调节。判定时保持每一对 FR、DP 绑定，同步重排行和列，因此上三角阵也可通过反序变成下三角阵。
- 去掉主对角线，对每个非零项连边 `DP j → FR i`。若有环，任意重排都至少留下一条反向边。基线中仅取 M、N 两行两列就得到全非零子阵。
- 模型以单台设备处理一次事件为边界。输入包括已到达的认证消息、上一时刻的租约、快照和占用者。对端收包、用户改音量、系统改路由和上次写入的实测结果会成为后续事件。文末列出跨事件检查。这里不推导整个分布式系统的动态稳定性。
- [Suh 的另一条公理](https://ocw.mit.edu/courses/2-882-system-design-and-analysis-based-on-ad-and-complexity-theories-spring-2005/76f82abf6d0f21c916025c9fd2c79e84_lec202.pdf#page=50)要求最小化信息量。仓库没有各 FR 在目标设备和网络分布下的联合成功概率，故不从非零项数推算信息量或可靠性。

## FR 与主 DP

同一字母标识一对 FR 和主 DP。每行的用户结果是可单独验证的契约。顺序表示设计和调节的先后，各功能运行时可以并行。

| ID | FR · 应达到的结果 | DP · 主要控制机制和实现入口 |
| --- | --- | --- |
| A | 分别启停协同、供音和接收。暂停协同应保留仍在使用的共享会话 | [Android 服务存活条件与前台类型](../../Android/app/src/main/java/local/shenglin/PeerService.kt)、[Mac 后台代理](../../Mac/MicrophoneAgent.swift)、[Windows 服务主循环](../../Windows/src/main.rs)及 iPad 的前后台策略 |
| B | 以验证码建立信任，确认后激活、同步名称、单独移除设备。过期验证码退出等待 | [配对状态与握手](../../Shared/WiFiPairing.swift)、[SPAKE2 和角色认证](../../Core/src/lib.rs)、各端密钥存储与待激活记录 |
| C | 每对设备只按选定的 Wi-Fi 或 LAN 证据及可用的蓝牙条件协同。短断连有宽限，主动暂停或变更条件后重算 | [RustSpaceGate](../../Core/src/lib.rs) 的证据组合、20 秒宽限和各端证据生命周期。Windows 仅提供网络证据 |
| D | 只向指定关系开放指定麦克风，撤权立即拒绝后续使用 | [逐输入授权](../../Windows/src/store.rs)和移动端逐关系的 `microphoneShared` |
| E | 只接收获准 Mac 的扬声器请求，授权与麦克风分开 | [逐 Mac 的 speakerShared](../../iPad/BLEServer.swift) 及对应平台授权存储 |
| F | 在物理局域网发布和发现获准的音频用途，单个监听失败不阻塞其他监听 | [Bonjour 与 NSD 绑定](../../Android/app/src/main/java/local/shenglin/transport/PeerAudioServer.kt)按关系、用途、地址维护，独立重试 |
| G | 仅在另行允许时开放跨网音频。撤回跨网许可保留 LAN，探测不占用硬件 | [直连端口对与单独监听](../../iPad/AudioListeners.swift)、[地址、认证与探测](../../Shared/PeerAudioConnection.swift)。麦克风和扬声器仍各自验权 |
| H | 将指定本地或远端输入挂载为稳定的 Mac 设备，能选择上游和单独移除 | [远端来源与设备标识](../../Mac/RemoteMicrophoneMount.swift)、[虚拟输入发布](../../Mac/VirtualMicrophone.swift) |
| I | 单独切换某台虚拟设备的静音、快捷键和可用的输入增益，其他设备维持原状 | [按设备保存和应用控制值](../../MacGUI/AppModel.swift)、[独立样本与静音控制](../../Driver/Driver.cpp) |
| J | 每个有效来源只记一次，拒绝过期和重放，结束或撤销一方不清除其他请求 | [DemandLedger](../../Core/src/lib.rs) 按关系、版本与失效时间受理，持久化后在恢复时重验 |
| K | 对给定的旧快照和当前路由，只允许撤回仍归声邻持有的音量改动，失败可重试 | [iPad 快照比对与恢复](../../iPad/Volume.swift)、[Android 恢复记录](../../Android/app/src/main/java/local/shenglin/VolumeController.kt)、[Windows 会话所有权](../../Windows/src/audio.rs) |
| L | 在系统和占用约束下准入新音频会话。启动失败释放资源，迟到的结束事件不影响新会话 | [iPad 唯一会话持有者和采集前恢复](../../iPad/RemoteAudioSession.swift)，其他端按各自并发限制准入 |
| M | 仅在消费者使用时供音，列表查询不采集，断流后静音且不切到其他输入 | [按需采集与取消](../../Mac/RemoteMicrophoneCapture.swift)、[移动端供音](../../iPad/MicrophoneSharing.swift)，远端传输 48 kHz 单声道，HAL 过期归零 |
| N | 在 Mac 选择获准的远端输出，持续播放。切走即停，连接失败时尊重用户后来选择的设备 | [扬声器发现合并、路由与回退](../../Mac/RemoteSpeaker.swift)、[立体声播放与分组回执](../../Shared/PeerAudioConnection.swift) |
| O | 识别本机有效录音、未知状态及需保护的应用和网页。排除录音来源仍保留输出保护，自身供音不产生新请求 | [输入快照](../../Mac/InputActivity.swift)、[逐文档角色与音轨](../../Mac/BrowserAdapter.swift)、移动端自身采集识别与 Windows 进程过滤 |
| P | 只把本机需求逐对发送，持续时续期，未知时停止续期，不转发收到的安静请求 | [签名状态与发送调度](../../Android/app/src/main/java/local/shenglin/transport/PeerTransport.kt)及各端本机状态发布，常规续期 5 秒，租约最长 20 秒 |
| Q | 一轮内只决定一次目标和让权。Mac 请求重叠取较小增益，手调后整轮保持用户选择 | [OutputRound 与本机、远端请求合并](../../Mac/ApplicationOutput.swift)、[移动端本机输入保护](../../iPad/BLEServer.swift)和各端接管标志 |
| R | 在本机按保护范围执行或解除调音。原生输出不可用时保留用户音量，能区分失败与已恢复 | [Mac Process Tap](../../Mac/ApplicationOutput.swift)、[Windows WASAPI 会话](../../Windows/src/audio.rs)、移动端媒体音量上限与恢复执行 |
| S | 仅对显式加入的背景网页施加增益，通话页与未参与页保持原声，断线或控制租约到期释放 | [扩展的逐文档控制与 5 秒租约](../../BrowserExtension/entrypoints/background.js)、离屏播放 |
| T | 显示连接、授权、录放、执行结果和错误，允许查看与导出本机证据。读取状态或状态文件写失败不能改变业务决定 | [界面与回执展示](../../MacGUI/AppModel.swift)、[本机滚动取证与导出](../../Mac/AudioForensics.swift)、Android 通知及 Windows 状态快照 |

## 设计矩阵

纵轴是 FR，横轴是 DP。下表叠放前后两张矩阵，`X` 表示两版都有的直接影响，`.` 表示两版均无，`-` 仅基线有，`+` 仅重构后有。例如第 C 行 T 列的 `-` 表示过去刷新界面可以延长空间资格。第 L 行 J 列的 `+` 表示现在采集前会区分活跃请求和空闲状态。

```text
FR  A B C D E F G H I J K L M N O P Q R S T
A   X . . . . . . . . . . . . . . . . . . -
B   X X . . . . . . . . . . . . . . . . . -
C   X X X - - . - . . - . . . . . - . . . -
D   . X . X . . . . . . . . . . . . . . . .
E   . X . . X . . . . . . . . . . . . . . .
F   X X . X X X - . . . . . . . . . . . . -
G   X X . X X - X . . . . . . . . . . . . -
H   X X . X . X X X . . . . . . . . . . . .
I   . . . . . . . X X . . . . . . . . . . .
J   X X X . . . . . . X . . . . . . . . . .
K   . . . . . . . . . . X . . . . . . . . .
L   X X . X X X X . . + X X . . . . . . . .
M   X X . X . X X X X . . X X - . . . . . .
N   X X . . X X X . . . . X - X . . . . . .
O   X . . . . . . X X . . . X . X . . . . -
P   X X X . . . . . . . . . . . X X . . . -
Q   X . . . . . . . . X X . X X X . X - . .
R   . . . . . . . . . . X . . X X . X X . -
S   . . . . . . . . . . . . . . X . X - X .
T   X X X X X X X X X X X X X X X X X X X X
```

| 版本 | 主对角线非零 | 上方非零 | 下方非零 | 判断 |
| --- | ---: | ---: | ---: | --- |
| `042d34a` | 20 | 16 | 85 | 有环，重排无法解耦 |
| 重构后 | 20 | 0 | 83 | 下三角，顺序解耦 |

从仓库根目录执行 `python3 scripts/test-design-matrix.py`，可分别打印两个版本并检查对角线、上方非零项与环。[检查脚本](../../scripts/test-design-matrix.py)直接读取上表。代码变动时仍需通过下面的反例和消费者路径重新判断影响项。脚本不会从源代码自动证明空白项。

### 如何复核保留的边

- A 到 I 控制启停、授权和设备入口。已有配对可以保存 D、E，关闭某项服务不会抹掉授权。F、G 各按相应用途的授权开放。H 采用可选择的本地或远端来源，I 跟随已挂载设备。这里的 F、G 衡量监听和探测的独立可用性，选择直连优先、建连失败尝试 LAN 属于下游消费路径。
- J 受理经过 B 认证、C 允许的输入。K 单独回答给定旧快照是否仍可撤回。L 使用已认证的音频请求和 J、K 做准入，M、N 分别只消费本方向的许可。撤掉麦克风授权不会停止扬声器，iPad 的单个系统会话仍禁止同时录放。
- O 将受保护集合和是否发出请求分开。例如 Mac 上排除某应用会撤掉它的对外需求，保留其输出保护。P 只消费本机信息与对端资格。J 的输入是到达本机的消息，P 的输出由另一端在后续事件受理。
- Q 汇合本地和远端请求、自身录音、当前路由与让权条件。R 和 S 分别执行。K 是对已有写入的比对和安全恢复，R 是本轮实际调整或释放。两者可以共用系统 API。上一轮写入会影响下一轮的快照检查。T 展示各阶段结果，用户点击撤权、暂停、改变目标等命令仍分别归对应业务参数控制。

### 逐项核对移除的 19 条边和新增的 1 条边

箭头从参数指向受影响的需求。基线可用 `git show 042d34a:<路径>` 核对。

| 移除的影响 | 原来的反例 | 现在由谁决定 |
| --- | --- | --- |
| T → A | Windows 主循环把写 `status.json` 的错误直接返回，状态目录异常会让整个服务退出 | 复制状态后释放会话锁，写失败提示一次并下轮重试。恢复所需的账本仍须持久化成功 |
| T → B | Mac 和 iPad 根据中文字符串和前缀清理过期验证码和断线等待状态 | [WiFiPairStatus](../../Shared/WiFiPairing.swift) 发出明确的超时、断开事件，界面只渲染文字 |
| T、J、P → C | Android 的 `peers()`、受理消息、构造消息都可能调用会记录时间的 `allows`。多读一次或多发一包就能移动宽限起点 | [PeerTransport](../../Android/app/src/main/java/local/shenglin/transport/PeerTransport.kt) 在认证证据变化和定时采样时推进。收发时可检查过期，展示只读。暂停清除旧资格 |
| D、E、G → C | iPad 改变任一音频授权都会调用 `refreshSpace`，意外刷新协同证据 | [BLEServer](../../iPad/BLEServer.swift) 只更新监听和设备显示，改名也只更新显示 |
| F ↔ G | 同一种用途的所有 Android 监听共用 5 秒退避，LAN 失败可挡住新直连，反向也成立，同路径的不同配对也互相阻塞 | `PeerAudioServer` 将重试期限归给各 `AudioBinding`，撤权移除对应期限。共用的并发容量仍是约束 |
| T → F、G、O、P | Android 的 `publish` 会更新监听，麦克风提示变化会触发录音采样。iPad 的麦克风文案变化也会发布协同状态 | 服务生命周期、授权和定时维护负责监听。采集会话变化触发输入采样或发布。Android 手动接管写回后不再递归调用需求回调 |
| M ↔ N | iPad 两个方向各存活动对象，准入时读另一方的 `capturing` 或 `playing`，两边都要知道对方何时释放 | L 独占持有会话与客户端 ID，失败回滚，旧 ID 不得释放新会话。M、N 各自处理样本和网络 |
| R → Q、S | Mac 的原生执行器决定手动让权，再通过回调写回策略。网页查询原生执行器的 `yielded` 并再次算增益 | Q 在执行前统一决定目标、让权和路由，传给原生执行器并生成网页增益。原生 Tap 不可用不改变网页决策 |
| T → R | Mac 通过代理状态文件中的 PID 排除自己的重放。Android 用错误文案前缀判断是否保留恢复失败结果 | Mac 按当前进程及同一可执行文件的身份排除自身，Android 按恢复结果码返回 |
| 新增 J → L | iPad 空闲开始采集也保存音量基线，之后独立的一轮可能被旧基线判作手动接管 | 采集前读取现有租约。活跃时检查手调并暂停衰减，轮末仍有快照时先恢复，空闲且无快照时不创建基线 |

### 验证与边界

1. **同一故障的前后对照**。在 Android API 34 模拟器占用一个直连端口，再立即加入另一台设备的监听。[回归场景](../../Android/app/src/androidTest/java/local/shenglin/AudioRuntimeChecks.kt)在基线收到 `ECONNREFUSED`，修改后仅原端口报告一次失败，另一端口立即连通。场景实测了两个直连绑定，LAN 和直连之间的退避隔离另由绑定键和监听循环核对。
2. **Windows 原生故障注入**。在独立的空数据目录执行 `enabled off --data <目录>`，以空目录占住 `status.tmp`，再用 `serve --data <目录> --bind <物理网卡 IP>` 启动独立进程。基线报系统错误 5 并退出。修改后仍在运行，移除该空目录后 `status` 显示 `running=true`、`current=true` 且 PID 未变。验证覆盖写入返回错误，未模拟文件系统永久阻塞或活动通话。
3. **Mac 的暂停对照**。用同一段测试装入两版 AppModel 的资格计算和暂停方法，接入真实 SpaceGate，替代设备链路与 UI。iPad 与另一台设备的蓝牙证据同时消失，两者先进入正常宽限。在宽限内暂停再恢复且没有新证据，基线仍允许两台协同，修改后均不允许。仅让第二台重新认证，结果只有第二台恢复资格。
4. **跨事件和相邻路径**。[iPad 会话与音量测试](../../scripts/test-ipad-output-boundaries.py)覆盖双向占用、启动回滚、迟到释放、采集前手调、旧基线与恢复失败。[Mac 输出测试](../../scripts/test-application-output.swift)覆盖重叠增益、原生执行受限、路由切换、接管和下一轮。[空间测试](../../Android/app/src/test/java/local/shenglin/transport/TransportLifecycleTest.kt)覆盖反复读取和宽限到期。[配对测试](../../scripts/test-wifi-pair-lifecycle.py)区分同文案消息与真正的超时事件。
5. **实际范围**。Mac、iPad 构建通过。Swift 与 Kotlin 主机互操作覆盖五组 v4 和一组 v3。Android 模拟器跑过基础协同、麦克风、扬声器、直连探测和撤权。iPad 用替代系统音量和录放引擎验证生产状态逻辑。未在真机上跨端播放录音、验证后台回收、听感或 Mac HAL 实时行为。跨设备反馈、硬件资源耗尽和极端时序须通过对应的集成试验另行判断。
