# anShot 同步 · Android 原生客户端

原生 Kotlin + Material 3 极轻量剪贴板多端同步软件（内存占用低、支持离线二维码扫描、`anshot-sync://pair` 扫码直达、`specialUse` 常驻保活、四级后台剪贴板捕获与离线待发队列）。

## 安装与使用（3 步）

1. 将编译好的 Release APK（`mobile/android/app/build/outputs/apk/release/app-release.apk`）传到安卓手机直接安装；
2. 打开 Mac 上 anShot 的 **「设置 → 多端同步」** 并开启同步开关，用手机系统相机或 **anShot 同步** 内「扫码配对」扫描二维码，1 秒完成端到端加密配对（**不会打开网页**）；
3. **后台常驻与双向接管剪贴板**：
   - 在 App 顶部体检条或 **「设置 → 后台与通知」** 一键完成：保持「常驻保活通知」开启、放行「忽略电池优化」、开启「复制后自动同步（无障碍）」、按需开启「悬浮窗焦点增强」（Android 12–16 强烈推荐）与厂商自启动/多任务加锁；
   - **极客免打扰保活（可选，借鉴 GKD）**：电脑通过 ADB 或 Shizuku 执行一次以下命令，即可永久获得「无障碍被杀自动重启自愈」与「零浮窗原生后台读剪贴板」：
     ```bash
     adb shell pm grant com.anshot.sync android.permission.WRITE_SECURE_SETTINGS && adb shell appops set com.anshot.sync READ_CLIPBOARD_IN_BACKGROUND allow
     ```
   - **Mac 复制 → 手机直接粘贴**：App 后台常驻自动将 Mac 最新复制的文字/图片写入手机系统剪贴板，在任意应用直接长按粘贴即可；
   - **手机复制 → Mac 直接 ⌘V 粘贴**：在任意应用复制后通过四级捕获引擎自动加密同步（瞬断自动入离线待发队列，连网秒补发）；也可使用通知栏「同步当前剪贴板」、控制中心快捷磁贴或系统「分享」发送。

## 本地自行编译

```bash
cd mobile/android
./gradlew assembleDebug
# 产物：mobile/android/app/build/outputs/apk/debug/app-debug.apk
```
