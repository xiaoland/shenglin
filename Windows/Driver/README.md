# Windows 虚拟麦克风开发驱动

当前验证目标为 x64 Windows 10 22H2。驱动只发布一个 WaveRT 输入，固定单声道、48 kHz、PCM16。应用可通过 WASAPI 共享模式使用。它依赖本机声邻服务，单独安装时只输出静音。没有向默认播放设备写入音频的路径。

## 构建

使用微软 [Windows-driver-samples](https://github.com/microsoft/Windows-driver-samples/tree/bc620750290b6bd463a8168ade5e54255ab9cac7/audio/sysvad) 的 SYSVAD 源码，保留其 MS-PL 许可证。仅使用干净的固定提交，生成目录不要与源码混用。开发机需安装 VS 2022 x64 C++ 编译工具、Windows SDK 10.0.26100 和 Python 3。将微软 NuGet 包 Microsoft.Windows.WDK.x64 10.0.26100.6584 解压至 wdk。

在仓库根目录的 x64 Native Tools 命令提示符执行以下命令。示例中的 samples 是独立的上游检出。

```bat
git -C samples checkout --detach bc620750290b6bd463a8168ade5e54255ab9cac7
python Windows\Driver\prepare.py samples local\sysvad
set "ROOT=%CD%"
cd local\sysvad
call "%ROOT%\Windows\Driver\build.cmd" "%ROOT%\wdk\c"
copy "%ROOT%\Windows\Driver\ShenglinMic.inf" package\
"%ROOT%\wdk\c\tools\10.0.26100.0\x64\infverif.exe" /w package\ShenglinMic.inf
```

先签名 SYS，再运行 WDK 的 `Inf2Cat /driver:package /os:10_VB_X64`，最后签名 CAT。测试证书和私钥不入库。仅在已授权的测试环境加载，安装程序不会修改启动策略。首次安装用 WDK 的 `devcon install package\ShenglinMic.inf Root\ShenglinMic`，更新时递增 DriverVer 并使用 `pnputil /add-driver package\ShenglinMic.inf /install`，不要重复创建根设备。正式分发前需要另行完成签名与兼容性验证。

## 数据与生命周期

服务通过 WaveMicIn 的自定义 KS 属性读取录音代号，零代表无需求。只有具备 SeTcbPrivilege 的调用方可使用该属性。服务完成声邻认证后把 960 帧 Float32 转为 16 位整数，在每包前附加 4 字节小端录音代号。驱动按端点维护 80 毫秒环形缓存，满时丢最旧的数据，缺失部分补零。停止时清空缓存，下一次录音拒绝之前的包。网络和配对逻辑都留在用户态。

可用 C++17 编译并运行 InjectionTests.cpp 单测队列。真机验证需执行 Windows 声邻的 sources 和 probe，并核对无挂载、挂载后录音、撤销授权和停止录音时的输入电平及服务状态。卸载前先执行 microphone unmount，移除对应的根设备，再按实际发布名删除驱动包。测试模式、测试证书属于整机配置，结束测试时核对其他依赖后单独清理。
