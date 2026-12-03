<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="112" height="112" alt="anShot Icon" />
</p>

<h1 align="center">anShot</h1>

<p align="center">
  <strong>轻盈、原生、离线优先的 macOS 截图工具</strong>
</p>

<p align="center">
  精准截图与标注 · 原位 OCR 与翻译 · 滚动长截图 · 顺手集成录屏、暂存坞与多端同步
</p>

<p align="center">
  <strong>简体中文</strong> · <a href="README_EN.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/zzhang-AL/anShot/releases"><img src="https://img.shields.io/github/v/release/zzhang-AL/anShot?label=Release&color=007AFF" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B-007AFF?logo=apple&logoColor=white" alt="macOS 13.0+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml"><img src="https://github.com/zzhang-AL/anShot/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA44F" alt="MIT License"></a>
</p>

<p align="center">
  <a href="#核心体验">核心体验</a> ·
  <a href="#下载安装">下载安装</a> ·
  <a href="#常用快捷键">快捷键</a> ·
  <a href="#扩展生态">扩展生态</a> ·
  <a href="#源码构建">源码构建</a>
</p>

<br />

<p align="center">
  <img src="assets/demos/capture-annotate.gif" width="840" alt="anShot 精准截图、放大镜与标注演示" />
</p>

<p align="center">
  <sub>零延迟冻结屏幕，拖拽取景、像素取色、聚光灯、马赛克、手绘箭头、自增编号与像素标尺一步完成。</sub>
</p>

---

## 核心体验

**anShot** 基于 Swift 6 与 Apple 原生框架打造：无 Dock 图标、常驻菜单栏、空闲时自动释放窗口与缓存；OCR、翻译与图像处理默认 **100% 本地离线运行**。

### 1. 精准截图、现代标注与固定贴图

- **所见即所得取景**：瞬间冻结画面，滚轮逐级切换「控件 → 窗口 → 全屏」；按 `Space` 切换独立窗体模式，保留完整透明圆角，支持后台及被遮挡窗口直截。
- **像素放大镜与圆角导出**：框选时自带像素级取色镜（`C` / `⇧C` 复制 HEX / RGB），支持实时平滑圆角与 PNG / JPEG / HEIC / 无损 WebP 导出。
- **14 种可再编辑标注**：涵盖矩形、椭圆、箭头、弯曲箭头、有机手绘墨水、聚光灯、马赛克 / 高斯模糊、自增编号、荧光笔、测量标尺与放大镜，工具栏支持自由拖拽定制。
- **一键悬浮贴图**：按 `⌘P` 将截图或剪贴板图像置顶悬浮在任意窗口之上，支持滚轮缩放、透明度调节、鼠标穿透与原地再标注。

---

### 2. 离线 OCR 划词与原位翻译

<p align="center">
  <img src="assets/demos/ocr-translate.gif" width="840" alt="anShot 原位 OCR 划词与翻译演示" />
</p>

- **原图直接划词**：基于本机 Apple Vision 离线识别文字与二维码，拖拽即选即复制。
- **无痕原位翻译**：自动贴合原图底色将译文覆盖回原位置，按住「对比」随时透视原图；一键即可切入上下对照文本卡片。
- **离线优先，按需扩展**：默认全本地运行（Apple Vision + macOS 15+ 系统翻译），也可自配 OpenAI 兼容、Claude 或百度 OCR 等云端引擎。

---

### 3. 双向滚动长截图与拼图

<p align="center">
  <img src="assets/demos/scrollshot.gif" width="840" alt="anShot 滚动长截图与实时导航预览演示" />
</p>

- **手动 / 自动双向滚屏**：支持手动滚动或平滑自动翻页，触底自动收尾，自动过滤重复的吸顶 / 吸底栏，并可随时 `⌘Z` 分段撤销。
- **实时全览与高清局部**：侧边预览卡同步呈现长图全貌与清晰拼接细节，滚到哪看到哪。
- **轻量图片工作室**：顺手完成多图无缝拼长图或合并导出原生 PDF。

---

### 4. 顺手延伸：录屏演播室与顶边暂存坞

<p align="center">
  <img src="assets/demos/studio-shelf.gif" width="840" alt="anShot 录屏演播室与 MacBook 刘海暂存坞演示" />
</p>

- **轻量录屏与演播室**：区域、窗口或整屏一键直录 MP4 / GIF；开启演播室模式自动获得平滑跟镜缩放、高清矢量光标、点击波纹、画中画摄像头与人声降噪，也支持边录边标注。
- **MacBook 刘海暂存坞**：无缝贴合屏幕顶边与物理刘海，自动收纳近期截图、文本、链接与色值，点击卡片直接输入当前焦点，收起即释放缓存。

---

## 下载安装

前往 **[GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest)** 下载 **`anShot-<version>.dmg`**（Universal 双架构，同时支持 Apple Silicon 与 Intel），将 `anShot.app` 拖入「应用程序」即可。

