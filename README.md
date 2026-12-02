<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="128" height="128" alt="anShot Icon" />
</p>

<h1 align="center">anShot</h1>

<p align="center">
  <strong>集精准截图、滚动长截图、录屏演播室、顶边灵动暂存坞、多端加密同步与 AI 自动化于一体的 macOS 原生效率套件</strong>
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="README_EN.md">English</a>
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
  <a href="#-核心亮点">核心亮点</a> ·
  <a href="#-功能全景">功能全景</a> ·
  <a href="#-多端端到端加密同步">多端同步</a> ·
  <a href="#-ai-智能体协同mcp--cli--skill">MCP & CLI</a> ·
  <a href="#-下载与安装">下载安装</a> ·
  <a href="#-快捷键速查">快捷键</a> ·
  <a href="#-源码构建与发布">源码构建</a>
</p>

---

## 💡 核心亮点

**anShot** 深度基于 **Swift 6** 与 macOS 系统原生框架（AppKit、ScreenCaptureKit、Metal CoreImage、Accelerate vDSP、Apple Vision、Apple Translation、Network.framework）构建，无 Dock 图标、常驻轻盈、空闲期严守「零窗口」自动休眠毛玻璃与回收缓存。

- **全链路截图与标注工作台**：静默冻结取景、滚轮逐级吸附、独立窗体透明圆角、Apple $G^2$ 连续曲率选区导出、14 种可再编辑标注工具（含单笔变宽压感有机手绘与光学渐弱聚光灯）、自研双向滚动长截图与轻量图片工作室（拼图 / 合并 PDF）。
- **GPU 实时合成录屏演播室**：三段式悬浮液态玻璃录制准备浮岛、60fps + 60Hz 光标/点击/按键遥测、零相位高斯去抖与自动跟镜缩放、实时悬浮摄像头画中画气泡、Accelerate vDSP 频谱降噪与广播级响度均衡，以及边录边标注与全屏演示白板。
- **MacBook 刘海融合灵动暂存坞**：贴合屏幕顶边与物理刘海的 120Hz ProMotion 实时几何生长暂存坞，支持悬停防误触、三套原生视觉主题、剪贴板隐私黑名单、点击直输焦点输入框与收起自动释放内存。
- **跨设备端到端加密实时同步**：支持 macOS、Android 原生客户端与 iPhone 快捷指令，提供**局域网直连（免部署）**、**自部署服务器**、**局域网优先 + 自部署兜底**与**局域网优先 + Tailscale 兜底**四种模式，全程 HKDF-SHA256 + AES-256-GCM 端到端加密。
- **为 AI Agent 原生设计的视觉能力**：内置官方规范的 **MCP** stdio 服务端、CLI 与配套 Agent Skill。常驻进程提供 `0600` 私有 Unix Socket 后台代理，自动复用 `anShot.app` 已授屏幕录制权限——零焦点抢占、免重复授权，并受**四层纵深安全防线**保护。
- **本地离线优先，隐私完全可控**：OCR、系统翻译、滚动配准、音频降噪默认 **100% 本地离线运行**；可按需接入 OpenAI 兼容、Claude、百度 PP-OCRv6 等云端引擎，外发状态清晰可察。

---

## ✨ 功能全景

### 📸 1. 精准截图、独立窗体与现代标注
- **零抖动静默冻结**：呼出即保持屏幕原亮度冻结，首帧呈现像素放大镜与色值 HUD（`C` 复制 HEX，`⇧C` 复制 RGB），支持滚轮在「控件 → 窗口 → 全屏」间逐级切换，按 `⌘A` 一键全屏。
- **所见即所得独立窗体**：覆盖层按 `Space` 切换独立窗体模式，支持 `Tab` / `⇧Tab` 穿透叠放窗口与 `⌥ + 单击` 临时切换柔和阴影；完整保留窗口透明圆角，支持后台及被遮挡窗口直截。
- **实时连续曲率圆角选区**：选区与导出支持 Apple $G^2$ 连续曲率实时圆角（含透明圆角贴图与多路同源渲染），无硬边锯齿。
- **14 种专业可再编辑标注**：涵盖矩形、椭圆、直线、箭头、弯曲箭头、自由画笔、文字、框选/涂抹打码（马赛克 / 3-Pass 高斯模糊 / 纯色遮盖）、双遮罩光学渐弱聚光灯、自增编号、自适应圆角荧光笔、工程 T 形测量标尺与光学放大镜；内置**单笔变宽压感墨水有机手绘引擎**与 45° 斜线排线填充，支持**可视化拖拽定制工具栏**与无限撤销/重做。

