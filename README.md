# Kagamina

A pure-Swift, ultra-low-latency native remote desktop host (macOS) and client (iOS / iPadOS) built directly on Apple's hardware media and graphics stack.

Designed for self-hosted, private-network use (Tailscale / WireGuard / LAN) with first-class macOS gestures, zero-garble Unicode/IME text input, and 120Hz Metal rendering.

---

## Key Features

- **End-to-End TLS-PSK Encryption**
  - All video, audio, input, and clipboard traffic is encrypted in transit with **TLS 1.2 PSK (`AES-256-GCM-SHA384` / `AES-128-GCM-SHA256`)** using a 256-bit key derived via SHA-256 from the host's 6-digit passcode — no certificates or external CA required.
- **Hardware-Accelerated Video & Power-Optimized Audio Pipeline**
  - **macOS Host:** Captures display at native **Retina physical pixel resolution** (up to 3K/60fps) and 48kHz system audio simultaneously via `ScreenCaptureKit`, hardware-encoded with `VideoToolbox` (HEVC / H.264, Full-Range BT.709, zero-frame lookahead delay, relaxed 2× burst headroom). System audio is compressed with **AAC-LC (128 kbps)** and **silence suppression (DTX)** to cut audio bandwidth by ~12× and transmit 0 kbps during silence.
  - **iOS Client:** Hardware-decoded via `VideoToolbox` (asynchronous, Full-Range `420f`, zero temporal reorder buffer) and rendered zero-copy (`CVMetalTextureCache`) through a custom **event-driven Metal NV12 (BT.709) shader** with real-time **Contrast-Adaptive Sharpening (CAS)** for crisp text (waking the GPU only on new frames or viewport changes, plus automatic audio engine sleep during silence and a dedicated **Power Saver 1080p/30fps** preset).
- **Ultra-Low-Latency Input & Native Trackpad Feel**
  - Fixed **12-byte binary input protocol** (`BinaryInputPacket`) processed directly on the `userInteractive` network queue, bypassing `@MainActor`.
  - Sub-pixel pointer & scroll accumulation, 120Hz `CADisplayLink` inertial scroll momentum, axis locking, and zero-delay single tap.
  - **Drag & Scroll:** Double-tap-and-drag (1.5-tap), long-press drag, automatic edge-scrolling while dragging near screen edges, and **Drag Lock** (2-finger double-tap or toolbar toggle) for scrolling freely while holding a drag.
- **macOS-First Ergonomics**
  - **Clean Japanese / Unicode / Emoji Input:** Commits finalized UTF-8 text from the native iOS keyboard directly to macOS (restoring the previous clipboard automatically).
  - **Physical Hardware Keyboard Support:** Forwards Bluetooth / iPad Magic Keyboard presses (`UIKeyboardHIDUsage` + Command/Option/Control/Shift modifiers) directly to macOS.
  - **Space Switching & Mission Control:** One-handed screen-edge swipe or 3-finger swipe, plus a collapsible quick-action dock (`Space`, `Mission Control`, `⌘Space`, `⌘Tab`, `Ctrl+C`, arrow keys, clipboard sync).
  - **GPU Pinch-to-Zoom:** Smooth up to 4.5x zoom on Metal with adaptive cursor sensitivity damping.
- **Zero-Config LAN Discovery, Multi-Display & Launch at Login**
  - **Bonjour (mDNS) Discovery (`_kagamina._tcp`):** Automatically discovers nearby Macs on the same network without typing an IP address.
  - **Multi-Display Selection & Virtual Display:** Switch between connected physical displays from either the macOS menu bar or iOS settings, or spin up an optional HiDPI `CGVirtualDisplay`.
  - **Launch at Login (`SMAppService`):** Native one-click auto-start toggle in the macOS menu bar.
  - **Adaptive Bitrate (ABR):** Automatically scales bitrate down under network backpressure and recovers smoothly without manual tuning.

---

## Architecture