> [!NOTE]
> 开源发行包未经 Apple 公证。首次打开若提示「无法打开」或「身份不明的开发者」，请在「**系统设置 → 隐私与安全性**」点击 **仍要打开**，或在终端执行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/anShot.app
> ```

**系统权限**：核心截图仅需 **屏幕录制**；麦克风、摄像头、辅助功能（控件吸附 / 自动滚屏 / 划词翻译）与本地网络（局域网同步）均为可选，按需开启即可。

---

## 常用快捷键

| 场景 | 快捷键 | 说明 |
| :--- | :--- | :--- |
| **全局** | `⌃ ⇧ A` | 区域 / 窗口截图 |
| **全局** | `⌃ ⇧ S` | 滚动长截图 |
| **全局** | `⌃ ⇧ O` | 离线 OCR 识别 |
| **取景** | `Space` / `滚轮` / `⌘ A` | 切换独立窗体 / 逐级吸附（控件→窗口→全屏） / 一键全屏 |
| **取景** | `Tab` / `⌥ + 单击` | 独立窗体模式下穿透叠放窗口 / 临时切换窗口阴影 |
| **取色** | `C` / `⇧ C` | 复制放大镜准星处 `HEX` / `RGB` 色值 |
| **完成** | `Enter` / `⌘ S` / `⌘ P` | 复制并完成 / 保存文件 / 固定贴图置顶 |
| **编辑** | `⌘ Z` / `⇧ ⌘ Z` / `Esc` | 撤销 / 重做 / 退出当前截图 |

<sub>录屏、贴图、暂存坞与翻译快捷键均可从状态栏面板直达，或在「设置 → 快捷键」自由绑定（支持 `F1`–`F20`）。</sub>

---

## 扩展生态

围绕高频截图工作流，anShot 还提供两项开箱即用的可选能力：

| 能力 | 简介 | 详细文档 |
| :--- | :--- | :--- |
| **多端端到端加密同步** | macOS、Android 客户端与 iPhone 快捷指令实时同步剪贴板与截图；支持局域网免部署直连、自部署服务与跨网无缝回退，全程 AES-256-GCM 本地加密 | [服务端部署](sync-server/README.md) · [Android 端](mobile/android/README.md) |
| **AI Agent 视觉接口** | 内置 7 个标准 **MCP** 工具、CLI 与 Agent Skill；直连常驻进程复用截图权限、零焦点抢占，并默认屏蔽密码管理器等隐私窗口 | [Agent Skill](skills/anshot-screenshot/SKILL.md) |

<details>
<summary>展开查看：多端同步一键部署 & MCP / CLI 配置</summary>

#### 多端同步客户端与自部署服务
- **Android / iPhone**：直接下载最新版 [`anShot-Sync-Android.apk`](https://github.com/zzhang-AL/anShot/releases/download/android-latest/anShot-Sync-Android.apk)（或前往 [GitHub Releases](https://github.com/zzhang-AL/anShot/releases) 查看各端独立发行版），或扫码导入 iPhone 快捷指令，同 Wi-Fi 下无需任何服务器即可直连。
- **公网 / 跨网自部署**（单二进制约 6 MB）：
  ```bash
  # 自动检测 Docker / Go 一键安装
  curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

  # 或绑定域名自动申请免费 HTTPS / WSS
  DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
  ```

#### 接入 MCP（Cursor / Claude Code / Windsurf）
可在「设置 → 通用」一键复制带令牌的完整配置，或手动写入：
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
内置工具：`list_displays`、`list_desktops`、`list_windows`、`capture_screenshot`、`ocr_screenshot`、`inspect_window_elements`、`record_screen`。

#### 命令行与 Agent Skill
```bash
# 安装配套 Skill 到 ~/.agents/skills/（自动链接 Claude / Codex）
./tools/install-skill.sh

# 命令行截图、OCR 与短录屏
ln -sfn "<path-to-anShot>/tools/anshot" ~/.local/bin/anshot
anshot capture --app "Safari" --out /tmp/safari.png
anshot ocr --app "Safari"
anshot record --app "Safari" --duration 4 --format gif --out /tmp/demo.gif
```

</details>

---

## 源码构建

需要 macOS 13.0+ 与 Xcode 26+（Swift 6.2+），工程配置唯一事实来源为 [project.yml](project.yml)。

<details>
<summary>展开查看：本地构建、自动化测试、打包与项目结构</summary>

```bash
# 1. 安装 XcodeGen 并生成本地开发签名证书（保持重编译后屏幕录制权限不失效）
brew install xcodegen
./tools/setup-dev-cert.sh
xcodegen generate
open anShot.xcodeproj

# 2. 运行全量单元测试
for pkg in AnShotCore AnShotCapture AnShotAutomation; do
  swift test --package-path "Packages/${pkg}"
done
swift test --package-path Packages/AnShotUI --no-parallel
(cd sync-server && go test -v -race ./...)
(cd mobile/android && ./gradlew testDebugUnitTest)

# 3. 本地构建 Universal DMG & ZIP
./tools/make-release.sh
```

```text
anShot/
├── App/                      # macOS 主应用入口、权限配置与图标
├── Packages/
│   ├── AnShotCore/           # 纯核心层：几何、标注渲染、长图拼接与历史模型
│   ├── AnShotCapture/        # 采集与媒体层：ScreenCaptureKit、演播室渲染、Vision OCR
│   ├── AnShotUI/             # 原生交互层：覆盖层、原位翻译、长图浮条、录屏与暂存坞
│   └── AnShotAutomation/     # 自动化层：MCP stdio 服务端、CLI 与跨进程安全代理
├── mobile/android/           # Android 原生多端同步客户端（Kotlin + Material 3）
├── sync-server/              # 纯 Go 多端加密同步中继与一键部署脚本
├── skills/anshot-screenshot/ # AI Agent 配套 Skill
└── tools/                    # 本地开发证书、CLI 包装与发布打包脚本
```

</details>

---

## 开源协议

基于 **[MIT License](LICENSE)** 开源，欢迎提交 Issue 与 Pull Request。