### 🎬 2. 录屏演播室、快速直录与演示增强
- **三段分离式悬浮准备浮岛**：告别传统复选框，采用 5 宫格图标直控（麦克风 / 系统内录 / 摄像头实时预览 / 鼠标点击波纹 / 快捷键字幕）与顶部参数气泡，一键直达 **录制 GIF / 录制视频 / 演播室模式录制**。
- **实时悬浮摄像头画中画气泡**：准备到录制全程共享同一 `AVCaptureSession`（零闪断、关闭即熄灭绿灯），支持圆形/圆角矩形、拖拽磁吸画布四角、滚轮无级缩放、光标靠近自动避让及 `⌃⌥C` 主讲居中聚焦模式。
- **全 GPU Metal CoreImage 录屏演播室**：
  - **物理运镜与光标美化**：60Hz 遥测驱动零相位对称高斯去抖、死区云台防抖与点击聚类自动跟镜缩放（支持手动点击舞台锁定缩放定点），叠加矢量高清光标、五层光学点击涟漪与多键帽液态玻璃快捷键字幕（自动过滤日常打字噪声并屏蔽密码框）。
  - **画布美学与多轨粗剪**：内置 8 套柔光渐变壁纸与自定义/桌面壁纸模糊、5 种画幅比例（原始 / 16:9 / 9:16 竖屏 / 1:1 / 4:3）、多轨缩略图时间轴（首尾裁剪、中间删段、局部倍速、缩放段与主讲聚焦拖拽编辑）。
  - **广播级人声处理链**：基于 Apple Accelerate vDSP 512 点 STFT 维纳频谱降噪与全片预扫恒定响度均衡（实时预览与离线导出 100% 同源，双轨录屏精准仅净化麦克风轨，完整保护系统音乐音效）。
  - **硬件高速导出与工程库**：支持 H.264 / HEVC / 流式 GIF / 纯 Swift 动画 WebP 与 APNG 导出，集中化工程库支持随时重开二次编辑或拖入本地视频包装。
