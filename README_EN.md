<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="112" height="112" alt="anShot Icon" />
</p>

<h1 align="center">anShot</h1>

<p align="center">
  <strong>A fast, native, offline-first screenshot tool for macOS</strong>
</p>

<p align="center">
  Precision Capture & Annotation · In-Place OCR & Translation · Scrolling Capture · Plus Recording, Shelf & Sync
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

<p align="center">
  <a href="https://github.com/zzhang-AL/anShot/releases"><img src="https://img.shields.io/github/v/release/zzhang-AL/anShot?label=Release&color=007AFF" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?logo=apple&logoColor=white" alt="macOS 13.0+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml"><img src="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA44F" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="#ecosystem">Ecosystem</a> ·
  <a href="#development">Development</a>
</p>

<br />

<p align="center">
  <img src="assets/demos/capture-annotate.gif" width="840" alt="anShot precision capture, loupe, and annotation demo" />
</p>

<p align="center">
  <sub>Instant frozen capture with pixel loupe, spotlight, mosaic redaction, organic ink arrows, numbering, and pixel measurement.</sub>
</p>

---

## Features

Built natively with **Swift 6** and Apple frameworks, **anShot** lives quietly in the menu bar with zero Dock icon, releases windows and caches automatically when idle, and runs OCR, translation, and image processing **100% locally by default**. *(Note: the desktop UI is currently in Simplified Chinese.)*

### 1. Precision Capture, Annotation & Pinning

- **Instant Frozen Selection**: Freezes the screen without dimming flicker. Scroll the wheel to snap across *Element → Window → Full Screen*, or press `Space` to capture standalone windows with native transparent rounded corners—even when occluded.
- **Pixel Loupe & Clean Export**: Inspect pixels and copy `HEX` / `RGB` (`C` / `⇧C`) while dragging; export with live smooth rounded corners to PNG, JPEG, HEIC, or lossless WebP.
- **14 Re-Editable Tools**: Rectangle, ellipse, arrows, curved arrows, organic variable-width ink, spotlight, mosaic / blur redaction, auto-numbering, highlighter, pixel ruler, and magnifier—with a customizable toolbar.
- **Pin to Screen**: Press `⌘P` to float any capture above all windows with wheel zoom, opacity control, click-through, and in-place re-annotation.

---

### 2. Offline OCR & In-Place Translation

<p align="center">
  <img src="assets/demos/ocr-translate.gif" width="840" alt="anShot in-place OCR selection and translation demo" />
</p>

- **Select Text Right on the Image**: Powered by on-device Apple Vision to highlight, copy text, and scan QR codes directly over your screenshot.
- **Seamless In-Place Overlay**: Renders translated text back over the original layout with matched background colors. Hold **Compare** anytime to peek at the original image, or switch to a clean bilingual card.
- **Private by Default**: Uses on-device Apple Vision and Apple Translation (macOS 15+) out of the box, with optional OpenAI-compatible, Claude, and Baidu OCR providers.

---

### 3. Bidirectional Scrolling Capture & Stitching

<p align="center">
  <img src="assets/demos/scrollshot.gif" width="840" alt="anShot scrolling capture and live preview demo" />
</p>

- **Manual or Auto-Scroll**: Scroll freely in either direction or enable smooth auto-scroll with automatic bottom detection, sticky header/footer removal, and segment undo (`⌘Z`).
- **Live Navigator & Detail Preview**: Track the full stitched strip and crisp zoomed alignment side-by-side in real time.
- **Built-in Image Studio**: Stitch multiple screenshots into one long image or merge them into a native PDF.

---

### 4. Beyond Screenshots: Recording Studio & Top-Edge Shelf

<p align="center">
  <img src="assets/demos/studio-shelf.gif" width="840" alt="anShot Recording Studio and notch-integrated Shelf demo" />
</p>

- **Quick Recording & Studio Mode**: Record any region, window, or display directly to MP4 or GIF. Studio mode adds smooth cursor-following auto-zoom, crisp vector cursors, click ripples, floating camera PiP, voice denoising, and live on-screen annotation.
- **Notch-Integrated Top-Edge Shelf**: Anchored seamlessly to the MacBook notch to collect recent screenshots, snippets, links, and colors—click any card to paste directly into the focused input.

---

## Installation

Download **`anShot-<version>.dmg`** (Universal binary for Apple Silicon & Intel) from **[GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest)** and drag `anShot.app` into **Applications**.

> [!NOTE]
> Open-source builds are not Apple-notarized. If macOS blocks the first launch, click **Open Anyway** in **System Settings → Privacy & Security**, or run:
> ```bash
> xattr -dr com.apple.quarantine /Applications/anShot.app
> ```

**Permissions**: Only **Screen Recording** is required for core capture. Microphone, Camera, Accessibility (element snapping / auto-scroll / selection translate), and Local Network (LAN sync) are completely optional.

---

## Shortcuts

