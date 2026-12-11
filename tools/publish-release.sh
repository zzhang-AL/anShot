#!/usr/bin/env bash
# ==============================================================================
#  anShot 本地一键正式发布脚本（零 GitHub Actions、标准 A 单条聚合 + 智能增量继承）
# ==============================================================================
#
#  设计原则（对齐 LocalSend / RustDesk 等 Monorepo 多端行业标准）：
#  1. 单一事实源：版本号统一读取根目录 project.yml 的 MARKETING_VERSION（对外不带 build 号）；
#  2. 单条聚合发布：每个版本在 GitHub Releases 永远只有 1 条干净的 `anShot vX.Y.Z`（唯一 Latest），
#     内含 macOS DMG/ZIP + Android 正式签名 APK + Sync Server Linux 双架构二进制 + 合并 SHA256SUMS；
#  3. 智能增量继承（Carry-Forward）：自动对比上一条 `v*` 标签的代码 diff，
#     仅重新测试与构建改动过的端，未改动端 2 秒从上一版 Latest Release 自动继承稳定成品；
#  4. 极速可控：本机 Apple Silicon 全量三端发布约 1~2 分钟，彻底告别云端排队与无头 CI 挂起。
#
#  常用命令：
#    ./tools/publish-release.sh                      # 自动检测改动端，增量构建并发布 v<version>
#    ./tools/publish-release.sh --all                # 强制三端全部重新测试与构建
#    ./tools/publish-release.sh --only macos         # 仅重编 macOS，其余端自动继承上版成品
#    ./tools/publish-release.sh --dry-run            # 仅演练增量判定与发布计划，不改动远端
#    ./tools/publish-release.sh --docker             # 额外使用本机 Docker buildx 推送 GHCR 镜像
#    ./tools/publish-release.sh --replace            # 若同名 Release 已存在则覆盖其资产与说明
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ARCH="universal"
SIGNING_MODE="adhoc"
FORCE_ALL="false"
ONLY_PLATFORMS=""
SKIP_TESTS="false"
PUSH_DOCKER="false"
REPLACE_EXISTING="false"
DRY_RUN="false"
PRERELEASE="false"

usage() {
    cat <<'EOF'
用法：./tools/publish-release.sh [选项]

选项：
  --all                         强制重编全部三端（跳过增量继承检测）
  --only <list>                 仅重编指定端（逗号分隔：macos,android,server），其余端继承上版成品
  --arch <universal|arm64>      macOS 构建架构（默认：universal）
  --signing <adhoc|identity>    macOS 公开包签名模式（默认：adhoc）
  --docker                      额外使用本机 docker buildx 构建并推送 GHCR 多架构镜像
  --skip-tests                  跳过发布前本地单测门禁（仅紧急调试用）
  --replace                     若同名 vX.Y.Z Release 已存在，自动替换资产与正文
  --prerelease                  标记为预发布版（不设为 Latest）
  --dry-run                     仅打印增量判定与发布计划，不构建不推送
  -h, --help                    显示此帮助
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all) FORCE_ALL="true"; shift ;;
        --only) ONLY_PLATFORMS="${2:-}"; shift 2 ;;
        --only=*) ONLY_PLATFORMS="${1#*=}"; shift ;;
        --arch) ARCH="${2:-}"; shift 2 ;;
        --arch=*) ARCH="${1#*=}"; shift ;;
        --signing) SIGNING_MODE="${2:-}"; shift 2 ;;
        --signing=*) SIGNING_MODE="${1#*=}"; shift ;;
        --docker) PUSH_DOCKER="true"; shift ;;
        --skip-tests) SKIP_TESTS="true"; shift ;;
        --replace) REPLACE_EXISTING="true"; shift ;;
        --prerelease) PRERELEASE="true"; shift ;;
        --dry-run) DRY_RUN="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
    esac
done

