<div align="center">

<img src="MacHost/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" height="128" alt="Kagamina アプリアイコン" />

# Kagamina

**手元のiPhoneからMacを120Hzで操作する。**  
*クラウドなし、中継サーバなし。Apple純正スタックだけで組んだPure Swift製リモートデスクトップ。*

[![CI](https://img.shields.io/github/actions/workflow/status/Twil3akine/Kagamina/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=CI)](https://github.com/Twil3akine/Kagamina/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Twil3akine/Kagamina?style=flat-square&color=007AFF&logo=github)](https://github.com/Twil3akine/Kagamina/releases)
[![Swift](https://img.shields.io/badge/Swift-Pure%20Native-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20iOS%2017%2B-111111?style=flat-square&logo=apple&logoColor=white)](#動作環境)
[![License](https://img.shields.io/github/license/Twil3akine/Kagamina?style=flat-square&color=blue)](LICENSE)

[English](README.md) · **日本語**

[特徴](#特徴) · [パイプライン](#パイプライン) · [クイックスタート](#クイックスタート) · [ジェスチャー](#ジェスチャー) · [構成](#構成)

</div>

---

## 特徴

既存のリモートデスクトップアプリは、クロスプラットフォーム基盤のオーバーヘッドや外部リレー経由の遅延、macOS特有の操作感との噛み合わなさが気になりやすい。**Kagamina**はAppleのハードウェアメディア処理とMetal描画基盤を直接叩くPure Swift構成で、**Tailscale**・**WireGuard**・**LAN**といったプライベートネットワーク上での快適な操作に絞って作っている。

| | 主な機能 |
| :--- | :--- |
| **くっきりしたRetina映像** | `ScreenCaptureKit`でディスプレイをRetinaの物理解像度（最大3K/60fps）のままキャプチャし、`VideoToolbox`（HEVC / H.264、Full-Range BT.709、先読み遅延ゼロ、2倍バースト許容）でハードウェアエンコードする。iOS側は`CVMetalTextureCache`によるゼロコピー描画と120Hz Metal NV12シェーダー、リアルタイムのCASシャープニングで小さな文字のにじみを抑える。 |
| **省電力な描画と音声** | 新しいフレームや表示領域の変更時だけGPUを起こすイベント駆動Metalレンダリングを採用している。システム音声はAAC-LC（128kbps）とDTX無音抑制で帯域を約12分の1に削減し、無音時は`0kbps`かつ`AVAudioEngine`を自動休止する。省電力向けのPower Saver（1080p/30fps）プリセットも用意した。 |
| **軽快なトラックパッドとタッチ操作** | 入力は`@MainActor`を通さず`userInteractive`キューで処理する固定12バイトのバイナリプロトコルで送る。トラックパッドモードとダイレクトタッチモードの両方に対応し、120Hz `CADisplayLink`の慣性スクロール、ドラッグロック、画面端オートスクロール、最大4.5倍のGPUピンチズームが使える。 |
| **macOS向けの日本語・キーボード入力** | iOSのネイティブキーボードで確定したUTF-8文字列をそのままMacへ送るため、日本語や絵文字が文字化けしない（元のクリップボード内容は自動復元する）。BluetoothキーボードやiPad Magic Keyboardの物理キー転送（`UIKeyboardHIDUsage`＋修飾キー）、Space切替、Mission Controlにも対応する。 |
| **手間のかからない接続と運用** | QRコードペアリング（`kagamina://connect`）、Bonjour（`_kagamina._tcp`）による同一LAN自動検出、接続先プロファイル保存、自動再接続、セッション中のMacスリープ抑止（`IOPMAssertion`）、ログイン時自動起動（`SMAppService`）、マルチディスプレイ切替、オプションのHiDPI仮想ディスプレイ（`CGVirtualDisplay`）、自動ビットレート制御（ABR）を備える。 |
| **証明書不要のE2E暗号化** | 映像・音声・入力・クリップボードの通信はすべて、ホスト側の6桁パスコードからSHA-256で鍵を導出するTLS 1.2 PSK（AES-256-GCM-SHA384 / AES-128-GCM-SHA256）で暗号化する。証明書や外部認証局の管理はいらない。 |

---

## パイプライン

```mermaid
flowchart LR
    subgraph Mac["macOS Host (KagaminaHost)"]
        SC["ScreenCaptureKit\nRetina 3K/60fps + 48kHz Audio"]
        VE["VideoToolbox\nHEVC / H.264 · BT.709"]
        AE["AAC-LC 128kbps\n+ DTX 無音抑制"]
        II["CGEvent Injector\n12B バイナリ高速経路"]
        SC --> VE
        SC --> AE
    end

    NET(("TLS 1.2 PSK\nTailscale / WireGuard / LAN"))

    subgraph iOS["iOS / iPadOS Client (Kagamina)"]
        VD["VideoToolbox\n非同期・遅延ゼロデコード"]
        MT["イベント駆動 Metal\nNV12 + CAS シャープニング · 120Hz"]
        AP["AVAudioEngine\n無音時オートスリープ"]
        IN["トラックパッド / 直接タッチ\n+ 物理キーボード"]
        VD --> MT
    end

    VE --> NET
    AE --> NET
    NET --> VD
    NET --> AP
    IN --> NET
    NET --> II
```

---

## クイックスタート

### 動作環境

- **Mac Host**: macOS 14.0以降（Apple Silicon推奨）、Xcode 16以降
- **iOS Client**: iOS / iPadOS 17.0以降
- **ネットワーク**: **Tailscale**や**WireGuard**などのプライベートメッシュ、または自宅LAN

> [!IMPORTANT]
> 通信は6桁パスコード由来のTLS 1.2 PSKで暗号化しているが、プライベートネットワーク内での利用を前提としている。**Tailscale**・**WireGuard**・LAN上で動かし、ポート`48100`をインターネットへ直接公開しないこと。

### 1. クローンと署名設定

```bash
git clone https://github.com/Twil3akine/Kagamina.git
cd Kagamina
cp Local.xcconfig.example Local.xcconfig
```

`Local.xcconfig`を開き、Apple Developer Team IDと任意のBundle Identifierを設定する（無料のApple ID / Personal Teamでもビルドできる）。

### 2. macOS Hostのビルドと起動

```bash
./scripts/build-host.sh
open ~/Applications/KagaminaHost.app
```

初回起動後、メニューバーアイコンからシステム設定を開き、**画面収録**と**アクセシビリティ**の権限を許可する。起動するとホストは自動で待ち受けを開始する。

### 3. iOS Clientのインストールと接続

1. Xcodeで`Kagamina.xcodeproj`を開き、`KagaminaiOS`スキームと接続したiPhone/iPadを選んで`⌘R`でインストールする。
2. Macのメニューバーに表示されたQRコードを読み取るか、Bonjourの一覧からMacを選ぶ（Tailscale IPと6桁パスコードの手入力も可能）。

> [!TIP]
> ソースファイルを追加・削除したときは、[XcodeGen](https://github.com/yonaskolb/XcodeGen)で`Kagamina.xcodeproj`を再生成できる：`xcodegen generate`

---

## ジェスチャー

| ジェスチャー | 動作 |
| :--- | :--- |
| **1本指ドラッグ / タップ** | カーソル移動 / 左クリック（ダブル・トリプルタップ対応） |
| **ダブルタップ＆ドラッグ** / **長押し＆ドラッグ** | ウィンドウ移動やテキスト選択（画面上下端で自動スクロール） |
| **2本指ダブルタップ**（非ズーム時） | **ドラッグロック**の切り替え（掴んだまま2本指スクロール可能） |
| **2本指タップ / ドラッグ** | 右クリック / 120Hz慣性スクロール |
| **ピンチイン / アウト** | 最大**4.5倍**のGPUズーム（ズーム中は2本指ドラッグでパン、2本指ダブルタップでリセット） |
| **画面端スワイプ** / **3本指スワイプ** | macOSのSpace切替、またはMission Control表示 |
| **右サイドメニュー** | クイック操作（`Space`、`Mission Control`、`⌘Space`、`⌘Tab`、`Ctrl+C`、矢印キー、クリップボード同期、横画面切替、ディスプレイ切替） |

---

## 構成

<details>
<summary><strong>プロジェクトのディレクトリ構成を見る</strong></summary>

```text
Kagamina/
├── Kagamina.xcodeproj             # XcodeGenで生成（macOS + iOS）
├── project.yml                    # XcodeGen定義
├── Config.xcconfig                # 公開ビルド設定（Local.xcconfigを任意読込）
├── Shared/                        # Swift Package: KagaminaCore
│   └── Sources/KagaminaCore/
│       ├── Models.swift           # 画質プリセット・入力イベント・テレメトリ
│       ├── Protocol.swift         # 12バイトフレーミング・映像/音声/入力パケット
│       └── Transport.swift        # Network.framework低遅延TCP + TLS-PSK通信
├── MacHost/                       # macOSメニューバー常駐ホスト（KagaminaHost）
│   ├── MacHostApp.swift           # MenuBarExtra UI（QRペアリング・パスコード・権限・統計）
│   ├── HostEngine.swift           # 認証・ABR・スリープ抑止・高速入力・クリップボード同期
│   ├── ScreenCaptureEngine.swift  # ScreenCaptureKit Retina映像 + 48kHz AAC-LC/DTX音声
│   ├── VideoEncoder.swift         # VideoToolbox HEVC/H.264リアルタイムエンコーダ
│   ├── VirtualDisplayManager.swift# HiDPI CGVirtualDisplay管理
│   └── InputInjector.swift        # HID CGEvent注入・滑らかなスクロール・Unicode入力
└── iOSClient/                     # iOS / iPadOSクライアント（Kagamina）
    ├── ConnectView.swift          # Bonjour検出・保存プロファイル・プリセット・QRボタン
    ├── QRScannerView.swift        # ペアリング用QRコードスキャナ
    ├── RemoteSessionView.swift    # フルスクリーン画面・Unicode入力バー・右サイドメニュー・HUD
    ├── RemoteClientEngine.swift   # 低遅延受信ループ・自動再接続・RTT/FPS計測
    ├── VideoDecoder.swift         # VideoToolbox非同期ハードウェアデコーダ
    ├── MetalVideoView.swift       # イベント駆動120Hz Metal描画・ズーム・トラックパッド＆タッチ
    ├── VideoShaders.metal         # Full-Range BT.709 NV12 -> sRGB + CASシャープニング
    └── AudioPlayer.swift          # AVAudioEngine AAC-LC再生・無音時オートスリープ
```

</details>

---

## ライセンス

**GNU General Public License v3.0（GPL-3.0）** のもとで公開している。詳細は[LICENSE](LICENSE)を参照。