| Scope | Shortcut | Action |
| :--- | :--- | :--- |
| **Global** | `⌃ ⇧ A` | Capture Area / Window |
| **Global** | `⌃ ⇧ S` | Scrolling Capture |
| **Global** | `⌃ ⇧ O` | Offline OCR |
| **Capture** | `Space` / `Wheel` / `⌘ A` | Standalone Window / Snap (*Element → Window → Full Screen*) / Full Display |
| **Capture** | `Tab` / `⌥ + Click` | Cycle stacked windows / Temporarily toggle window drop shadow |
| **Color** | `C` / `⇧ C` | Copy `HEX` / `RGB` color under the loupe crosshair |
| **Output** | `Enter` / `⌘ S` / `⌘ P` | Copy & finish / Save to file / Pin to screen |
| **Edit** | `⌘ Z` / `⇧ ⌘ Z` / `Esc` | Undo / Redo / Cancel session |

<sub>Recording, Pin, Shelf, and Translation actions are accessible from the menu bar panel or customizable in **Settings → Shortcuts** (`F1`–`F20` supported).</sub>

---

## Ecosystem

Two optional companions extend anShot beyond everyday screenshots:

| Companion | Overview | Docs |
| :--- | :--- | :--- |
| **End-to-End Encrypted Sync** | Sync screenshots and clipboard across macOS, native Android, and iOS Shortcuts with zero-setup LAN direct mode, self-hosted relay, and automatic failover (AES-256-GCM) | [Sync Server](sync-server/README.md) · [Android App](mobile/android/README.md) |
| **AI Agent Vision (MCP · CLI)** | 7 built-in **MCP** tools, CLI wrapper, and Agent Skill that reuse `anShot.app`'s permission silently without focus stealing and block sensitive windows by default | [Agent Skill](skills/anshot-screenshot/SKILL.md) |

<details>
<summary>Expand: Self-Hosted Sync & MCP / CLI Setup</summary>

#### Multi-Device Sync Clients & Self-Hosting
- **Android / iOS**: Download the latest [`anShot-Sync-Android.apk`](https://github.com/zzhang-AL/anShot/releases/latest/download/anShot-Sync-Android.apk) (or browse all builds on [GitHub Releases](https://github.com/zzhang-AL/anShot/releases)), or scan the QR code to import the signed iOS Shortcut. Works directly over LAN with no server required.
- **Self-Hosted Relay** (~6 MB Go binary for cross-network / 5G sync):
  ```bash
  # One-line setup (auto-detects Docker / Go)
  curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

  # With a domain for automatic free HTTPS / WSS
  DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
  ```

#### MCP Server Setup (Cursor / Claude Code / Windsurf)
Copy the ready-to-use JSON (with optional token guard) from **Settings → General**, or configure manually:
```json
{
  "mcpServers": {
    "anshot": {
      "command": "/Applications/anShot.app/Contents/MacOS/anShot",
      "args": ["--mcp"]
    }
  }
}
```
Built-in tools: `list_displays`, `list_desktops`, `list_windows`, `capture_screenshot`, `ocr_screenshot`, `inspect_window_elements`, `record_screen`.

#### CLI & Agent Skill
```bash
# Install companion Skill to ~/.agents/skills/ (auto-links Claude / Codex)
./tools/install-skill.sh

# Capture, OCR, and bounded GIF recording from Terminal
ln -sfn "<path-to-anShot>/tools/anshot" ~/.local/bin/anshot
anshot capture --app "Safari" --out /tmp/safari.png
anshot ocr --app "Safari"
anshot record --app "Safari" --duration 4 --format gif --out /tmp/demo.gif
```

</details>

---

## Development

Requires macOS 13.0+ and Xcode 26+ (Swift 6.2+). [project.yml](project.yml) is the single source of truth for the macOS project.

<details>
<summary>Expand: Build, Tests, Packaging & Repository Layout</summary>

```bash
# 1. Install XcodeGen and create a local dev signing cert (keeps Screen Recording permission stable)
brew install xcodegen
./tools/setup-dev-cert.sh
xcodegen generate
open anShot.xcodeproj

# 2. Run test suites
for pkg in AnShotCore AnShotCapture AnShotAutomation; do
  swift test --package-path "Packages/${pkg}"
done
swift test --package-path Packages/AnShotUI --no-parallel
(cd sync-server && go test -v -race ./...)
(cd mobile/android && ./gradlew testDebugUnitTest)

# 3. Package Universal DMG & ZIP locally
./tools/make-release.sh
```

```text
anShot/
├── App/                      # macOS entry point, entitlements & app icon
├── Packages/
│   ├── AnShotCore/           # Core geometry, annotation/ink engine, stitcher, clipboard domain & LAN transfer engine
│   ├── AnShotCapture/        # ScreenCaptureKit, Recording Studio renderer, Vision OCR & audio DSP
│   ├── AnShotUI/             # Native AppKit UI: overlay, in-place OCR, scroll bar, studio & shelf
│   └── AnShotAutomation/     # MCP stdio server, CLI & secure IPC proxy
├── mobile/android/           # Native Android sync client (Kotlin + Material 3)
├── sync-server/              # Zero-dependency Go encrypted sync relay & installer
├── skills/anshot-screenshot/ # Companion AI Agent Skill
└── tools/                    # Local signing cert, CLI wrapper & release packager
```

</details>

---

## License

Released under the **[MIT License](LICENSE)**. Issues and Pull Requests are welcome.
