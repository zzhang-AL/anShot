#!/usr/bin/env bash
#
# anShot 多端同步服务端 · 一行命令傻瓜部署脚本
#
# 最简部署（直接拷贝运行，无需手动上传任何文件）：
#   curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
#
# 绑定域名自动免费 HTTPS + WSS：
#   DOMAIN=sync.example.com curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
#
# 带访问密钥 / 自定义端口：
#   PORT=8787 ACCESS_KEY=my-secret curl -fsSL https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
#
# 国内服务器加速（可选代理前缀）：
#   GH_PROXY=https://ghfast.top/ curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/zzhang-AL/anShot/main/sync-server/install.sh | bash
#
# 常用维护：
#   bash ~/anshot-sync/install.sh --status     查看运行状态与日志
#   bash ~/anshot-sync/install.sh --update     一键拉取最新版并重启
#   bash ~/anshot-sync/install.sh --uninstall  停止并卸载服务
#
set -euo pipefail

REPO="${ANSHOT_REPO:-zzhang-AL/anShot}"
BRANCH="${ANSHOT_BRANCH:-main}"
GH_PROXY="${GH_PROXY:-}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/anshot-sync}"
PORT="${PORT:-8787}"
DOMAIN="${DOMAIN:-}"
ACCESS_KEY="${ACCESS_KEY:-${ANSHOT_SERVER_ACCESS_KEY:-}}"
MAX_ITEMS="${ANSHOT_SYNC_MAX_ITEMS:-300}"
MAX_BLOB_MB="${ANSHOT_SYNC_MAX_BLOB_MB:-15}"
MAX_ROOM_MB="${ANSHOT_SYNC_MAX_ROOM_MB:-512}"
IMAGE_NAME="${ANSHOT_SYNC_IMAGE:-ghcr.io/zzhang-al/anshot-sync-server:latest}"

ACTION="install"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --status) ACTION="status"; shift ;;
    --update) ACTION="update"; shift ;;
    --uninstall) ACTION="uninstall"; shift ;;
    --port) PORT="${2:?缺少端口}"; shift 2 ;;
    --domain) DOMAIN="${2:?缺少域名}"; shift 2 ;;
    --access-key) ACCESS_KEY="${2:?缺少密钥}"; shift 2 ;;
    --dir) INSTALL_DIR="${2:?缺少目录}"; shift 2 ;;
    -h|--help)
      sed -n '3,21p' "$0"
      exit 0
      ;;
    *) shift ;;
  esac
done

info()  { printf "\033[1;34m[anShot]\033[0m %s\n" "$*"; }
ok()    { printf "\033[1;32m[  OK  ]\033[0m %s\n" "$*"; }
warn()  { printf "\033[1;33m[ WARN ]\033[0m %s\n" "$*"; }
err()   { printf "\033[1;31m[ FAIL ]\033[0m %s\n" "$*" >&2; }

has_cmd() { command -v "$1" >/dev/null 2>&1; }

docker_compose_cmd() {
  if has_cmd docker && docker compose version >/dev/null 2>&1; then
    echo "docker compose"
  elif has_cmd docker-compose; then
    echo "docker-compose"
  else
    echo ""
  fi
}

detect_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ip.sb"; do
    ip="$(curl -fsSL --max-time 2 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

detect_lan_ip() {
  if has_cmd hostname && hostname -I >/dev/null 2>&1; then
    hostname -I 2>/dev/null | awk '{print $1}'
    return 0
  fi
  if has_cmd ipconfig; then
    ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true
    return 0
  fi
  echo "127.0.0.1"
}

if [[ "$ACTION" == "status" ]]; then
  info "检查 anShot 多端同步服务端状态..."
  if has_cmd docker && docker ps --format '{{.Names}} {{.Status}}' | grep -q 'anshot-sync'; then
    docker ps --filter "name=anshot-sync" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
  elif has_cmd systemctl && systemctl is-active --quiet anshot-sync 2>/dev/null; then
    systemctl status anshot-sync --no-pager
  else
    warn "未检测到正在运行的 anshot-sync 服务。"
  fi
  curl -fsSL --max-time 3 "http://127.0.0.1:${PORT}/healthz" && echo "" || true
  exit 0
fi

