<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="128" height="128" alt="anShot Icon" />
</p>

<h1 align="center">anShot</h1>

<p align="center">
  <strong>Native macOS screenshot, scrolling capture, Recording Studio, top-edge Shelf, encrypted multi-device sync, and AI automation suite</strong>
</p>

<p align="center">
  <a href="README.md">简体中文</a> | <strong>English</strong>
</p>

<p align="center">
  <a href="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml"><img src="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/zzhang-AL/anShot/releases"><img src="https://img.shields.io/github/v/release/zzhang-AL/anShot?label=Release&color=007AFF" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?logo=apple&logoColor=white" alt="macOS 13.0+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/Arch-Universal%20(arm64%20%2B%20x86__64)-2EA44F" alt="Universal">
  <img src="https://img.shields.io/badge/Sync-macOS%20%C2%B7%20Android%20%C2%B7%20iOS-0EA5E9" alt="Multi-Device Sync">
  <img src="https://img.shields.io/badge/MCP-7%20Tools-7C3AED" alt="MCP Ready">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#-highlights">Highlights</a> ·
  <a href="#-feature-overview">Features</a> ·
  <a href="#-end-to-end-encrypted-multi-device-sync">Multi-Device Sync</a> ·
  <a href="#-ai-agent-integration-mcp--cli--skill">MCP & CLI</a> ·
  <a href="#-download--installation">Install</a> ·
  <a href="#-keyboard-shortcuts">Shortcuts</a> ·
  <a href="#-building-from-source--releases">Build & Release</a>
</p>

---

## 💡 Highlights

**anShot** is a lightweight, menu-bar-first macOS utility built natively with **Swift 6** and Apple frameworks (AppKit, ScreenCaptureKit, Metal CoreImage, Accelerate vDSP, Apple Vision, Apple Translation, and Network.framework). It runs quietly without a Dock icon, enforces zero-window idle discipline with inactive blur sleep and cache reclamation, and ships with `-Osize` + Full LTO binary optimization.

- **Complete Capture & Annotation Suite**: Zero-jitter frozen overlay, wheel-based layer snapping, standalone rounded window capture, live Apple $G^2$ continuous-curve rounded selection export, 14 re-editable annotation tools (including variable-width organic ink strokes and dual-mask optical spotlights), bidirectional scrolling capture, and a lightweight Image Studio for stitching and PDF merging.
- **GPU-Accelerated Recording Studio**: Three-capsule floating liquid-glass setup island, 60fps capture with 60Hz cursor/click/keystroke telemetry, zero-phase Gaussian camera smoothing & auto-zoom, shared-session live camera PiP bubble, Accelerate vDSP spectral voice denoising & loudness leveling, plus live on-screen annotation and a presentation whiteboard.
- **Notch-Integrated Top-Edge Shelf**: 120Hz ProMotion geometry-morphing shelf anchored seamlessly to the MacBook notch with hover anti-accidental trigger protection, three visual themes, privacy blacklist clipboard history, click-to-paste into the focused input, and automatic idle memory release.
- **End-to-End Encrypted Multi-Device Sync**: Connects macOS, a native Android app, and Apple-signed iOS Shortcuts across four modes—**LAN Direct (zero setup)**, **Self-Hosted Server**, **LAN First + Self-Hosted Fallback**, and **LAN First + Tailscale Fallback**—protected end-to-end with HKDF-SHA256 + AES-256-GCM.
- **Built for AI Agents**: Ships with a spec-compliant **MCP** stdio server, CLI wrapper, and companion Agent Skill. A resident `0600` Unix Domain Socket proxy reuses `anShot.app`'s Screen Recording grant silently with zero focus stealing and a **4-layer security architecture**.
- **Offline & Private by Default**: OCR, system translation, scrolling registration, and voice DSP run **100% locally** by default; optional cloud engines (OpenAI-compatible, Claude, Baidu PP-OCRv6) remain opt-in with transparent indicators. *(Note: the desktop UI is currently in Simplified Chinese.)*

---

## ✨ Feature Overview