- **边录边标注与全屏演示白板**：录制中直接叠加标注与 60fps 渐隐光晕激光笔，按反引号 `` ` `` 瞬间切换鼠标穿透，内置 4 背景全屏演示白板。

### 📜 3. 滚动长截图、原位 OCR 翻译与图片工作室
- **自研双向滚动长截图**：采用多特征加权配准与竞争假设分离度算法，支持手动双向滚动与平滑自动翻页（人工滚动自动让权、触底自动收尾）；自动净化吸顶/吸底导航栏与固定侧栏，支持分段撤销（`⌘Z`）。
- **原位 OCR 划词与译文覆盖**：基于 Apple Vision 原生离线识别（超长图自动分块 + 二维码/条码扫描），支持直接在原截图上拖拽划词复制；翻译模式从原图环带采样底色并将译文直接绘制回原位置（按住即时对比原图），同时支持全局划词翻译与多引擎扩展：

| 能力 | 默认本机离线引擎（零外发） | 可选云端引擎（自配 API Key / Endpoint） |
| :--- | :--- | :--- |
| **文字识别 (OCR)** | Apple Vision（逐行精确坐标） | OpenAI 兼容多模态、Anthropic Claude、百度 PP-OCRv6 |
| **文本翻译** | Apple 系统翻译（macOS 15.0+） | OpenAI 兼容、Anthropic Claude（低版本 macOS 同样可用） |

- **轻量图片工作室**：独立预览舞台与素材条带，零学习成本完成多图拼接长图与多张截图原生合并导出 PDF。

### 🧲 4. 顶边灵动暂存坞、固定贴图与统一设置
- **MacBook 物理刘海融合暂存坞**：自动探测物理刘海几何，120Hz ProMotion 实时几何形变引擎实现零畸变生长与收回；支持悬停防误触与修饰键（`⌥`/`⌘`/`⌃`/`⇧`）按需唤醒；提供 **液态玻璃 / 暖意亚麻 / 黑曜石** 三套主题、轻剪贴板历史隐私黑名单、点击卡片直接粘贴至焦点输入框、自定义分组/置顶/收藏与 15 秒收起自动释放缓存。
- **固定截图（Pin）与统一历史**：截图、OCR 结果与剪贴板图像一键悬浮置顶，支持原地再标注、滚轮缩放、透明度调节、鼠标穿透与统一检索收藏历史库。
- **高保真导出与 11 分类现代设置**：支持 PNG / JPEG / HEIC / 纯 Swift 无损 WebP 导出（保留 Retina 原生 DPI），可选 MIT 许可 `oxipng` 后台无损精压；状态栏提供紧贴顶沿的液态玻璃双列快捷面板，设置窗覆盖 **通用 / 通知 / 截图与标注 / 快捷键 / 保存与导出 / 固定截图 / 暂存坞 / 多端同步 / 文字识别 / 翻译 / 关于** 11 大高内聚分类并支持跨页实时搜索。

---

## 🔄 多端端到端加密同步

anShot 内置完整的跨设备暂存坞与剪贴板实时同步体系，支持 **macOS + Android 原生客户端 + iPhone 快捷指令**，所有数据在本地通过同步口令派生密钥（HKDF-SHA256 + AES-256-GCM），口令与密钥绝不上传服务器。

### 四种灵活连接模式

| 模式 | 适用场景 | 核心特点 |
| :--- | :--- | :--- |
| **局域网直连（免部署）** | Mac 与手机在同一 Wi-Fi | Mac 内置轻量原生中继，零服务器、扫码 1 秒直连，关闭开关即零端口零占用 |
| **自部署服务器** | 跨网 / 5G / 多地办公 | 纯 Go 单二进制（~6 MB，空闲内存 ~12 MB），支持域名自动 HTTPS/WSS 与访问密钥防蹭用 |
| **局域网优先 + 自部署兜底** | 日常室内外无缝切换 | 双活桥接：同 Wi-Fi 自动走局域网毫秒直连，外出切 5G 自动无缝切至自部署不断连 |
| **局域网优先 + Tailscale 兜底** | 私有虚拟内网组网 | 自动探测 Tailscale 网卡或自定义 MagicDNS，在家走局域网、在外走 Tailscale 加密穿透 |

### 多端接入与一键部署
- **Android 原生客户端**（Kotlin + Material 3）：前往 [GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest) 下载 `anShot-Sync-Android.apk` 安装，扫码即配；支持后台常驻、无障碍服务自动接管复制粘贴、控制中心磁贴与系统分享直传（详见 [mobile/android/README.md](mobile/android/README.md)）。
- **iPhone / iPad**：扫码配对页 `/pair` 提供苹果官方签名原生「快捷指令」一键导入，支持智能区分图片、网页 URL 与纯文本的双向同步。
- **Linux VPS / NAS 一行部署自部署服务端**（详细参数见 [sync-server/README.md](sync-server/README.md)）：

```bash
# 最简部署（自动检测 Docker/Go、安装并输出访问密钥）
curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

# 绑定域名自动申请免费 HTTPS / WSS 证书（公网推荐）
DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash

# 或单行 Docker 启动（多架构 amd64 / arm64）
docker run -d --name anshot-sync-server --restart unless-stopped \
  -p 8787:8787 -v anshot-sync-data:/data \
  ghcr.io/zzhang-al/anshot-sync-server:latest