if [[ "$ACTION" == "update" && -f "$INSTALL_DIR/.env" ]]; then
  # 保留已有部署配置，避免 --update 覆盖原有 PORT / DOMAIN / ACCESS_KEY
  while IFS='=' read -r k v; do
    [[ -z "$k" || "$k" == \#* ]] && continue
    case "$k" in
      DOMAIN) [[ -z "$DOMAIN" ]] && DOMAIN="$v" ;;
      PORT) [[ "$PORT" == "8787" && -n "$v" ]] && PORT="$v" ;;
      ANSHOT_SERVER_ACCESS_KEY) [[ -z "$ACCESS_KEY" ]] && ACCESS_KEY="$v" ;;
      ANSHOT_SYNC_MAX_ITEMS) [[ "$MAX_ITEMS" == "300" && -n "$v" ]] && MAX_ITEMS="$v" ;;
      ANSHOT_SYNC_MAX_BLOB_MB) [[ "$MAX_BLOB_MB" == "15" && -n "$v" ]] && MAX_BLOB_MB="$v" ;;
      ANSHOT_SYNC_MAX_ROOM_MB) [[ "$MAX_ROOM_MB" == "512" && -n "$v" ]] && MAX_ROOM_MB="$v" ;;
    esac
  done < "$INSTALL_DIR/.env"
fi

if [[ "$ACTION" == "uninstall" ]]; then
  info "正在停止并卸载 anShot 多端同步服务端..."
  DC="$(docker_compose_cmd)"
  if [[ -n "$DC" && -d "$INSTALL_DIR" ]]; then
    (cd "$INSTALL_DIR" && $DC -f docker-compose.https.yml down 2>/dev/null || true)
    (cd "$INSTALL_DIR" && $DC -f docker-compose.run.yml down 2>/dev/null || true)
    (cd "$INSTALL_DIR" && $DC down 2>/dev/null || true)
  fi
  if has_cmd docker; then
    docker rm -f anshot-sync-server anshot-sync-caddy >/dev/null 2>&1 || true
  fi
  if has_cmd systemctl && systemctl list-unit-files | grep -q 'anshot-sync.service'; then
    sudo systemctl disable --now anshot-sync >/dev/null 2>&1 || true
    sudo rm -f /etc/systemd/system/anshot-sync.service
    sudo systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  ok "服务已停止卸载（数据目录 ${INSTALL_DIR}/data 已保留，如需彻底清除请手动删除）。"
  exit 0
fi

