# anShot 多端同步服务端（一行命令傻瓜部署）

单二进制（~6 MB）、零外部依赖、极低内存占用（空闲 ~12 MB）的自部署剪贴板 / 暂存坞实时同步中继，内置 Android 与 iOS 移动端 PWA，全程端到端加密（HKDF-SHA256 + AES-256-GCM）。

> **提示**：如果 Mac 与手机在同一 Wi-Fi 下，**完全不需要部署任何服务器**！直接在 anShot「设置 → 多端同步」选择 **「局域网直连（免部署）」** 并打开开关，手机扫码 1 秒即可使用。

## 方式一：一行命令傻瓜部署（推荐，无需上传任何文件）

登录你的 Linux 服务器 / VPS / NAS，复制下面任意一行命令粘贴回车即可全自动完成安装、开机自启与健康自检：

### 1. 最简 IP + 端口模式（30 秒搞定）

```bash
curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
```

### 2. 绑定域名自动免费 HTTPS + WSS（公网推荐）

只需把 `sync.example.com` 换成你的域名，自动配置 Caddy 免费申请和续期 SSL 证书：

```bash
DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
```

### 3. 开启防蹭用访问密钥 / 自定义端口

```bash
PORT=8787 ACCESS_KEY=你的密钥 curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
```

## 方式二：单行 Docker 启动（5 秒零编译）

```bash
docker run -d --name anshot-sync-server --restart unless-stopped \
  -p 8787:8787 -v anshot-sync-data:/data \
  ghcr.io/zzhang-al/anshot-sync-server:latest
```

## 常用维护命令

```bash
# 查看运行状态与健康检查
bash ~/anshot-sync/install.sh --status

# 一键更新到最新版
bash ~/anshot-sync/install.sh --update

# 停止并卸载（默认保留数据目录）
bash ~/anshot-sync/install.sh --uninstall
```

## 环境变量说明

| 变量 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `ANSHOT_SYNC_ADDR` | `:8787` | 监听地址 |
| `ANSHOT_SYNC_DATA` | `./data` | 持久化数据目录 |
| `ANSHOT_SYNC_MAX_ITEMS` | `300` | 单房间最多保留的同步记录条数 |
| `ANSHOT_SYNC_MAX_BLOB_MB` | `15` | 单张加密图片 Blob 上限（MB） |
| `ANSHOT_SYNC_MAX_ROOM_MB` | `512` | 单房间加密附件总空间上限（MB） |
| `ANSHOT_SERVER_ACCESS_KEY` | （空） | 可选全局访问密钥，防止他人借用你的公网实例 |