```

---

## 🤖 AI 智能体协同：MCP · CLI · Skill

让 AI 编程助手真正「看见」你的 macOS 界面，精准诊断布局与交互问题。

### 后台无感私有 Socket 代理 & 四层安全防线
常驻运行中的 `anShot.app` 内置私有 `0600` Unix Domain Socket 代理，MCP 与 CLI 自动直连常驻进程复用屏幕录制授权——不拉起新窗口、不抢占焦点、无需给 Cursor / Claude Code / Terminal 单独授权（未运行时自动无缝降级为后台临时子实例）：
1. **内核级同签名校验**：通过 `LOCAL_PEERTOKEN`（`audit_token_t`）与 `Security` 框架强制校验连接方必须为同签名 `anShot.app` 二进制。
2. **总开关 + 常量时间令牌校验（`ANSHOT_MCP_TOKEN`）**：在「设置 → 通用 → MCP 与自动化安全」一键启停、开启 256-bit 访问令牌保护并一键复制 MCP 配置。
3. **IPC 路径沙箱**：中转文件严格限制在用户 `0700` 私有临时目录内，禁止路径穿越、软链与覆写（`O_NOFOLLOW`）。
4. **敏感隐私窗口自动屏蔽**：默认拦截密码管理器、钥匙串、系统设置等隐私窗口的自动化截图、AX 探测与录屏，全屏自动化捕获在底层硬件剔除敏感窗口。

### 1. 命令行接口（CLI）

```bash
mkdir -p ~/.local/bin
ln -sfn "<path-to-anShot>/tools/anshot" ~/.local/bin/anshot

# 枚举显示器、桌面空间与窗口
anshot list-displays
anshot list-desktops
anshot list-windows

# 截取应用 / 窗口 / 区域 / 全屏（支持被遮挡窗口与坐标网格）
anshot capture --app "Safari" --out /tmp/safari.png
anshot capture --window 1234 --coordinate-grid --out /tmp/window.png
anshot capture --region 0,0,800,600 --format jpeg --quality 82 --out /tmp/region.jpg