```text
Kagamina/
├── Kagamina.xcodeproj             # Generated via XcodeGen (macOS + iOS)
├── project.yml                    # XcodeGen specification
├── Config.xcconfig                # Public build defaults (includes optional Local.xcconfig)
├── Shared/                        # Swift Package: KagaminaCore
│   └── Sources/KagaminaCore/
│       ├── Models.swift           # Quality presets, input events, telemetry
│       ├── Protocol.swift         # 12-byte wire framing, Video/Audio/BinaryInput packets
│       └── Transport.swift        # Network.framework low-latency TCP transport
├── MacHost/                       # macOS menu bar host app (KagaminaHost)
│   ├── MacHostApp.swift           # MenuBarExtra UI (IP, 6-digit passcode, permissions, telemetry)
│   ├── HostEngine.swift           # Auth, ABR, fast-path input dispatch, clipboard sync
│   ├── ScreenCaptureEngine.swift  # ScreenCaptureKit video + 48kHz PCM audio capture
│   ├── VideoEncoder.swift         # VideoToolbox HEVC/H.264 real-time encoder
│   ├── VirtualDisplayManager.swift# Dynamic HiDPI CGVirtualDisplay manager
│   └── InputInjector.swift        # HID CGEvent injection, smooth scroll, Unicode text commit
└── iOSClient/                     # iOS / iPadOS client app (Kagamina)
    ├── ConnectView.swift          # Connection setup, presets, gesture reference
    ├── RemoteSessionView.swift    # Fullscreen session, Unicode input bar, quick dock, HUD
    ├── RemoteClientEngine.swift   # Low-latency receive loop, RTT/FPS telemetry
    ├── VideoDecoder.swift         # VideoToolbox hardware decoder
    ├── MetalVideoView.swift       # Metal 120Hz NV12 renderer, zoom, drag-and-scroll gestures
    ├── VideoShaders.metal         # BT.709 NV12 -> sRGB fragment shader
    └── AudioPlayer.swift          # AVAudioEngine low-latency PCM playback
```

---

## Requirements

- **Mac Host:** macOS 14.0+ (Apple Silicon recommended), Xcode 16+
- **iOS Client:** iOS / iPadOS 17.0+
- **Network:** Private encrypted mesh network such as **Tailscale** or **WireGuard** is strongly recommended.

> **Security Note:** Kagamina encrypts all traffic using TLS 1.2 PSK (AES-256-GCM) derived from the 6-digit passcode. For defense-in-depth and NAT traversal, running over a private encrypted mesh such as **Tailscale** or **WireGuard** is still strongly recommended — do not expose port `48100` directly to the public internet.

---

## Build & Run

### 1. Clone & Configure Signing

```sh
git clone https://github.com/Twil3akine/Kagamina.git
cd Kagamina
cp Local.xcconfig.example Local.xcconfig
```

Edit `Local.xcconfig` with your Apple Developer Team ID and unique Bundle Identifiers (a free Apple ID / Personal Team works).

### 2. Build & Run macOS Host

```sh
./scripts/build-host.sh
open ~/Applications/KagaminaHost.app
```

On first launch, click the menu bar icon and grant both **Screen Recording** and **Accessibility** permissions in System Settings.

### 3. Build & Install iOS Client

1. Open `Kagamina.xcodeproj` in Xcode.
2. Select the **`KagaminaiOS`** scheme and your connected iPhone/iPad.
3. Press **Run (`⌘R`)**.
4. Enter the Host's Tailscale/LAN IP and the 6-digit passcode shown in the Mac menu bar.

### Regenerating the Xcode Project (optional)

If you add or remove source files, regenerate `Kagamina.xcodeproj` with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
xcodegen generate
```

---

## Gestures

| Gesture | Action |
| :--- | :--- |
| **1-finger drag / tap** | Move cursor / instant left click (supports double & triple tap) |
| **Double-tap & drag** or **Long-press & drag** | Drag window / select text (auto-scrolls near top/bottom edge) |
| **2-finger double-tap** (when not zoomed) | Toggle **Drag Lock** (scroll freely with 2 fingers while dragging) |
| **2-finger tap / drag** | Right click / inertial smooth scroll |
| **Pinch in / out** | GPU zoom up to 4.5x (2-finger drag pans when zoomed; 2-finger double-tap resets) |
| **Left / right screen-edge swipe** | Switch macOS Space left / right |
| **3-finger swipe left / right / up** | Space switch / Mission Control |

---

## License

This project is licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see the [LICENSE](LICENSE) file for details.
