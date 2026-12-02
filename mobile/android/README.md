# anShot 同步 · Android 原生客户端

原生 Kotlin + Material 3 极轻量剪贴板多端同步软件（内存占用低、支持离线二维码扫描、`anshot-sync://pair` 扫码直达、常驻保活与后台剪贴板自动接管）。

## 安装与使用（3 步）

1. 将编译好的 `dist/anShot-Sync-Android.apk` 传到安卓手机直接安装；
2. 打开 Mac 上 anShot 的 **「设置 → 多端同步」** 并开启同步开关，用手机系统相机或 **anShot 同步** 内「扫码配对」扫描二维码，1 秒完成端到端加密配对（**不会打开网页**）；
3. **接管手机复制粘贴**：
   - **Mac 复制 → 手机直接粘贴**：App 后台常驻自动将 Mac 最新复制的文字/图片写入手机系统剪贴板，在微信/浏览器等任意应用直接长按粘贴即可；
   - **手机复制 → Mac 直接 ⌘V 粘贴**：点击 App 内提示开启 **「anShot 剪贴板自动同步」无障碍服务**（不读取界面隐私），在任意应用点「复制」即自动同步至 Mac 剪贴板；也可使用通知栏「同步当前剪贴板」按钮、控制中心快捷磁贴或系统「分享」发送。

## 本地自行编译

```bash
cd mobile/android
./gradlew assembleDebug
# 产物：mobile/android/app/build/outputs/apk/debug/app-debug.apk
```