# 离线 OCR、AX 控件树探测与有界录屏（1...15 秒）
anshot ocr --app "Safari"
anshot elements --app "Safari" --max-depth 4
anshot record --app "Safari" --duration 4 --format gif --out /tmp/demo.gif
```

### 2. 接入 MCP（Cursor / Claude Code / Claude Desktop / Windsurf）

在「设置 → 通用」可直接一键复制带令牌的配置，或按如下格式写入客户端 MCP 配置文件：

```json
{
  "mcpServers": {
    "anshot": {
      "command": "/Applications/anShot.app/Contents/MacOS/anShot",
      "args": ["--mcp"],
      "env": {
        "ANSHOT_MCP_TOKEN": "可选：开启令牌保护后粘贴此处"
      }
    }
  }
}
```

#### 内置 7 个标准 MCP 工具

| 工具名 | 能力说明 |
| :--- | :--- |
| `list_displays` | 列出全部显示器的 ID、逻辑尺寸、物理分辨率、缩放系数与全局原点 |
| `list_desktops` | 列出各显示器的桌面与全屏空间 ID 及当前活动状态 |
| `list_windows` | 按在屏优先、面积降序枚举跨空间窗口信息（ID、应用名、标题、矩形与所属空间） |
| `capture_screenshot` | 截取窗口/应用/区域/整屏，支持 `format`、`quality`、`coordinate_grid` 与 `include_image: false` 静默落盘 |
| `ocr_screenshot` | 离线识别屏幕目标或本地图片，返回全文与逐行精确像素包围盒 |
| `inspect_window_elements` | 探测目标窗口或应用的辅助功能（AX）控件层级、角色、标题与逻辑坐标 |
| `record_screen` | 有界时长（`1...15` 秒）录制屏幕/区域/窗口为 GIF 或 MP4 |

### 3. 安装配套 Agent Skill

```bash
./tools/install-skill.sh
```

脚本会将 [skills/anshot-screenshot/SKILL.md](skills/anshot-screenshot/SKILL.md) 安装至 `~/.agents/skills/`，并自动同步链接至本机已存在的 Claude / Codex Skill 目录。

---

## 🚀 下载与安装

前往 **[GitHub Releases](https://github.com/zzhang-AL/anShot/releases/latest)** 下载对应平台发行包：

| 平台 / 组件 | Release 资产名 | 说明 |
| :--- | :--- | :--- |
| **macOS（推荐）** | `anShot-<version>.dmg` | Universal 双架构（Apple Silicon & Intel），拖入 `Applications` 即可 |
| **macOS（归档）** | `anShot-<version>.zip` | 保留完整签名与资源叉的 `ditto` 归档，供脚本或自动更新使用 |
| **Android 同步端** | `anShot-Sync-Android.apk` | 原生 Kotlin + Material 3 同步客户端，扫码直配 |
| **Linux 同步服务端** | `anshot-sync-server-linux-amd64` / `arm64` | 零依赖静态单二进制（另同步发布 GHCR 多架构 Docker 镜像） |
| **校验文件** | `SHA256SUMS` | 全部发布资产的 SHA-256 校验和清单 |

> [!NOTE]
> **macOS 首次启动放行说明**  
> 开源发行包未经过 Apple 公证，首次打开如遇系统提示「身份不明的开发者」或「无法打开」，请任选以下方式放行：
> - 打开「**系统设置 → 隐私与安全性**」，在页面底部点击 **「仍要打开」**；
> - 或在终端执行：
>   ```bash
>   xattr -dr com.apple.quarantine /Applications/anShot.app
>   ```

### 系统权限说明

| 权限 | 级别 | 用途 |
| :--- | :--- | :--- |
| **屏幕录制** | 必需 | 截图、独立窗体捕获、滚动长截图、录屏演播室与 AI 自动化截图 |
| **麦克风** | 可选 | 仅录屏开启麦克风旁白收音时使用 |
| **摄像头** | 可选 | 仅录屏开启悬浮摄像头画中画气泡时使用 |
| **辅助功能** | 可选 | UI 控件智能吸附、长截图自动翻页、全局划词翻译与 AX 控件树探测 |
| **本地网络** | 可选 | 仅开启局域网免部署多端加密同步时用于发现与直连同网设备 |

---

## ⌨️ 快捷键速查

### 全局快捷键（新装默认）

| 快捷键 | 功能 | 说明 |
| :--- | :--- | :--- |
| `⌃ ⇧ A` | **区域 / 窗口截图** | 呼出静默冻结覆盖层，拖拽框选、吸附目标或按 `Space` 切独立窗体 |
| `⌃ ⇧ S` | **滚动长截图** | 框选滚动区域后手动滚动或开启自动翻页连续拼接 |
| `⌃ ⇧ O` | **离线 OCR 识别** | 框选区域提取文字与二维码，在原位/浮窗中划词复制 |
| *按需绑定* | **独立窗体 / 录屏 / 固定贴图 / 暂存坞 / 框选翻译 / 划词翻译** | 可从状态栏快捷面板直达，或在「设置 → 快捷键」自定义（支持 `F1`–`F20` 单键） |

### 覆盖层与录制高频快捷键

| 快捷键 | 动作 |
| :--- | :--- |
| `Space` | 未框选时切换区域/独立窗体模式；`Space + 拖拽` 平移选区 |
| `鼠标滚轮` / `⌘ A` | 待选态逐级切换「控件 → 窗口 → 全屏」；`⌘ A` 一键全屏 |
| `Tab` / `⇧ Tab` | 独立窗体模式下穿透光标下叠放窗口 |
| `⌥ + 单击` | 独立窗体捕获时临时切换有/无柔和阴影 |
| `C` / `⇧ C` | 复制放大镜准星处像素的 `HEX` / `RGB` 色值 |
| `Enter` / `⌘ C` / `⌘ S` / `⌘ P` | 复制结束 / 保存到文件 / 固定贴图置顶 |
| `⌘ Z` / `⇧ ⌘ Z` / `⌘ D` | 撤销 / 重做 / 复制当前选中标注 |
| `` ` ``（反引号） / `⌃ ⌥ C` | 边录边标注中切换鼠标穿透 / 录屏中切换摄像头主讲聚焦 |
| `Esc` | 退出当前会话（已有标注时默认防误关确认） |

