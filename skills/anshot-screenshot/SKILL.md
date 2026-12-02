---
name: anshot-screenshot
description: "用 anShot 获取 macOS 屏幕/后台窗口截图、离线 OCR、AX 控件树与短录屏（GIF/MP4）。需要查看实际 UI 渲染、定位控件坐标、读取界面文字或验收动画时使用。复用 anShot.app 自身权限，无需给终端授权。"
---

# anShot macOS 视觉与探测工具

优先调用 MCP 工具（`anshot__*`）；无 MCP 时回退 CLI `anshot`（`~/.local/bin/anshot` 或 `<repo>/tools/anshot`）。常驻 `anShot.app` 运行时走私有 Socket 无感直连，不抢焦点。

## 一、工具选用策略

| 需求 | 首选工具 | 说明 |
|---|---|---|
| 仅提取窗口/图片文字 | `ocr_screenshot` | 直接返回纯文本与逐行坐标框 |
| 查找按钮/输入框坐标或状态 | `inspect_window_elements` | 直接返回 AX 控件树与逻辑点 `frame` |
| 检查 UI 视觉/布局/渲染 | `capture_screenshot` | 默认 `max_size=1568`；>3.5MiB 自动转 JPEG |
| 验收动画/过渡交互 | `record_screen` | 有界 1–15s 录制，输出 GIF/MP4 路径 |

## 二、取景与硬约束

1. **优先窗口取景**：`window_id`（`list_windows`）或 `app`（应用名，默认选当前屏最大窗口）——**窗口被遮挡也能完整截到**，比按坐标更准且保护隐私。
2. **严禁抢焦点 / 擅自切桌面**：截图前勿调用 `activate`、`AXRaise` 等置前操作；切其他桌面必须先征得用户同意后再传 `space_id` + `allow_switch: true`。
3. **坐标系**：`region` 是**显示器内逻辑点 `[x,y,w,h]`（左上原点）**，不是像素/全局坐标；先 `list_displays` 校验 `logicalSize`。
4. **常用输出选项**：
   - 仅保存文件不回传图像：`include_image: false` + `save_path`
   - 像素级测量/精细核验：`max_size: 0`（可选 `format: "png"`）
   - 辅助定位点击坐标：`coordinate_grid: true`
   - 仅传已知参数，未知字段或 `window_id/app` 与 `display_id/region/space_id` 混用会被拒绝。

## 三、MCP 速查（7 工具）

- `list_displays` / `list_desktops` / `list_windows`：只读枚举（`title` 可空，按 `appName` + `frame` 识别）
- `capture_screenshot`：截图（`window_id` | `app` | `display_id`+`region`；可选 `max_size`/`format`/`quality`/`coordinate_grid`/`save_path`/`include_image`）
- `ocr_screenshot`：离线 OCR（`image_path` | 截屏取景；可选 `languages`）
- `inspect_window_elements`：AX 控件树（`window_id` | `app` | `pid`；`max_depth` 默 4，`max_elements` 默 200）
- `record_screen`：录屏（取景 + `duration` 1–15s 默 3、`format` `gif`|`mp4`、`fps`、`max_size`、`save_path`）

## 四、CLI 回退（无 MCP 时）

```bash
anshot list-windows                                       # 查窗口 ID 与应用名
anshot capture --app Safari --out /tmp/s.png              # 截应用（读 stdout.capture.savedPath）
anshot capture --region 0,0,800,600 --out /tmp/r.png      # 截屏内逻辑点区域
anshot ocr --app Safari                                   # 离线 OCR（也支持 --image /path.png）
anshot elements --app Safari                              # 导出 AX 控件树 JSON
anshot record --app Safari --duration 3 --out /tmp/a.gif  # 录制短 GIF/MP4
```

- stdout 始终为 JSON（含 `ok`）；文件同名自动追加 `-2`/`-3` 不覆盖，以 `savedPath` 为准。
- MCP 配置：`{"mcpServers":{"anshot":{"command":"<anshot path 输出>","args":["--mcp"]}}}`。

## 五、高频排障

- **缺屏幕录制权限**：授权对象是 **anShot.app 本身**（系统设置 → 隐私与安全性 → 屏幕录制），勿给终端授权；勿加 `--direct`。
- **找不到应用窗口**：按报错里列出的可用应用名重试，或先 `list_windows` 取 `window_id`。
- **区域不对/越界**：核对 `region` 用的是显示器内逻辑点（非像素、非全局坐标）。
- **其他桌面黑屏/空内容**：需用户同意切桌面后传 `space_id` + `allow_switch: true`。
