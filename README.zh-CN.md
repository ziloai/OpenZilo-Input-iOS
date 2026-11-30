<p align="center">
  <a href="https://openzilo.com"><img src="docs/assets/openzilo-hero.png" alt="OpenZilo 智能戒指" width="960"></a>
</p>

<h1 align="center">OpenZilo 输入法（iOS 版）</h1>

<p align="center">面向 <a href="https://openzilo.com">OpenZilo</a> 智能戒指的 iOS 伴侣应用与本地语音输入法。</p>

<p align="center">
  <a href="https://github.com/ziloai/OpenZilo-Input-iOS/actions/workflows/ios.yml"><img src="https://github.com/ziloai/OpenZilo-Input-iOS/actions/workflows/ios.yml/badge.svg" alt="iOS CI"></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?logo=apple&amp;logoColor=white" alt="iOS 17+">
  <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&amp;logoColor=white" alt="Swift 5">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MPL--2.0-555555" alt="MPL-2.0"></a>
  <a href="https://discord.gg/pTJZ3RMHA5"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&amp;logoColor=white" alt="Discord"></a>
</p>

<p align="center">
  <a href="https://openzilo.com">官网</a> ·
  <a href="https://openzilo.com/buy">获取开发套件</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#从源码构建">源码构建</a> ·
  <a href="#社区">社区</a> ·
  <a href="README.md">English</a>
</p>

按住 [OpenZilo](https://openzilo.com) 戒指按键说话，就能在 iPhone 上用本地语音识别直接打字。

本项目基于 [OpenZilo](https://github.com/ziloai/OpenZilo) 开源穿戴平台与 [libopenzilo](https://github.com/ziloai/libopenzilo) 协议引擎，将 Android 端的 [OpenZilo Connect](https://github.com/ziloai/OpenZilo-Connect) 与 [OpenZilo Input](https://github.com/ziloai/OpenZilo-Input) 合二为一（一个 iOS 主应用 + 一个键盘扩展）：

- **戒指语音输入法** — 任意应用按住戒指按键说话，中英边说边出字，最终识别支持中、英、日、韩、粤语。
- **戒指连接与固件升级** — 后台蓝牙自动重连、设备信息查看、公钥校验 OTA 升级。
- **按键与 IMU 手势** — 键盘弹出时支持单击/双击动作及 DTW 自定义手势识别（`OpenZiloGesture`）。
- **寻找戒指** — 结合 ARKit 位姿与蓝牙 RSSI 粒子滤波估算方位（`OpenZiloFind`）。
- **实时同传** — 双人对话翻译，支持 Apple Translation 与可选的豆包流式 ASR。

## 快速开始

需要一枚 [OpenZilo 戒指](https://openzilo.com/buy) 与运行 **iOS 17 及以上** 的 iPhone。

1. **「戒指」页**：点「查找戒指」，选择你的戒指并允许蓝牙权限。
2. **「语音输入」页**：下载本地语音模型（约 418 MiB），在 **设置 › 通用 › 键盘 › 键盘** 中添加 **OpenZilo 输入法** 并开启 **允许完全访问**。
3. 在任意输入框切换到 **OpenZilo 输入法**，按住戒指按键说话，松开即可在光标处插入润色后的文字。

## 识别与隐私

- **纯本地语音输入**：基于 sherpa-onnx（iOS 26+ 也可选系统端侧 `SpeechAnalyzer`），不上传音频，不保留音频或转写历史。
- **私密框保护**：仅在非私密输入框弹出键盘时解码戒指音频；密码框等敏感输入框自动禁用。
- 可选的 **「同传」页** 仅在你主动填写 API Key 并使用该页面时才调用豆包流式识别。

## 从源码构建

需要 macOS + **Xcode 16+**、[rustup](https://rustup.rs) 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。

```bash
git clone https://github.com/ziloai/OpenZilo-Input-iOS.git
cd OpenZilo-Input-iOS
scripts/bootstrap.sh
open OpenZilo.xcodeproj
```

新建 `Config/Local.xcconfig`（已被 git 忽略）填写签名团队：

```xcconfig
DEVELOPMENT_TEAM = ABCDE12345
// 可选覆盖项：
// OPENZILO_BUNDLE_ID = com.example.openzilo
// OPENZILO_APP_GROUP = group.com.example.openzilo
// DOUBAO_API_KEY =
```

运行单元测试：

```bash
cd OpenZiloKit
xcodebuild test -scheme OpenZiloKit-Package -destination 'platform=iOS Simulator,name=iPhone 16'
```

<details>
<summary>架构说明与 Android 版差异</summary>

iOS 键盘扩展无法稳定持有蓝牙连接，也无法在内存限制内加载约 400 MB 的语音模型，因此采用「主应用 + 键盘扩展」结构，通过 App Group JSON 与 Darwin 通知通信（`DictationBridge`）。

```text
App/                    SwiftUI 主应用（戒指、固件、语音输入、同传）
Keyboard/               OpenZilo 输入法键盘扩展
OpenZiloKit/
  Sources/OpenZiloShared     应用 <-> 键盘桥接、文本润色、隐私策略
  Sources/OpenZiloCore       CoreBluetooth 传输、RingSession、固件目录
  Sources/OpenZiloSpeech     sherpa-onnx 识别、模型下载与校验
  Sources/OpenZiloDictation  戒指实时音频采集（libopenzilo Opus + 实时预览）
  Sources/OpenZiloFind       ARKit + RSSI 粒子滤波寻戒
  Sources/OpenZiloGesture    戒指 IMU 手势 DTW 模板匹配
  Sources/LibOpenZilo        UniFFI 生成绑定（scripts/build-libopenzilo.sh）
scripts/                原生依赖与 XcodeGen 初始化脚本
Config/                 共享 xcconfig 配置（本地覆盖写入 Config/Local.xcconfig）
```

与 Android 版的主要差异：
- 不提供第三方 AIDL 跨应用接口。
- 实时转写显示在键盘面板中，松开按键后插入润色结果。
- 容忍单次录音最多 1 秒的蓝牙丢帧（静音补齐而非整段作废）。
- 连接戒指时预热模型，空闲 10 分钟或内存警告时释放；iOS 26+ 可切换零应用内存占用的系统 `SpeechAnalyzer`。

</details>

## OpenZilo 生态

- [OpenZilo](https://github.com/ziloai/OpenZilo) — Python SDK、CLI 与开源穿戴平台文档
- [OpenZilo-Connect](https://github.com/ziloai/OpenZilo-Connect) — Android 戒指伴侣应用与连接服务
- [OpenZilo-Input](https://github.com/ziloai/OpenZilo-Input) — Android 戒指语音输入法
- [OpenZilo-Gesture](https://github.com/ziloai/OpenZilo-Gesture) — 自定义 IMU 手势采集与训练框架
- [libopenzilo](https://github.com/ziloai/libopenzilo) — 跨平台 Rust 协议引擎

## 社区

- 微信开发者群

  <img src="docs/assets/wechat-group.png" alt="OpenZilo 开发者微信群二维码" width="160">

- [Discord](https://discord.gg/pTJZ3RMHA5)
- [GitHub Discussions](https://github.com/ziloai/OpenZilo/discussions)

## 许可证

采用 [Mozilla Public License 2.0](LICENSE) 开源许可。第三方组件沿用各自许可，包括 [sherpa-onnx（Apache-2.0）](App/Resources/Licenses/Apache-2.0.txt)，详见 [NOTICE.txt](App/Resources/Licenses/NOTICE.txt)。