### 📸 1. Precision Capture, Standalone Windows & Modern Annotation
- **Silent Frozen Overlay**: Captures at native brightness with a real-time pixel loupe and color HUD (`C` for HEX, `⇧C` for RGB). Scroll the mouse wheel before dragging to cycle *Element → Window → Full Screen*, or press `⌘A` for full display.
- **WYSIWYG Standalone Windows**: Press `Space` for window mode, `Tab` / `⇧Tab` to cycle stacked windows underneath the cursor, and `⌥ + Click` to temporarily toggle soft drop shadows while preserving native transparent rounded corners—even for occluded windows.
- **Live Continuous-Curve Rounded Selections**: Selection frames and exports support Apple $G^2$ continuous corner rounding with transparent edges.
- **14 Re-Editable Annotation Tools**: Rectangle, Ellipse, Line, Arrow, Curved Arrow, Freehand Pen, Text, Area/Brush Redaction (Mosaic, 3-Pass Gaussian Blur, Solid Fill), Dual-Mask Optical Spotlight, Auto-Increment Numbering, Adaptive Highlighter, Engineering T-Ruler, and Optical Magnifier. Features a **single-stroke variable-width organic ink engine** with 45° hachure fills, a visual drag-and-drop toolbar customizer, and unlimited Undo/Redo.

### 🎬 2. Recording Studio, Quick Capture & Live Presentation Tools
- **Floating Three-Capsule Setup Island**: Replaces legacy checkboxes with a 5-tile icon toggle bar (Microphone / System Audio / Live Camera Bubble / Click Ripples / Keystroke Overlay) and one-click actions for **Record GIF**, **Record Video**, and **Studio Mode**.
- **Live Floating Camera Bubble**: Shares a single `AVCaptureSession` seamlessly from setup through recording (zero flicker, green indicator turns off immediately when closed), with circle/rounded-rect shapes, magnetic canvas corners, wheel resize, cursor auto-dodge, and `⌃⌥C` presenter spotlight mode.
- **Metal CoreImage GPU Recording Studio**:
  - **Physical Camera & Cursor Polish**: 60Hz telemetry powers zero-phase symmetric Gaussian smoothing, dead-zone stabilization, and click-clustered auto-zoom (plus manual fixed-point locking), paired with crisp vector cursors, layered optical click ripples, and multi-keycap liquid-glass keystroke badges (filtering normal typing noise and password fields automatically).
  - **Canvas Styling & Multi-Track Timeline**: 8 curated soft-gradient wallpapers plus custom/desktop wallpaper blur, 5 aspect ratios (Original / 16:9 / 9:16 / 1:1 / 4:3), and a multi-track timeline supporting trim, cut segments, localized speed-ups, zoom spans, and presenter spotlight spans.
  - **Broadcast-Grade Voice Processing**: Apple Accelerate vDSP 512-point STFT Wiener spectral denoising and full-clip pre-scanned constant loudness leveling (100% consistent between live preview and export, purifying only the microphone track while keeping system audio untouched).
  - **Fast Hardware Export & Project Library**: Hardware H.264 / HEVC, streaming GIF, pure-Swift animated WebP & APNG export, plus a centralized project library for reopening recordings or importing external videos.