---

## 🛠️ 源码构建与发布

项目采用 **XcodeGen + 模块化本地 SPM + 跨端单仓**架构，[project.yml](project.yml) 是 macOS 工程结构的唯一事实来源：

```text
anShot/
├── App/                          # macOS 主应用入口、Info.plist、权限配置与图标资产
├── Packages/                     # 四大无循环依赖本地 Swift Package
│   ├── AnShotCore/               # 纯核心层：几何、标注与手绘渲染、长截图配准、运镜模型、历史契约
│   ├── AnShotCapture/            # 采集与编解码层：ScreenCaptureKit、GPU 录屏渲染、vDSP 音频、Vision OCR/翻译
│   ├── AnShotUI/                 # 交互界面层：覆盖层、录屏演播室、灵动暂存坞、图片工作室、多端同步、11 分类设置
│   └── AnShotAutomation/         # 自动化接口层：MCP stdio 服务端、CLI 解析、跨进程安全代理与 AX 探测
├── mobile/android/               # Android 原生多端同步客户端（Kotlin + Material 3）
├── sync-server/                  # 纯 Go 零依赖多端加密同步服务端、配对引导页与一键部署脚本
├── skills/anshot-screenshot/     # 面向 AI Agent 的配套 Skill 规范
├── tools/                        # 本地证书签名、发布打包、CLI 包装与 Skill 安装脚本
├── .github/workflows/            # 三端 CI 测试门禁、全平台 Release 自动发版与 GHCR 镜像流水线
└── project.yml                   # XcodeGen 工程配置（唯一事实来源）
```

### 1. macOS 环境准备与运行
- **系统与工具链**：macOS 13.0+，Xcode 26+（Swift 6.2+ 工具链）
- 安装 XcodeGen 并生成本机开发签名证书（避免每次重编译导致屏幕录制授权重置）：

```bash
brew install xcodegen
./tools/setup-dev-cert.sh
xcodegen generate
open anShot.xcodeproj
```

### 2. 运行全量自动化测试

```bash
# macOS 四大 Swift 包单元测试
for pkg in AnShotCore AnShotCapture AnShotAutomation; do
  swift test --package-path "Packages/${pkg}"
done
swift test --package-path Packages/AnShotUI --no-parallel

# 多端同步服务端 Go 测试
(cd sync-server && go test -v -race ./...)

# Android 客户端单元测试
(cd mobile/android && ./gradlew testDebugUnitTest)
```

### 3. 本地打包与 CI 自动发布
- **本地打包 macOS DMG & ZIP**（支持 `--arch universal|arm64|x86_64` 与 `--signing identity|adhoc`）：
  ```bash
  ./tools/make-release.sh
  ```
- **GitHub Actions 自动发布 Release**：
  - 推送版本标签（例如 `git tag v1.1.0 && git push origin v1.1.0`），或在 GitHub Actions 页面手动触发 **`Release`** 工作流；
  - 流水线将自动并行构建 macOS Universal DMG/ZIP、Android Release APK、Linux amd64/arm64 同步服务端二进制与 GHCR 多架构镜像，并生成统一 `SHA256SUMS` 发布至 GitHub Releases；
  - 如需在 CI 中使用固定签名证书（支持应用内自动更新签名同源校验），可在仓库 `Settings → Secrets` 配置 `MACOS_CERT_P12_BASE64`、`MACOS_CERT_PASSWORD` 与 `MACOS_SIGN_IDENTITY`（未配置时自动采用 Ad-hoc 签名打包）。

---

## 🤝 参与贡献

欢迎通过 Issue 或 Pull Request 一起完善 anShot：

1. Fork 本仓库并创建功能分支：`git checkout -b feat/your-feature`
2. 完成改动并确保相关端（Swift / Go / Kotlin）的单元测试全部通过且零编译告警
3. 遵循 Conventional Commits 规范提交代码并发起 Pull Request

---

## 📄 开源协议

本项目基于 **[MIT License](LICENSE)** 开源，全仓严格遵守 MIT 许可证兼容性，可自由使用、修改与分发。