# ── 1. 读取单一事实源版本号 ───────────────────────────────────────────────────
VERSION="$(grep -E '^[[:space:]]+MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]*)".*/\1/')"
BUILD_NUM="$(grep -E '^[[:space:]]+CURRENT_PROJECT_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]*)".*/\1/')"
if [[ -z "$VERSION" || -z "$BUILD_NUM" ]]; then
    echo "错误：无法从 project.yml 解析 MARKETING_VERSION / CURRENT_PROJECT_VERSION" >&2
    exit 1
fi

TAG="v${VERSION}"
TITLE="anShot ${TAG}"
# 独立于 dist/，避免 make-release.sh 清理 dist/ 时误删发布暂存目录
STAGE_DIR="${TMPDIR:-/tmp}/anshot-publish-${TAG}"

if ! command -v gh >/dev/null 2>&1; then
    echo "错误：未找到 gh CLI，请先安装并登录（brew install gh && gh auth login）" >&2
    exit 1
fi

if [[ "$DRY_RUN" != "true" && -n "$(git status --porcelain)" ]]; then
    echo "错误：当前工作区存在未提交改动，请先 commit 干净后再执行正式发布。" >&2
    git status --short >&2
    exit 1
fi

# ── 2. 查找上一条真实存在的正式 v* Release 与增量变更判定 ──────────────────
PREV_TAG="$(gh release list --limit 20 --json tagName,isDraft,isPrerelease \
    --jq '[.[] | select((.isDraft | not) and (.isPrerelease | not) and (.tagName | startswith("v")))] | .[0].tagName // ""' 2>/dev/null || true)"
if [[ "$PREV_TAG" == "$TAG" ]]; then
    PREV_TAG="$(gh release list --limit 20 --json tagName,isDraft,isPrerelease \
        --jq "[.[] | select((.isDraft | not) and (.isPrerelease | not) and (.tagName | startswith(\"v\")) and .tagName != \"${TAG}\")] | .[0].tagName // \"\"" 2>/dev/null || true)"
fi
PREV_RELEASE_EXISTS="false"
if [[ -n "$PREV_TAG" ]] && git rev-parse -q --verify "refs/tags/${PREV_TAG}" >/dev/null 2>&1; then
    PREV_RELEASE_EXISTS="true"
elif [[ -z "$PREV_TAG" ]]; then
    PREV_TAG="$(git tag -l 'v*' --sort=-v:refname | grep -Fxv "$TAG" | head -n 1 || true)"
fi

BUILD_MACOS="false"
BUILD_ANDROID="false"
BUILD_SERVER="false"

if [[ -n "$ONLY_PLATFORMS" ]]; then
    IFS=',' read -ra SELECTED <<< "$ONLY_PLATFORMS"
    for item in "${SELECTED[@]}"; do
        case "$item" in
            macos) BUILD_MACOS="true" ;;
            android) BUILD_ANDROID="true" ;;
            server) BUILD_SERVER="true" ;;
            *) echo "错误：无效平台名 '$item'（可选：macos, android, server）" >&2; exit 2 ;;
        esac
    done
elif [[ "$FORCE_ALL" == "true" || "$PREV_RELEASE_EXISTS" != "true" ]]; then
    BUILD_MACOS="true"
    BUILD_ANDROID="true"
    BUILD_SERVER="true"
else
    CHANGED_FILES="$(git diff --name-only "${PREV_TAG}..HEAD" || true)"
    # sync-server/web 会随 project.yml 打包进 anShot.app/Contents/Resources/web，变动时必须同步重编 macOS
    if echo "$CHANGED_FILES" | grep -qE '^(App/|Packages/|sync-server/web/|tools/make-release\.sh)'; then
        BUILD_MACOS="true"
    fi
    if echo "$CHANGED_FILES" | grep -qE '^mobile/android/'; then
        BUILD_ANDROID="true"
    fi
    if echo "$CHANGED_FILES" | grep -qE '^sync-server/'; then
        BUILD_SERVER="true"
    fi
    # 若三端业务目录均无 diff（例如仅改配置/版本），默认全量构建防空发。
    if [[ "$BUILD_MACOS" == "false" && "$BUILD_ANDROID" == "false" && "$BUILD_SERVER" == "false" ]]; then
        BUILD_MACOS="true"
        BUILD_ANDROID="true"
        BUILD_SERVER="true"
    fi