- **Live Recording Annotations & Whiteboard**: Annotate directly during recording with a 60fps fading halo laser pointer, press backtick (`` ` ``) for instant click-through, or launch a 4-background presentation whiteboard.

### 📜 3. Scrolling Capture, In-Place OCR/Translation & Image Studio
- **Bidirectional Scrolling Capture**: In-house multi-feature registration with rival-hypothesis separation, optional smooth auto-scrolling (yields to manual wheel input and auto-stops at the bottom), sticky header/footer & fixed sidebar cleanup, and segment undo (`⌘Z`).
- **In-Place OCR & Overlay Translation**: Offline Apple Vision recognition (chunked ultra-long image OCR + QR/barcode scanning) lets you highlight and copy text directly on top of the screenshot. Translation mode samples local background rings to render translated text back in place with instant original comparison, plus global selection translation:

| Capability | Default On-Device Engine (Zero Data Sent) | Optional Cloud Engines (BYO API Key / Endpoint) |
| :--- | :--- | :--- |
| **OCR** | Apple Vision (line-level bounding boxes) | OpenAI-compatible Vision, Anthropic Claude, Baidu PP-OCRv6 |
| **Translation** | Apple Translation (macOS 15.0+) | OpenAI-compatible, Anthropic Claude (works on macOS 13/14 too) |

- **Lightweight Image Studio**: Dedicated preview canvas and filmstrip for stitching multiple screenshots into one long image or merging them into a native PDF.

### 🧲 4. Notch-Integrated Top-Edge Shelf, Pins & Unified Settings
- **Top-Edge Shelf**: Auto-detects the physical MacBook notch with 120Hz ProMotion geometry morphing, optional anti-accidental hover protection (with `⌥`/`⌘`/`⌃`/`⇧` modifier wake), three visual themes (*Liquid Glass*, *Warm Linen*, *Obsidian*), clipboard history with privacy app blacklists, click-to-paste into the focused input, custom groups/pins/favorites, and 15-second idle thumbnail cache release.
- **Pinned Screenshots & Unified History**: Float screenshots, OCR outputs, or clipboard items above all windows with in-place re-annotation, zoom, opacity, click-through, and a searchable unified history archive.
- **High-Fidelity Export & 11-Section Settings**: Native Retina DPI preservation across PNG, JPEG, HEIC, and pure-Swift lossless WebP, optional background MIT `oxipng` lossless compression, a dual-column liquid-glass menu bar panel, and an 11-section searchable Settings window (*General*, *Notifications*, *Capture & Annotate*, *Shortcuts*, *Save & Export*, *Pinned*, *Shelf*, *Multi-Device Sync*, *OCR*, *Translation*, *About*).

---

## 🔄 End-to-End Encrypted Multi-Device Sync

anShot syncs clipboard items, text, and images in real time across **macOS**, a **native Android app**, and **iOS Shortcuts**. All encryption keys are derived locally from your shared passphrase (HKDF-SHA256 + AES-256-GCM)—neither the passphrase nor plaintext ever leaves your devices.

### Four Connection Modes

| Mode | Best For | Key Benefits |
| :--- | :--- | :--- |
| **LAN Direct (Zero Setup)** | Same Wi-Fi network | Built-in native macOS relay, 1-second QR pairing, zero open ports when disabled |
| **Self-Hosted Server** | Cross-network / 5G / remote work | Single ~6 MB Go binary (~12 MB idle RAM), automatic HTTPS/WSS & optional access key |
| **LAN First + Self-Hosted Fallback** | Seamless home-to-mobile transitions | Dual-active bridge: millisecond LAN at home, automatic failover to self-hosted on 5G |
| **LAN First + Tailscale Fallback** | Private mesh VPN setups | Millisecond LAN locally with automatic encrypted Tailscale interface / MagicDNS fallback |

### Clients & One-Line Self-Hosting
- **Android Native App** (Kotlin + Material 3): Download `anShot-Sync-Android.apk` from [GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest), scan the QR code to pair, and enjoy background sync, optional Accessibility-assisted auto-copy, Quick Settings tile, and Android Share sheet upload (see [mobile/android/README.md](mobile/android/README.md)).
- **iPhone / iPad**: Scan the QR code to open `/pair` and import the Apple-signed native iOS Shortcut with smart routing for images, Safari URLs, and plain text.
- **Self-Hosted Linux VPS / NAS** (full reference in [sync-server/README.md](sync-server/README.md)):

```bash
# One-line setup (auto-detects Docker/Go and prints a generated access key)
curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

# Public domain with automatic free HTTPS / WSS via Caddy
DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

# Or single-line Docker (multi-arch linux/amd64 & linux/arm64)
docker run -d --name anshot-sync-server --restart unless-stopped \
  -p 8787:8787 -v anshot-sync-data:/data \
  ghcr.io/zzhang-al/anshot-sync-server:latest
```

---

## 🤖 AI Agent Integration: MCP · CLI · Skill

Give AI coding assistants real visual feedback of your macOS desktop instead of guessing layouts.

### Silent Unix Socket Proxy & 4-Layer Security
The resident `anShot.app` hosts a private `0600` Unix Domain Socket proxy so MCP and CLI calls reuse `anShot.app`'s Screen Recording grant with zero focus stealing, no Dock bounce, and no separate TCC prompts for Cursor, Claude Code, or Terminal (with automatic background fallback if the app is not running):
1. **Kernel Code-Signature Verification**: Uses `LOCAL_PEERTOKEN` (`audit_token_t`) and Apple's `Security` framework to reject any peer process not signed identically to `anShot.app`.
2. **Master Kill Switch + Constant-Time Token (`ANSHOT_MCP_TOKEN`)**: Toggle automation anytime in **Settings → General**, optionally enforce a 256-bit random token, and copy ready-to-paste MCP JSON in one click.
3. **IPC Transfer Path Sandbox**: Restricts cross-process transfer outputs to a user-owned `0700` temp directory with traversal, symlink, and overwrite protection (`O_NOFOLLOW`).
4. **Sensitive Window Privacy Shield**: Automatically blocks automated capture, AX inspection, and recording of password managers, Keychain, and System Settings, excluding them at the WindowServer layer during full-screen automation captures.

### 1. Command-Line Interface (CLI)

```bash
mkdir -p ~/.local/bin
ln -sfn "<path-to-anShot>/tools/anshot" ~/.local/bin/anshot

# Inspect displays, Spaces, and windows
anshot list-displays
anshot list-desktops
anshot list-windows

# Capture an app, window (even occluded), region, or full screen
anshot capture --app "Safari" --out /tmp/safari.png
anshot capture --window 1234 --coordinate-grid --out /tmp/window.png
anshot capture --region 0,0,800,600 --format jpeg --quality 82 --out /tmp/region.jpg

# Offline OCR, Accessibility UI tree inspection, and bounded recording (1...15s)
anshot ocr --app "Safari"
anshot elements --app "Safari" --max-depth 4
anshot record --app "Safari" --duration 4 --format gif --out /tmp/demo.gif
```

### 2. MCP Server Setup (Cursor / Claude Code / Claude Desktop / Windsurf)

Copy the pre-filled configuration directly from **Settings → General**, or configure manually:

```json
{
  "mcpServers": {
    "anshot": {
      "command": "/Applications/anShot.app/Contents/MacOS/anShot",
      "args": ["--mcp"],
      "env": {
        "ANSHOT_MCP_TOKEN": "optional: paste token if token guard is enabled"
      }
    }
  }
}
```

#### 7 Built-in MCP Tools

| Tool | Description |
| :--- | :--- |
| `list_displays` | Lists all displays with ID, logical & physical resolution, scale factor, and global origin |
| `list_desktops` | Lists macOS Spaces / full-screen desktops per display and active state |
| `list_windows` | Lists windows across Spaces sorted by on-screen priority and area |
| `capture_screenshot` | Captures a window, app, region, or display with `format`, `quality`, `coordinate_grid`, and disk-only `include_image: false` mode |
| `ocr_screenshot` | Runs offline OCR on a screen target or local image and returns text with line bounding boxes |
| `inspect_window_elements` | Inspects the Accessibility (AX) element tree of a target window or app |
| `record_screen` | Records a bounded clip (`1...15` seconds) to GIF or MP4 for verifying UI motion |

### 3. Install the Companion Agent Skill

```bash
./tools/install-skill.sh
```

Installs [skills/anshot-screenshot/SKILL.md](skills/anshot-screenshot/SKILL.md) to `~/.agents/skills/` and links it into existing Claude / Codex skill directories.

---

## 🚀 Download & Installation

Download prebuilt assets from **[GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest)**:

| Platform / Component | Asset Name | Notes |
| :--- | :--- | :--- |
| **macOS (Recommended)** | `anShot-<version>.dmg` | Universal binary (Apple Silicon & Intel); drag into `Applications` |
| **macOS (Archive)** | `anShot-<version>.zip` | `ditto` archive preserving bundle metadata & signatures |
| **Android Sync App** | `anShot-Sync-Android.apk` | Native Kotlin + Material 3 client for QR pairing |
| **Linux Sync Server** | `anshot-sync-server-linux-amd64` / `arm64` | Static zero-dependency binaries (multi-arch GHCR image also published) |
| **Checksums** | `SHA256SUMS` | SHA-256 verification manifest for all release artifacts |

> [!NOTE]
> **macOS First-Launch Gatekeeper Notice**  
> Open-source builds are not Apple-notarized. If macOS blocks the first launch:
> - Open **System Settings → Privacy & Security** and click **Open Anyway**; or
> - Run in Terminal:
>   ```bash
>   xattr -dr com.apple.quarantine /Applications/anShot.app
>   ```

### Permissions

| Permission | Requirement | Purpose |
| :--- | :--- | :--- |
| **Screen Recording** | Required | Screenshots, standalone windows, scrolling capture, Recording Studio, and automation |
| **Microphone** | Optional | Voiceover recording during screen capture |
| **Camera** | Optional | Live floating camera PiP bubble during recording |
| **Accessibility** | Optional | UI element snapping, auto-scrolling capture, selection translate, and AX inspection |
| **Local Network** | Optional | Zero-setup LAN multi-device encrypted sync |

---

## ⌨️ Keyboard Shortcuts

### Global Shortcuts (Fresh Install Defaults)

| Shortcut | Action | Notes |
| :--- | :--- | :--- |
| `⌃ ⇧ A` | **Capture Area / Window** | Opens silent-freeze overlay; drag, snap, or press `Space` for standalone windows |
| `⌃ ⇧ S` | **Scrolling Capture** | Select scrollable area for manual or auto-scrolling stitch |
| `⌃ ⇧ O` | **Offline OCR** | Select region for in-place text selection and QR/barcode extraction |
| *Custom* | **Window / Record / Pins / Shelf / Translate** | Available from the menu bar panel or bindable in **Settings → Shortcuts** (`F1`–`F20` supported) |

### Overlay & Recording Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `Space` | Toggle Area / Standalone Window mode (before dragging); `Space + Drag` pans selection |
| `Mouse Wheel` / `⌘ A` | Cycle *Element → Window → Full Screen*; `⌘ A` selects the entire display |
| `Tab` / `⇧ Tab` | Cycle stacked windows beneath the cursor in standalone window mode |
| `⌥ + Click` | Temporarily toggle window drop shadow during standalone window capture |
| `C` / `⇧ C` | Copy `HEX` / `RGB` color under the loupe crosshair |
| `Enter` / `⌘ C` / `⌘ S` / `⌘ P` | Copy & finish / Save to file / Pin to screen |
| `⌘ Z` / `⇧ ⌘ Z` / `⌘ D` | Undo / Redo / Duplicate selected annotation |
| `` ` `` (Backtick) / `⌃ ⌥ C` | Toggle click-through during live annotation / Toggle camera presenter spotlight |
| `Esc` | Exit session (confirms before discarding active annotations) |

---

## 🛠️ Building from Source & Releases

anShot uses **XcodeGen + modular local Swift Packages** in a multi-platform repository, with [project.yml](project.yml) as the single source of truth for the macOS app:

```text
anShot/
├── App/                          # macOS app entry point, Info.plist, entitlements & icons
├── Packages/                     # Acyclic local Swift Packages
│   ├── AnShotCore/               # Pure core: geometry, annotation/ink renderer, stitcher, camera & history models
│   ├── AnShotCapture/            # Capture & media: ScreenCaptureKit, GPU studio renderer, vDSP audio, Vision OCR/translation
│   ├── AnShotUI/                 # UI layer: overlay, Recording Studio, top-edge Shelf, Image Studio, sync, 11-page Settings
│   └── AnShotAutomation/         # Automation: MCP stdio server, CLI, secure IPC proxy & AX inspector
├── mobile/android/               # Native Android sync app (Kotlin + Material 3)
├── sync-server/                  # Zero-dependency Go encrypted sync relay, pairing page & one-line installer
├── skills/anshot-screenshot/     # Companion Agent Skill specification
├── tools/                        # Local signing cert, release packager, CLI wrapper & skill installer
├── .github/workflows/            # Multi-platform CI gate, unified Release workflow & GHCR Docker publisher
└── project.yml                   # XcodeGen project definition (single source of truth)
```

### 1. macOS Prerequisites & Build
- **Requirements**: macOS 13.0+, Xcode 26+ (Swift 6.2+ toolchain)
- Install XcodeGen and create the local self-signed development certificate (keeps macOS TCC permissions stable across rebuilds):

```bash
brew install xcodegen
./tools/setup-dev-cert.sh
xcodegen generate
open anShot.xcodeproj
```

### 2. Run Automated Tests

```bash
# macOS Swift Package test suites
for pkg in AnShotCore AnShotCapture AnShotAutomation; do
  swift test --package-path "Packages/${pkg}"
done
swift test --package-path Packages/AnShotUI --no-parallel

# Go sync server tests
(cd sync-server && go test -v -race ./...)

# Android client unit tests
(cd mobile/android && ./gradlew testDebugUnitTest)
```

### 3. Local Packaging & Automated GitHub Releases
- **Local macOS DMG & ZIP build** (supports `--arch universal|arm64|x86_64` and `--signing identity|adhoc`):
  ```bash
  ./tools/make-release.sh
  ```
- **Automated Release Pipeline**:
  - Push a version tag (e.g., `git tag v1.1.0 && git push origin v1.1.0`) or manually trigger the **`Release`** workflow in GitHub Actions.
  - The pipeline builds and publishes macOS Universal `.dmg`/`.zip`, `anShot-Sync-Android.apk`, static Linux `amd64`/`arm64` sync-server binaries, GHCR multi-arch Docker images, and a unified `SHA256SUMS` manifest to GitHub Releases.
  - Optional certificate signing in CI is supported via repository secrets (`MACOS_CERT_P12_BASE64`, `MACOS_CERT_PASSWORD`, `MACOS_SIGN_IDENTITY`); when unset, CI automatically packages with verified Ad-hoc signing.

---

## 🤝 Contributing

Contributions via Issues and Pull Requests are welcome:

1. Fork the repository and create a branch: `git checkout -b feat/your-feature`
2. Ensure all affected test suites (Swift / Go / Kotlin) pass with zero compiler warnings
3. Commit using Conventional Commits and open a Pull Request

---

## 📄 License

Released under the **[MIT License](LICENSE)** (strictly MIT-compatible dependencies throughout). Free for personal and commercial use.