# 1. 准备源码/配置目录（若本地已在 sync-server 目录中则直接复用；否则极速拉取仅 sync-server 子目录）
fetch_sync_server_files() {
  mkdir -p "$INSTALL_DIR"
  if [[ -f "./main.go" && -f "./Dockerfile" && -f "./web/pair.html" ]]; then
    info "检测到当前目录即 sync-server 源码，直接部署至 ${INSTALL_DIR}..."
    cp -R ./* "$INSTALL_DIR/" 2>/dev/null || true
    return 0
  fi

  local tar_url="${GH_PROXY}https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz"
  info "正在下载 anShot 同步服务端（${tar_url}）..."
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN
  curl -fsSL "$tar_url" -o "$tmp_dir/src.tar.gz"
  tar -xzf "$tmp_dir/src.tar.gz" -C "$tmp_dir"
  local extracted
  extracted="$(find "$tmp_dir" -maxdepth 2 -type d -name 'sync-server' | head -n 1)"
  if [[ -z "$extracted" || ! -f "$extracted/main.go" ]]; then
    err "归档中未找到 sync-server 目录，请确认仓库分支 ${BRANCH} 已包含 sync-server/。"
    return 1
  fi
  cp -R "$extracted"/. "$INSTALL_DIR/"
  chmod +x "$INSTALL_DIR/install.sh" 2>/dev/null || true
  ok "服务端文件已就绪：${INSTALL_DIR}"
}

write_env_file() {
  mkdir -p "$INSTALL_DIR"
  umask 077
  cat > "$INSTALL_DIR/.env" <<EOF
DOMAIN=${DOMAIN}
PORT=${PORT}
ANSHOT_SYNC_ADDR=:${PORT}
ANSHOT_SYNC_DATA=${INSTALL_DIR}/data
ANSHOT_SYNC_MAX_ITEMS=${MAX_ITEMS}
ANSHOT_SYNC_MAX_BLOB_MB=${MAX_BLOB_MB}
ANSHOT_SYNC_MAX_ROOM_MB=${MAX_ROOM_MB}
ANSHOT_SERVER_ACCESS_KEY=${ACCESS_KEY}
EOF
  chmod 600 "$INSTALL_DIR/.env" 2>/dev/null || true
}

# 2. 优先策略：Docker 快速部署（纯 IP 时先尝试拉取预构建镜像，失败或需 HTTPS 时自动 compose 构建）
deploy_with_docker() {
  local DC
  DC="$(docker_compose_cmd)"
  mkdir -p "$INSTALL_DIR/data"
  chmod 750 "$INSTALL_DIR/data" 2>/dev/null || true
  if ! chown -R 10001:10001 "$INSTALL_DIR/data" 2>/dev/null; then
    warn "无法将 ${INSTALL_DIR}/data 归属调整为 uid 10001（容器内 anshot 用户）；若容器启动报权限错误，请手动执行：sudo chown -R 10001:10001 ${INSTALL_DIR}/data"
  fi
  if [[ -f "$0" && "$0" != "$INSTALL_DIR/install.sh" ]]; then
    cp -f "$0" "$INSTALL_DIR/install.sh" 2>/dev/null && chmod +x "$INSTALL_DIR/install.sh" 2>/dev/null || true
  fi
  write_env_file

  # 情况 A：纯 IP / 端口模式，优先尝试拉取预构建多架构镜像
  if [[ -z "$DOMAIN" ]]; then
    if docker pull "$IMAGE_NAME" >/dev/null 2>&1; then
      info "已拉取预构建镜像 ${IMAGE_NAME}，启动容器中..."
      docker rm -f anshot-sync-server >/dev/null 2>&1 || true
      docker run -d \
        --name anshot-sync-server \
        --restart unless-stopped \
        -p "${PORT}:8787" \
        -v "${INSTALL_DIR}/data:/data" \
        -e ANSHOT_SYNC_ADDR=":8787" \
        -e ANSHOT_SYNC_DATA="/data" \
        -e ANSHOT_SYNC_MAX_ITEMS="${MAX_ITEMS}" \
        -e ANSHOT_SYNC_MAX_BLOB_MB="${MAX_BLOB_MB}" \
        -e ANSHOT_SYNC_MAX_ROOM_MB="${MAX_ROOM_MB}" \
        -e ANSHOT_SERVER_ACCESS_KEY="${ACCESS_KEY}" \
        "$IMAGE_NAME" >/dev/null
      return 0
    fi
  fi

  fetch_sync_server_files
  write_env_file

  cd "$INSTALL_DIR"
  if [[ -n "$DOMAIN" ]]; then
    if [[ -z "$DC" ]]; then
      err "HTTPS 自动证书模式需要 Docker Compose，请升级 Docker 至最新版本。"
      return 1
    fi
    info "正在启动自动 HTTPS + WSS 同步服务（域名：${DOMAIN}）..."
    DOMAIN="$DOMAIN" $DC -f docker-compose.https.yml up -d --build
  else
    if [[ -n "$DC" ]]; then
      info "正在使用 Docker Compose 构建并启动（端口：${PORT}）..."
      # 动态写端口映射确保自定义 PORT 生效
      sed "s/\"8787:8787\"/\"${PORT}:8787\"/" docker-compose.yml > docker-compose.run.yml
      $DC -f docker-compose.run.yml up -d --build
    else
      info "正在使用 Docker 构建并启动（端口：${PORT}）..."
      docker build -t anshot-sync-server:local .
      docker rm -f anshot-sync-server >/dev/null 2>&1 || true
      docker run -d \
        --name anshot-sync-server \
        --restart unless-stopped \
        -p "${PORT}:8787" \
        -v "${INSTALL_DIR}/data:/data" \
        -e ANSHOT_SYNC_MAX_ITEMS="${MAX_ITEMS}" \
        -e ANSHOT_SYNC_MAX_BLOB_MB="${MAX_BLOB_MB}" \
        -e ANSHOT_SYNC_MAX_ROOM_MB="${MAX_ROOM_MB}" \
        -e ANSHOT_SERVER_ACCESS_KEY="${ACCESS_KEY}" \
        anshot-sync-server:local >/dev/null
    fi
  fi
}

# 3. 备选策略：无 Docker 时直接使用 Go 原生编译成 6MB 单二进制（Linux 自动注册非 root systemd 自启）
deploy_with_go() {
  fetch_sync_server_files
  mkdir -p "$INSTALL_DIR/data"
  chmod 750 "$INSTALL_DIR/data" 2>/dev/null || true
  write_env_file
  info "使用本机 Go 编译 6MB 零依赖单二进制..."
  (cd "$INSTALL_DIR" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$INSTALL_DIR/anshot-sync-server" .)

  if has_cmd systemctl && [[ "$(uname -s)" == "Linux" ]]; then
    info "注册非 root systemd 后台自启服务（anshot-sync.service）..."
    local run_user="${SUDO_USER:-$(id -un)}"
    if [[ "$run_user" == "root" ]]; then
      if ! id -u anshot >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin anshot 2>/dev/null || true
      fi
      if id -u anshot >/dev/null 2>&1; then
        run_user="anshot"
        chown -R anshot:anshot "$INSTALL_DIR" 2>/dev/null || true
      fi
    fi
    chmod 600 "$INSTALL_DIR/.env" 2>/dev/null || true
    local svc_content="[Unit]
Description=anShot Multi-Device Clipboard Sync Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${run_user}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${INSTALL_DIR}/.env
ExecStart=${INSTALL_DIR}/anshot-sync-server
NoNewPrivileges=true
PrivateTmp=true
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target"
    if [[ "$(id -u)" -eq 0 ]]; then
      printf "%s\n" "$svc_content" > /etc/systemd/system/anshot-sync.service
      systemctl daemon-reload
      systemctl enable --now anshot-sync
    else
      printf "%s\n" "$svc_content" | sudo tee /etc/systemd/system/anshot-sync.service >/dev/null
      sudo systemctl daemon-reload
      sudo systemctl enable --now anshot-sync
    fi
  else
    info "后台启动 anshot-sync-server（日志：${INSTALL_DIR}/server.log）..."
    pkill -f "$INSTALL_DIR/anshot-sync-server" >/dev/null 2>&1 || true
    ANSHOT_SYNC_ADDR=":${PORT}" \
    ANSHOT_SYNC_DATA="${INSTALL_DIR}/data" \
    ANSHOT_SYNC_MAX_ITEMS="${MAX_ITEMS}" \
    ANSHOT_SYNC_MAX_BLOB_MB="${MAX_BLOB_MB}" \
    ANSHOT_SYNC_MAX_ROOM_MB="${MAX_ROOM_MB}" \
    ANSHOT_SERVER_ACCESS_KEY="${ACCESS_KEY}" \
      nohup "$INSTALL_DIR/anshot-sync-server" >"$INSTALL_DIR/server.log" 2>&1 &
  fi
}

main() {
  info "开始一键部署 anShot 多端同步服务端（目录：${INSTALL_DIR}）..."

  if has_cmd docker; then
    deploy_with_docker
  elif has_cmd go; then
    deploy_with_go
  else
    warn "未检测到 Docker 或 Go，正在自动安装 Docker..."
    if [[ "$(uname -s)" == "Linux" ]]; then
      curl -fsSL https://get.docker.com | sh
      if has_cmd systemctl; then
        systemctl enable --now docker >/dev/null 2>&1 || sudo systemctl enable --now docker >/dev/null 2>&1 || true
      fi
      deploy_with_docker
    else
      err "请先安装 Docker Desktop 或 Go 1.22+（brew install go）后重试。"
      exit 1
    fi
  fi

  # 健康自检（最多等待 10 秒）
  local check_url="http://127.0.0.1:${PORT}/healthz"
  if [[ -n "$DOMAIN" ]]; then
    check_url="https://${DOMAIN}/healthz"
  fi
  info "正在自检服务健康度..."
  local healthy=0
  for _ in $(seq 1 20); do
    if curl -fsSL --max-time 2 "$check_url" >/dev/null 2>&1; then
      healthy=1
      break
    fi
    sleep 0.5
  done

  local pub_ip lan_ip final_url
  pub_ip="$(detect_public_ip || true)"
  lan_ip="$(detect_lan_ip || true)"
  if [[ -n "$DOMAIN" ]]; then
    final_url="https://${DOMAIN}"
  elif [[ -n "$pub_ip" ]]; then
    final_url="http://${pub_ip}:${PORT}"
  else
    final_url="http://${lan_ip}:${PORT}"
  fi

  echo ""
  echo "═══════════════════════════════════════════════════════════"
  if [[ "$healthy" -eq 1 ]]; then
    ok "anShot 多端同步服务端部署成功并已运行！"
  else
    warn "容器/进程已启动，但外部探测暂未返回（若刚配置 HTTPS 证书可能需等待 10~30 秒签发）。"
  fi
  echo "  ▶ 填回 Mac「anShot 设置 → 多端同步 → 服务器地址」："
  echo "    ${final_url}"
  echo "  ▶ Android / iOS 配对引导入口："
  echo "    ${final_url}/pair"
  if [[ -n "$ACCESS_KEY" ]]; then
    echo "  ▶ 访问密钥（已启用，请填入客户端「访问密钥」栏）："
    echo "    ${ACCESS_KEY}"
  else
    echo "  ▶ 访问密钥：未启用（客户端「访问密钥」留空即可，仅凭房间口令端到端加密）"
  fi
  if [[ -z "$DOMAIN" ]]; then
    echo "  ▶ 提醒：若使用云服务器，请在安全组 / 防火墙放行 TCP ${PORT} 端口。"
  else
    echo "  ▶ 提醒：请确保域名 ${DOMAIN} 已解析到本机并放行 TCP 80 / 443 端口。"
  fi
  echo "═══════════════════════════════════════════════════════════"
  echo ""
}

main