fi

# 校验未重编端是否能在上一条正式 Release 找到全部可继承成品，缺件自动回退重编。
if [[ "$PREV_RELEASE_EXISTS" == "true" ]]; then
    PREV_ASSETS="$(gh release view "$PREV_TAG" --json assets --jq '.assets[].name' 2>/dev/null || true)"
    if [[ "$BUILD_MACOS" == "false" ]]; then
        if ! echo "$PREV_ASSETS" | grep -qE '^anShot-.*\.dmg$' || ! echo "$PREV_ASSETS" | grep -qE '^anShot-.*\.zip$'; then
            echo "⚠️ 上版 ${PREV_TAG} 缺少 macOS 产物，自动切换为重新构建 macOS"
            BUILD_MACOS="true"
        fi
    fi
    if [[ "$BUILD_ANDROID" == "false" ]]; then
        if ! echo "$PREV_ASSETS" | grep -Fxq 'anShot-Sync-Android.apk'; then
            echo "⚠️ 上版 ${PREV_TAG} 缺少 Android APK，自动切换为重新构建 Android"
            BUILD_ANDROID="true"
        fi
    fi
    if [[ "$BUILD_SERVER" == "false" ]]; then
        if ! echo "$PREV_ASSETS" | grep -Fxq 'anshot-sync-server-linux-amd64' || ! echo "$PREV_ASSETS" | grep -Fxq 'anshot-sync-server-linux-arm64'; then
            echo "⚠️ 上版 ${PREV_TAG} 缺少 Sync Server 二进制，自动切换为重新构建 Sync Server"
            BUILD_SERVER="true"
        fi
    fi
fi

echo "════════════════════════════════════════════════════════════════"
echo "  anShot 本地一键发布计划：${TITLE}（tag: ${TAG}）"
echo "  基准上版：${PREV_TAG:-无（首次全量）}（Release 可继承：${PREV_RELEASE_EXISTS}）"
echo "  macOS       ：$( [[ "$BUILD_MACOS" == "true" ]] && echo "重新构建 (${ARCH}, ${SIGNING_MODE})" || echo "继承 ${PREV_TAG} 成品" )"
echo "  Android     ：$( [[ "$BUILD_ANDROID" == "true" ]] && echo "重新构建（正式签名 APK）" || echo "继承 ${PREV_TAG} 成品" )"
echo "  Sync Server ：$( [[ "$BUILD_SERVER" == "true" ]] && echo "重新构建（linux amd64/arm64）" || echo "继承 ${PREV_TAG} 成品" )"
echo "  Docker 镜像 ：$( [[ "$PUSH_DOCKER" == "true" ]] && echo "推送 GHCR 多架构镜像" || echo "跳过（加 --docker 启用）" )"
echo "════════════════════════════════════════════════════════════════"

if [[ "$DRY_RUN" == "true" ]]; then
    echo "✓ --dry-run 演练完毕，未执行任何构建与远端改动。"
    exit 0
fi

rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"

resolve_gradle_bin() {
    local bin=""
    if [[ -x "${ROOT}/mobile/android/gradlew" ]]; then
        bin="${ROOT}/mobile/android/gradlew"
    else
        bin="$(find "${HOME}/.gradle/wrapper/dists" -maxdepth 6 -path '*/gradle-9.*/bin/gradle' 2>/dev/null | sort -V | tail -n 1 || true)"
        [[ -z "$bin" ]] && bin="$(command -v gradle || true)"
    fi
    if [[ -z "$bin" ]]; then
        echo "错误：未找到可用的 Gradle 9.x（请检查 mobile/android/gradlew 或 ~/.gradle/wrapper/dists）" >&2
        exit 1
    fi
    echo "$bin"
}

