<p align="center">
  <a href="https://openzilo.com"><img src="docs/assets/openzilo-hero.png" alt="OpenZilo ring" width="960"></a>
</p>

<h1 align="center">OpenZilo Input for iOS</h1>

<p align="center">On-device voice input keyboard and companion app for the <a href="https://openzilo.com">OpenZilo</a> smart ring.</p>

<p align="center">
  <a href="https://github.com/ziloai/OpenZilo-Input-iOS/actions/workflows/ios.yml"><img src="https://github.com/ziloai/OpenZilo-Input-iOS/actions/workflows/ios.yml/badge.svg" alt="iOS CI"></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?logo=apple&amp;logoColor=white" alt="iOS 17+">
  <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&amp;logoColor=white" alt="Swift 5">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MPL--2.0-555555" alt="MPL-2.0"></a>
  <a href="https://discord.gg/pTJZ3RMHA5"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&amp;logoColor=white" alt="Discord"></a>
</p>

<p align="center">
  <a href="https://openzilo.com">Website</a> ·
  <a href="https://openzilo.com/buy">Get the Kit</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="#build-from-source">Build</a> ·
  <a href="#community">Community</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

Hold the button on your [OpenZilo](https://openzilo.com) ring and speak — OpenZilo Input turns your voice into text in any iOS app with on-device speech recognition.

Built on the [OpenZilo](https://github.com/ziloai/OpenZilo) wearable platform and [libopenzilo](https://github.com/ziloai/libopenzilo), this all-in-one iOS app combines [OpenZilo Connect](https://github.com/ziloai/OpenZilo-Connect) and [OpenZilo Input](https://github.com/ziloai/OpenZilo-Input) into one companion app plus a keyboard extension:

- **Voice dictation keyboard** — hold the ring button to speak in any app; Chinese & English stream live, final pass also supports Japanese, Korean, and Cantonese.
- **Ring management & OTA** — background BLE reconnect, device info, and verified firmware updates.
- **Ring button & IMU gestures** — single/double press actions and custom DTW IMU gestures (`OpenZiloGesture`).
- **Locate ring** — ARKit + Bluetooth RSSI particle-filter compass to find a nearby ring (`OpenZiloFind`).
- **Live translator** — two-sided conversation translation with Apple Translation and optional Doubao streaming ASR.

## Get started

Requires an [OpenZilo ring](https://openzilo.com/buy) and an iPhone running **iOS 17 or later**.

1. **Ring** tab: tap **Find ring**, pick your ring, and allow Bluetooth.
2. **Dictation** tab: download the local speech models (~418 MiB), then enable **OpenZilo Input** and **Allow Full Access** in **Settings › General › Keyboard › Keyboards**.
3. Switch to **OpenZilo Input** in any text field, hold the ring button to speak, and release to insert polished text at the cursor.

## Recognition and privacy

- **100% on-device dictation** via sherpa-onnx (or optional Apple `SpeechAnalyzer` on iOS 26+) — no audio is uploaded and no audio or transcript history is stored.
- **Private fields protected** — audio is only decoded while the keyboard is active in an eligible text field; password and sensitive fields are disabled.
- The optional **Translator** tab only sends audio to Doubao ASR if you explicitly configure an API key and open that tab.

## Build from source

Requires macOS with **Xcode 16+**, [rustup](https://rustup.rs), and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/ziloai/OpenZilo-Input-iOS.git
cd OpenZilo-Input-iOS
scripts/bootstrap.sh
open OpenZilo.xcodeproj
```

Create `Config/Local.xcconfig` (git-ignored) with your Apple signing team:

```xcconfig
DEVELOPMENT_TEAM = ABCDE12345
// Optional overrides:
// OPENZILO_BUNDLE_ID = com.example.openzilo
// OPENZILO_APP_GROUP = group.com.example.openzilo
// DOUBAO_API_KEY =
```

Run unit tests:

```bash
cd OpenZiloKit
xcodebuild test -scheme OpenZiloKit-Package -destination 'platform=iOS Simulator,name=iPhone 16'
```

<details>
<summary>Architecture &amp; differences from Android</summary>

iOS keyboard extensions cannot hold a BLE connection or load a ~400 MB speech model within their memory limit, so the iOS port combines Connect and Input into one app + keyboard extension communicating via App Group JSON files and Darwin notifications (`DictationBridge`).

```text
App/                    SwiftUI app (Ring, Firmware, Dictation, Translator)
Keyboard/               OpenZilo Input keyboard extension
OpenZiloKit/
  Sources/OpenZiloShared     App <-> keyboard bridge, transcript polish, field policy
  Sources/OpenZiloCore       CoreBluetooth transport, RingSession, firmware catalog
  Sources/OpenZiloSpeech     sherpa-onnx recognition, model download & verification
  Sources/OpenZiloDictation  Live ring audio capture (libopenzilo Opus + live preview)
  Sources/OpenZiloFind       ARKit + RSSI particle filter for locating a nearby ring
  Sources/OpenZiloGesture    DTW gesture template matching on ring IMU streams
  Sources/LibOpenZilo        Generated UniFFI bindings (scripts/build-libopenzilo.sh)
scripts/                Native dependency and XcodeGen bootstrap scripts
Config/                 Shared xcconfig settings (override in Config/Local.xcconfig)
```

Key differences from Android:
- No third-party AIDL API (iOS has no cross-app ring broker).
- Live preview renders in the keyboard panel; polished text inserts on button release.
- Up to 1 s of dropped BLE audio frames per recording is silence-filled instead of discarding the recording.
- Local models warm on ring connect and unload after 10 min idle or on memory warning; iOS 26+ supports Apple's zero-app-memory `SpeechAnalyzer`.

</details>

## OpenZilo Ecosystem

- [OpenZilo](https://github.com/ziloai/OpenZilo) — Python SDK, CLI, and hardware platform docs
- [OpenZilo-Connect](https://github.com/ziloai/OpenZilo-Connect) — Android ring companion & connection broker
- [OpenZilo-Input](https://github.com/ziloai/OpenZilo-Input) — Android voice input method
- [OpenZilo-Gesture](https://github.com/ziloai/OpenZilo-Gesture) — Custom IMU gesture studio & recognition
- [libopenzilo](https://github.com/ziloai/libopenzilo) — Shared Rust protocol engine

## Community

- WeChat developer group

  <img src="docs/assets/wechat-group.png" alt="OpenZilo WeChat developer group QR code" width="160">

- [Discord](https://discord.gg/pTJZ3RMHA5)
- [GitHub Discussions](https://github.com/ziloai/OpenZilo/discussions)

## License

Licensed under the [Mozilla Public License 2.0](LICENSE). Third-party components retain their own licenses, including [sherpa-onnx (Apache-2.0)](App/Resources/Licenses/Apache-2.0.txt); see [NOTICE.txt](App/Resources/Licenses/NOTICE.txt).
