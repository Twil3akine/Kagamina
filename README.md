<div align="center">

<img src="MacHost/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" height="128" alt="Kagamina App Icon" />

# Kagamina

**Your Mac, in your pocket at 120Hz.**  
*A pure-Swift, ultra-low-latency native remote desktop for macOS & iOS — zero cloud, zero relays, zero bloat.*

[![CI](https://img.shields.io/github/actions/workflow/status/Twil3akine/Kagamina/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=CI)](https://github.com/Twil3akine/Kagamina/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Twil3akine/Kagamina?style=flat-square&color=007AFF&logo=github)](https://github.com/Twil3akine/Kagamina/releases)
[![Swift](https://img.shields.io/badge/Swift-Pure%20Native-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![Platforms](https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20iOS%2017%2B-111111?style=flat-square&logo=apple&logoColor=white)](#requirements)
[![License](https://img.shields.io/github/license/Twil3akine/Kagamina?style=flat-square&color=blue)](LICENSE)

**English** · [日本語](README.ja.md)

[Why Kagamina](#why-kagamina) · [Pipeline](#pipeline) · [Quick Start](#quick-start) · [Gestures](#gestures) · [Architecture](#architecture)

</div>

---

## Why Kagamina

Most remote desktop apps wrap cross-platform engines, relay through third-party servers, or butcher macOS ergonomics. **Kagamina** talks directly to Apple's hardware media and graphics stack from end to end, built for private networks like **Tailscale**, **WireGuard**, and **LAN**.

| | What you get |
| :--- | :--- |
| **Sharp Retina Video** | Native physical-pixel capture via `ScreenCaptureKit` (up to **3K/60fps**), hardware-encoded with `VideoToolbox` (HEVC / H.264, Full-Range BT.709, zero-lookahead, 2× burst headroom) and rendered zero-copy on iOS through a **120Hz Metal NV12 shader** with real-time **Contrast-Adaptive Sharpening (CAS)**. |
| **Battery-First Engine** | **Event-driven Metal rendering** wakes the GPU only on new frames or viewport changes. System audio streams as **AAC-LC (128 kbps)** with **DTX silence suppression** (~12× lower bandwidth, `0 kbps` when silent), auto-sleeps `AVAudioEngine` on silence, and includes a **Power Saver (1080p/30fps)** preset. |
| **Native Trackpad & Touch** | Fixed **12-byte binary input packets** dispatched straight on `userInteractive` (bypassing `@MainActor`). Supports both **Trackpad** and **Direct Touch** modes, 120Hz `CADisplayLink` inertial scroll, Drag Lock, edge auto-scroll, and **4.5× GPU pinch-to-zoom**. |
| **macOS-First Input** | Zero-garble **Japanese / Unicode / Emoji** input from the native iOS keyboard (with automatic clipboard restore), full **hardware keyboard** pass-through (`UIKeyboardHIDUsage` + modifiers), and native Space / Mission Control gestures. |
| **Zero-Friction Connection** | **QR Code Pairing** (`kagamina://connect`), **Bonjour (`_kagamina._tcp`)** LAN discovery, **Saved Host Profiles**, **Auto-Reconnect**, **Host Sleep Prevention** (`IOPMAssertion`), **Launch at Login** (`SMAppService`), **Multi-Display** switching, optional HiDPI `CGVirtualDisplay`, and **Adaptive Bitrate (ABR)**. |
| **End-to-End Encrypted** | All video, audio, input, and clipboard traffic is encrypted with **TLS 1.2 PSK (`AES-256-GCM-SHA384` / `AES-128-GCM-SHA256`)** derived via SHA-256 from your 6-digit passcode — no certificates or external CA required. |

---

## Pipeline

```mermaid
flowchart LR
    subgraph Mac["macOS Host (KagaminaHost)"]
        SC["ScreenCaptureKit\nRetina 3K/60fps + 48kHz Audio"]
        VE["VideoToolbox\nHEVC / H.264 · BT.709"]
        AE["AAC-LC 128kbps\n+ DTX Silence Suppression"]
        II["CGEvent Injector\n12B Binary Fast-Path"]
        SC --> VE
        SC --> AE
    end

    NET(("TLS 1.2 PSK\nTailscale / WireGuard / LAN"))

    subgraph iOS["iOS / iPadOS Client (Kagamina)"]
        VD["VideoToolbox\nAsync Zero-Reorder Decode"]
        MT["Event-Driven Metal\nNV12 + CAS Sharpening · 120Hz"]
        AP["AVAudioEngine\nAuto-Sleep on Silence"]
        IN["Trackpad / Direct Touch\n+ Hardware Keyboard"]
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

## Quick Start

### Requirements

- **Mac Host:** macOS 14.0+ (Apple Silicon recommended), Xcode 16+
- **iOS Client:** iOS / iPadOS 17.0+
- **Network:** Private mesh such as **Tailscale** or **WireGuard** (or local LAN)

> [!IMPORTANT]
> Kagamina encrypts all traffic with TLS 1.2 PSK derived from the 6-digit passcode, but it is designed for private networks. Run it over **Tailscale**, **WireGuard**, or your LAN — never expose port `48100` directly to the public internet.

### 1. Clone & Configure Signing

```bash
git clone https://github.com/Twil3akine/Kagamina.git
cd Kagamina
cp Local.xcconfig.example Local.xcconfig
```

Set your Apple Developer Team ID and unique Bundle Identifiers in `Local.xcconfig` (a free Apple ID / Personal Team works).

### 2. Build & Launch macOS Host

```bash
./scripts/build-host.sh
open ~/Applications/KagaminaHost.app
```

On first launch, click the menu bar icon and grant **Screen Recording** and **Accessibility** permissions in System Settings. The host starts listening automatically.

### 3. Install iOS Client & Pair

1. Open `Kagamina.xcodeproj` in Xcode, select the **`KagaminaiOS`** scheme and your iPhone/iPad, and hit **`⌘R`**.
2. Scan the **QR code** from the Mac menu bar (or pick your Mac via **Bonjour** / enter its Tailscale IP and 6-digit passcode).

> [!TIP]
> Added or removed source files? Regenerate `Kagamina.xcodeproj` anytime with [XcodeGen](https://github.com/yonaskolb/XcodeGen): `xcodegen generate`

---

## Gestures

| Gesture | Action |
| :--- | :--- |
| **1-finger drag / tap** | Move cursor / instant left click (double & triple tap supported) |
| **Double-tap & drag** or **Long-press & drag** | Drag windows / select text (auto-scrolls near screen edges) |
| **2-finger double-tap** *(unzoomed)* | Toggle **Drag Lock** (scroll freely with 2 fingers while holding a drag) |
| **2-finger tap / drag** | Right click / 120Hz inertial smooth scroll |
| **Pinch in / out** | GPU zoom up to **4.5×** *(2-finger drag pans; 2-finger double-tap resets)* |
| **Screen-edge swipe** or **3-finger swipe** | Switch macOS Space left / right, or open Mission Control |
| **Right-side drawer** | Quick actions (`Space`, `Mission Control`, `⌘Space`, `⌘Tab`, `Ctrl+C`, arrows, clipboard, landscape toggle, display switch) |

---

## Architecture

<details>
<summary><strong>Explore project layout</strong></summary>

```text
Kagamina/
├── Kagamina.xcodeproj             # Generated via XcodeGen (macOS + iOS)
├── project.yml                    # XcodeGen specification
├── Config.xcconfig                # Public build defaults (includes optional Local.xcconfig)
├── Shared/                        # Swift Package: KagaminaCore
│   └── Sources/KagaminaCore/
│       ├── Models.swift           # Quality presets, input events, telemetry
│       ├── Protocol.swift         # 12-byte wire framing, Video/Audio/BinaryInput packets
│       └── Transport.swift        # Network.framework low-latency TCP + TLS-PSK transport
├── MacHost/                       # macOS menu bar host app (KagaminaHost)
│   ├── MacHostApp.swift           # MenuBarExtra UI (QR pairing, passcode, permissions, telemetry)
│   ├── HostEngine.swift           # Auth, ABR, sleep assertion, fast-path input, clipboard sync
│   ├── ScreenCaptureEngine.swift  # ScreenCaptureKit Retina video + 48kHz AAC-LC/DTX audio
│   ├── VideoEncoder.swift         # VideoToolbox HEVC/H.264 real-time encoder
│   ├── VirtualDisplayManager.swift# Optional HiDPI CGVirtualDisplay manager
│   └── InputInjector.swift        # HID CGEvent injection, smooth scroll, Unicode text commit
└── iOSClient/                     # iOS / iPadOS client app (Kagamina)
    ├── ConnectView.swift          # Bonjour discovery, saved host profiles, presets, QR button
    ├── QRScannerView.swift        # Camera QR code scanner for instant pairing
    ├── RemoteSessionView.swift    # Fullscreen session, Unicode bar, right-side drawer, HUD
    ├── RemoteClientEngine.swift   # Low-latency receive loop, auto-reconnect, RTT/FPS telemetry
    ├── VideoDecoder.swift         # VideoToolbox async hardware decoder
    ├── MetalVideoView.swift       # Event-driven 120Hz Metal renderer, zoom, trackpad & touch
    ├── VideoShaders.metal         # Full-Range BT.709 NV12 -> sRGB + CAS sharpening shader
    └── AudioPlayer.swift          # AVAudioEngine AAC-LC playback with auto-sleep on silence
```

</details>

---

## License

Licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see [LICENSE](LICENSE) for details.