# ── 3. 本地测试门禁 ──────────────────────────────────────────────────────────
if [[ "$SKIP_TESTS" != "true" ]]; then
    echo "── 1/5 本地测试门禁"
    if [[ "$BUILD_MACOS" == "true" ]]; then
        for pkg in AnShotCore AnShotCapture AnShotAutomation AnShotUI; do
            echo "   [macOS] swift test (${pkg})"
            (cd "${ROOT}/Packages/${pkg}" && swift test --no-parallel)
        done
    fi
    if [[ "$BUILD_ANDROID" == "true" ]]; then
        echo "   [Android] testDebugUnitTest"
        GRADLE_BIN="$(resolve_gradle_bin)"
        ANDROID_HOME="${ANDROID_HOME:-${HOME}/Library/Android/sdk}"
        (cd "${ROOT}/mobile/android" && ANDROID_HOME="$ANDROID_HOME" "$GRADLE_BIN" testDebugUnitTest --no-daemon)
    fi
    if [[ "$BUILD_SERVER" == "true" ]]; then
        echo "   [Sync Server] go test ./..."
        (cd "${ROOT}/sync-server" && go test ./...)
    fi
else
    echo "── 1/5 跳过测试门禁（--skip-tests）"
fi

# ── 4. 构建或继承三端成品 ────────────────────────────────────────────────────
echo "── 2/5 组装三端发布产物"

if [[ "$BUILD_MACOS" == "true" ]]; then
    echo "   [macOS] 构建 ${ARCH}（${SIGNING_MODE}，LTO=none）"
    "${ROOT}/tools/make-release.sh" --arch "$ARCH" --lto none --signing "$SIGNING_MODE" --skip-tests
    cp -f "${ROOT}/dist/anShot-${VERSION}"*.dmg "$STAGE_DIR/"
    cp -f "${ROOT}/dist/anShot-${VERSION}"*.zip "$STAGE_DIR/"
else
    echo "   [macOS] 从 ${PREV_TAG} 继承成品"
    gh release download "$PREV_TAG" -D "$STAGE_DIR" -p 'anShot-*.dmg' -p 'anShot-*.zip'
fi

if [[ "$BUILD_ANDROID" == "true" ]]; then
    echo "   [Android] 构建正式签名 Release APK"
    GRADLE_BIN="$(resolve_gradle_bin)"
    ANDROID_HOME="${ANDROID_HOME:-${HOME}/Library/Android/sdk}"
    (
        if [[ -f "${HOME}/.anshot/android-signing.env" ]]; then
            set -a
            # shellcheck disable=SC1091
            source "${HOME}/.anshot/android-signing.env"
            set +a
        fi
        cd "${ROOT}/mobile/android"
        ANDROID_HOME="$ANDROID_HOME" \
        ANDROID_REQUIRE_RELEASE_SIGNING=true \
        "$GRADLE_BIN" assembleRelease --no-daemon \
            "-PappVersionName=${VERSION}" \
            "-PappVersionCode=${BUILD_NUM}"
    )
    cp -f "${ROOT}/mobile/android/app/build/outputs/apk/release/app-release.apk" "${STAGE_DIR}/anShot-Sync-Android.apk"
else
    echo "   [Android] 从 ${PREV_TAG} 继承成品"
    gh release download "$PREV_TAG" -D "$STAGE_DIR" -p 'anShot-Sync-Android.apk'
fi

if [[ "$BUILD_SERVER" == "true" ]]; then
    echo "   [Sync Server] 交叉编译 linux/amd64 与 linux/arm64 静态二进制"
    (
        cd "${ROOT}/sync-server"
        CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o "${STAGE_DIR}/anshot-sync-server-linux-amd64" .
        CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "${STAGE_DIR}/anshot-sync-server-linux-arm64" .
    )
else
    echo "   [Sync Server] 从 ${PREV_TAG} 继承成品"
    gh release download "$PREV_TAG" -D "$STAGE_DIR" -p 'anshot-sync-server-linux-*'
fi

# ── 5. 统一校验和与更新说明 ──────────────────────────────────────────────────
echo "── 3/5 生成合并 SHA256SUMS 与分类更新说明"
(cd "$STAGE_DIR" && rm -f SHA256SUMS && shasum -a 256 * > SHA256SUMS && ls -lh)

NOTES_FILE="${STAGE_DIR}/RELEASE_NOTES.md"
python3 "${ROOT}/tools/generate-release-notes.py" \
    --platform all \
    --tag "$TAG" \
    --version "$VERSION" \
    --target-ref "HEAD" \
    ${PREV_TAG:+--prev-tag "$PREV_TAG"} \
    --out "$NOTES_FILE"

# ── 6. 可选：本机 Docker buildx 推送 GHCR 多架构镜像 ─────────────────────────
if [[ "$PUSH_DOCKER" == "true" ]]; then
    echo "── 3.5/5 使用本机 docker buildx 推送 GHCR 镜像"
    IMAGE="ghcr.io/zzhang-al/anshot-sync-server"
    DOCKER_TAGS=(-t "${IMAGE}:${TAG}" -t "${IMAGE}:${VERSION}")
    if [[ "$PRERELEASE" != "true" ]]; then
        DOCKER_TAGS+=(-t "${IMAGE}:latest")
    fi
    docker buildx build \
        --platform linux/amd64,linux/arm64 \
        -f "${ROOT}/sync-server/Dockerfile" \
        "${DOCKER_TAGS[@]}" \
        --push \
        "${ROOT}/sync-server"
fi

# ── 7. 打标签并发布 GitHub Release ───────────────────────────────────────────
echo "── 4/5 推送标签 ${TAG} 并发布 GitHub Release"
git tag -fa "$TAG" -m "$TITLE"
git push origin "refs/tags/${TAG}" --force

RELEASE_ARGS=(
    "$TAG"
    --title "$TITLE"
    --notes-file "$NOTES_FILE"
)
if [[ "$PRERELEASE" == "true" ]]; then
    RELEASE_ARGS+=(--prerelease)
else
    RELEASE_ARGS+=(--latest)
fi

if gh release view "$TAG" >/dev/null 2>&1; then
    if [[ "$REPLACE_EXISTING" != "true" ]]; then
        echo "错误：GitHub Release '${TAG}' 已存在。如需覆盖请追加 --replace 参数。" >&2
        exit 1
    fi
    # 零停机原地覆盖：先逐个 --clobber 替换资产再更新标题/说明，避免先删后建导致 /releases/latest/download/ 短时 404
    for f in "${STAGE_DIR}"/*; do
        [[ "$(basename "$f")" == "RELEASE_NOTES.md" ]] && continue
        gh release upload "$TAG" "$f" --clobber
    done
    EDIT_ARGS=("$TAG" --title "$TITLE" --notes-file "$NOTES_FILE")
    if [[ "$PRERELEASE" == "true" ]]; then
        EDIT_ARGS+=(--prerelease)
    else
        EDIT_ARGS+=(--prerelease=false --latest)
    fi
    gh release edit "${EDIT_ARGS[@]}"
else
    # 先创建 Release 再逐个 --clobber 上传，彻底免疫 GitHub 并发上传重试触发 HTTP 422 冲突。
    gh release create "${RELEASE_ARGS[@]}"
    for f in "${STAGE_DIR}"/*; do
        [[ "$(basename "$f")" == "RELEASE_NOTES.md" ]] && continue
        gh release upload "$TAG" "$f" --clobber
    done
fi

echo "── 5/5 发布完成！"
echo "   Release：https://github.com/zzhang-AL/anShot/releases/tag/${TAG}"
