#!/usr/bin/env bash
#
# make-release.sh —— anShot 正式发布打包（本地使用，未公证）
#
# 产物（全部落在 dist/，该目录不入库）：
#   anShot-<版本>[-<架构>].dmg  安装镜像（内含 app + Applications 链接 + 安装说明）
#   anShot-<版本>[-<架构>].zip  ditto 归档（保留符号链接与权限，供脚本分发）
#   SHA256SUMS                  两个产物的校验和
#   RELEASE-NOTES.md            发布说明（从 docs/release/ 复制）
#   logs/build-release.log      本次构建的完整日志（审计用）
#
# 架构（默认 universal，保持历史行为与文件名不变）：
#   --arch universal   arm64 + x86_64 双架构，产物名 anShot-<版本>.dmg/.zip
#   --arch arm64       仅 Apple Silicon，产物名 anShot-<版本>-arm64.dmg/.zip
#   --arch x86_64      仅 Intel，产物名 anShot-<版本>-x86_64.dmg/.zip
#
# 其他选项：
#   --skip-tests       跳过单元测试门禁（仅限本地快速调试；正式发版禁止使用）
#   -h, --help         显示用法
#
# ── 为什么用脚本而不是手工点 Xcode ────────────────────────────────
#
# 「构建必须检查退出码」是本项目的既有纪律（曾出现构建失败却启动了旧二进制）。
# 手工流程无法保证「校验通过才出包」，而这个脚本每一步都以退出码为准：
# 构建、双架构、版本号、签名校验任一不过，脚本立刻失败，不会产出半成品 DMG。
#
# ── 签名与 Gatekeeper 的现状（如实声明）──────────────────────────
#
# 本机使用自签名证书 `anShot Dev`（无 Team ID）。它能通过 codesign 严格校验，
# 也在本机稳定保留 TCC 权限（DR 锚定 bundleID + 证书根哈希），
# 但 `spctl -a` 会给出 rejected —— 自签且未公证的必然结果。
#
# 本脚本**不试图掩盖**这一点：它把 spctl 的真实结论打印出来。
# 本地使用不受影响（本机自建的文件不带 com.apple.quarantine）；
# 若要分发给他人，必须换成 Apple Developer ID 签名 + notarytool 公证，
# 那是另一条流水线，不是在本脚本里加参数能做到的。
#
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

# 失败时指出出错行：发布脚本最怕的就是「什么都没打印就退出」。
# 注意：必须与 `set -e` 配合使用，且**不能**把「非零但是正常结论」的命令
# （如 spctl 对未公证应用返回的拦截码）交给它——那类命令要显式 `|| true`。
trap 'echo "✗ 脚本在第 ${LINENO} 行失败" >&2' ERR

# ── 参数解析
#
# 默认值刻意与历史行为完全一致：无参数 = universal 双架构 + 跑测试。
# 新增选项只做「可选增强」，任何既有调用方式（含 CI/人工脚本）都无需改动。
ARCH="universal"
RUN_TESTS=1
SIGNING_MODE="identity"
CUSTOM_SIGN_IDENTITY="${SIGN_IDENTITY:-}"
LTO_MODE="thin"

usage() {
    cat <<'EOF'
用法：tools/make-release.sh [选项]

选项：
  --arch <universal|arm64|x86_64>  目标架构（默认 universal）
                                   universal：arm64 + x86_64 双架构，文件名 anShot-<版本>.dmg
                                   arm64：仅 Apple Silicon，文件名 anShot-<版本>-arm64.dmg
                                   x86_64：仅 Intel，文件名 anShot-<版本>-x86_64.dmg
  --lto <thin|full|none>           链接时优化模式（默认 thin，兼顾包体积与并行构建速度；full 启用全量 LTO）
  --signing <identity|adhoc>       签名模式（默认 identity，使用证书签名；adhoc 适用于无证书 CI 构建）
  --sign-identity <身份名称>       指定代码签名证书名称（覆盖 project.yml 中的默认证书）
  --skip-tests                     跳过单元测试门禁（仅限本地快速调试或 CI 已由独立并行 Job 执行测试时使用）
  -h, --help                       显示本帮助
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch)
            if [[ $# -lt 2 ]]; then
                echo "--arch 缺少取值（universal|arm64|x86_64）" >&2
                exit 1
            fi
            ARCH="$2"
            shift 2
            ;;
        --arch=*)
            ARCH="${1#*=}"
            shift
            ;;
        --lto)
            if [[ $# -lt 2 ]]; then
                echo "--lto 缺少取值（thin|full|none）" >&2
                exit 1
            fi
            LTO_MODE="$2"
            shift 2
            ;;
        --lto=*)
            LTO_MODE="${1#*=}"
            shift
            ;;
        --signing)
            if [[ $# -lt 2 ]]; then
                echo "--signing 缺少取值（identity|adhoc）" >&2
                exit 1
            fi
            SIGNING_MODE="$2"
            shift 2
            ;;
        --signing=*)
            SIGNING_MODE="${1#*=}"
            shift
            ;;
        --sign-identity)
            if [[ $# -lt 2 ]]; then
                echo "--sign-identity 缺少证书身份名称" >&2
                exit 1
            fi
            CUSTOM_SIGN_IDENTITY="$2"
            SIGNING_MODE="identity"
            shift 2
            ;;
        --sign-identity=*)
            CUSTOM_SIGN_IDENTITY="${1#*=}"
            SIGNING_MODE="identity"
            shift
            ;;
        --skip-tests)
            RUN_TESTS=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数：$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

case "${SIGNING_MODE}" in
    identity|adhoc) ;;
    *)
        echo "不支持的签名模式：${SIGNING_MODE}（可选 identity|adhoc）" >&2
        exit 1
        ;;
esac

case "${LTO_MODE}" in
    thin)
        XCODE_LTO_FLAG="YES_THIN"
        ;;
    full)
        XCODE_LTO_FLAG="YES"
        ;;
    none)
        XCODE_LTO_FLAG="NO"
        ;;
    *)
        echo "不支持的 LTO 模式：${LTO_MODE}（可选 thin|full|none）" >&2
        exit 1
        ;;
esac

# 架构 → xcodebuild 的 ARCHS 取值、产物文件后缀与展示名。
# 后缀设计原则：universal 为空，保证既有产物文件名逐字节不变。
case "${ARCH}" in
    universal)
        BUILD_ARCHS="arm64 x86_64"
        ARCH_SUFFIX=""
        ARCH_LABEL="universal（arm64 + x86_64）"
        ;;
    arm64)
        BUILD_ARCHS="arm64"
        ARCH_SUFFIX="-arm64"
        ARCH_LABEL="arm64（Apple Silicon）"
        ;;
    x86_64)
        BUILD_ARCHS="x86_64"
        ARCH_SUFFIX="-x86_64"
        ARCH_LABEL="x86_64（Intel）"
        ;;
    *)
        echo "不支持的架构：${ARCH}（可选 universal|arm64|x86_64）" >&2
        exit 1
        ;;
esac

# 以 1 MB = 1024^2 字节展示体积，便于与 Finder / du 的读数对照。
human_bytes() {
    awk -v bytes="${1:-0}" 'BEGIN { printf "%.2f MB", bytes / 1048576 }'
}

# ── 版本号取自 project.yml（单一事实来源），不在这里再写一份
VERSION="$(grep -E '^[[:space:]]+MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]*)".*/\1/')"
if [[ -z "${VERSION}" ]]; then
    echo "无法从 project.yml 解析 MARKETING_VERSION" >&2
    exit 1
fi

# 产物基名统一由此派生：universal 为 anShot-<版本>，其余追加架构后缀。
ARTIFACT_BASENAME="anShot-${VERSION}${ARCH_SUFFIX}"

DIST="${ROOT}/dist"
BUILD_DIR="${ROOT}/build-release"
APP_NAME="anShot"
APP_PATH="${BUILD_DIR}/Build/Products/Release/${APP_NAME}.app"
STAGE="${DIST}/stage"
LOG_DIR="${DIST}/logs"
LOG="${LOG_DIR}/build-release.log"

rm -rf "${DIST}"
mkdir -p "${DIST}" "${LOG_DIR}"

echo "════ anShot ${VERSION} 发布打包（${ARCH_LABEL}）════"
echo "   产物基名：${ARTIFACT_BASENAME}"

# ── 0. 单元测试门禁
#
# 为什么放在最前面：下面的 Release 构建要几分钟，而测试只要十几秒。
# 测试不过就直接退出，不必等构建跑完才知道这个包不该出。
#
# 为什么必须有这一步：本脚本此前的全部校验都针对**产物**
#（架构、版本号、签名、CDHash）——没有任何一步检查**代码本身**是否正确。
# 即 1.0.0 是在从未运行过任何自动化测试的情况下构建并发布的。
# 产物校验通过只能证明「打包没问题」，不能证明「代码没坏」。
#
# 包清单与顺序无关；任一包的测试失败即中止，不产出任何产物。
# 若某个包因**环境**（而非代码）失败——例如 TCC 权限未授予——
# 必须先解决环境，不得直接注释掉本步骤。
if [[ ${RUN_TESTS} -eq 1 ]]; then
    echo "── 0/7 单元测试门禁"
    if ! command -v swift >/dev/null 2>&1; then
        echo "缺少 swift 工具链，无法运行测试门禁" >&2
        exit 1
    fi
    TEST_FAILED=0
    for pkg in AnShotCore AnShotCapture AnShotAutomation AnShotUI; do
        echo "   swift test → ${pkg}"
        # AnShotUI 含多个 MainActor 与定时抓帧用例，并行跑易因主线程调度超时。
        if [[ "${pkg}" == "AnShotUI" ]]; then
            if ! swift test --package-path "Packages/${pkg}" --no-parallel >>"${LOG}" 2>&1; then
                echo "   ✘ ${pkg} 测试失败" >&2
                TEST_FAILED=1
            fi
        else
            if ! swift test --package-path "Packages/${pkg}" >>"${LOG}" 2>&1; then
                echo "   ✘ ${pkg} 测试失败" >&2
                TEST_FAILED=1
            fi
        fi
    done
    if [[ ${TEST_FAILED} -ne 0 ]]; then
        echo "测试门禁未通过，中止打包（未产出任何产物）；完整输出见 ${LOG}" >&2
        echo "── 失败摘要 ──" >&2
        grep -E '✘|Expectation failed|Issue recorded|error:' "${LOG}" | tail -n 80 >&2 || true
        exit 1
    fi
    echo "   ✅ 四个包的单元测试全部通过"
else
    echo "── 0/7 单元测试门禁（--skip-tests，已跳过）"
    echo "   ⚠️ 跳过测试仅限本地快速调试；正式发布必须让测试门禁通过。" >&2
fi

# ── 1. 生成工程（.xcodeproj 是生成物，版本号从这里才生效）
echo "── 1/7 生成 Xcode 工程"
if ! command -v xcodegen >/dev/null 2>&1; then
    echo "缺少 xcodegen，无法生成工程" >&2
    exit 1
fi
xcodegen generate >>"${LOG}" 2>&1

# ── 2. Release 构建
#
# 通过命令行覆盖 ARCHS 选择切片；ONLY_ACTIVE_ARCH=NO 防止本机架构偏好
# 把单架构请求悄悄改回当前机器架构。默认 universal 与历史行为一致。
#
# LTO 与体积优化标志需要在此显式覆盖：Xcode 的**工程级**构建设置只作用于
# 工程自身的壳目标，不会传递给本地 SPM 包与第三方 SPM 依赖（MCP SDK 等）。
# 实测仅靠 project.yml 时，全部 SPM 包仍会以 `-O`（速度激进内联）编译，
# 导致主二进制 `__text` 膨胀 2–3 MB。通过命令行同等覆盖以下优化开关，
# 让全部包统一以 `-Osize` + `-lto=llvm-full` + 死代码剥离 + 空间优先资源压缩构建。
echo "── 2/7 Release 构建（${ARCH_LABEL}，签名模式：${SIGNING_MODE}，LTO：${LTO_MODE}）"
XCODE_SIGN_ARGS=()
if [[ "${SIGNING_MODE}" == "adhoc" ]]; then
    XCODE_SIGN_ARGS+=(
        CODE_SIGN_STYLE=Manual
        CODE_SIGN_IDENTITY=-
        DEVELOPMENT_TEAM=""
        PROVISIONING_PROFILE_SPECIFIER=""
    )
elif [[ -n "${CUSTOM_SIGN_IDENTITY}" ]]; then
    XCODE_SIGN_ARGS+=(
        CODE_SIGN_STYLE=Manual
        CODE_SIGN_IDENTITY="${CUSTOM_SIGN_IDENTITY}"
    )
fi
XCODE_EXTRA_ARGS=()
if [[ -n "${XCODE_CLONED_SOURCE_PACKAGES_DIR:-}" ]]; then
    XCODE_EXTRA_ARGS+=(-clonedSourcePackagesDirPath "${XCODE_CLONED_SOURCE_PACKAGES_DIR}")
fi
# Full LTO 会生成普通文件 `*_lto.o`，而 ThinLTO 要求同名路径为目录；
# 切换 LTO 模式前自动清掉旧的 `*_lto.o` 避免增量构建触发 ld Abort trap 6。
rm -rf "${BUILD_DIR}/Build/Intermediates.noindex/anShot.build/Release/anShot.build/Objects-normal"/*/*_lto.o 2>/dev/null || true
set +e
xcodebuild \
    -project anShot.xcodeproj \
    -scheme anShot \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "${BUILD_DIR}" \
    ${XCODE_EXTRA_ARGS[@]+"${XCODE_EXTRA_ARGS[@]}"} \
    ARCHS="${BUILD_ARCHS}" \
    ONLY_ACTIVE_ARCH=NO \
    SWIFT_LTO="${XCODE_LTO_FLAG}" \
    LLVM_LTO="${XCODE_LTO_FLAG}" \
    SWIFT_OPTIMIZATION_LEVEL=-Osize \
    GCC_OPTIMIZATION_LEVEL=s \
    DEAD_CODE_STRIPPING=YES \
    ASSETCATALOG_COMPILER_OPTIMIZATION=space \
    ${XCODE_SIGN_ARGS[@]+"${XCODE_SIGN_ARGS[@]}"} \
    build >>"${LOG}" 2>&1
BUILD_STATUS=$?
set -e
if [[ ${BUILD_STATUS} -ne 0 ]]; then
    echo "构建失败（退出码 ${BUILD_STATUS}），完整日志：${LOG}" >&2
    grep -E "error:" "${LOG}" | head -20 >&2 || true
    exit 1
fi
grep -E "BUILD SUCCEEDED" "${LOG}" | tail -1 || true

if [[ ! -d "${APP_PATH}" ]]; then
    echo "构建声称成功但找不到产物：${APP_PATH}" >&2
    exit 1
fi

# ── 2.5 可选嵌入 MIT 许可 oxipng Helper（无损 PNG 后台精压）
# 若仓库内 App/Helpers/oxipng 或环境变量 OXIPNG_BIN 提供了 MIT oxipng 二进制，
# 则随包放入 Contents/Helpers/oxipng，执行架构与同身份 Hardened Runtime 签名并重签主包；
# 未提供时正常继续打包，运行时自动静默降级为原生 ImageIO 编码。
OXIPNG_SOURCE="${OXIPNG_BIN:-${ROOT}/App/Helpers/oxipng}"
if [[ -f "${OXIPNG_SOURCE}" && -x "${OXIPNG_SOURCE}" ]]; then
    echo "── 2.5/7 嵌入并签名 MIT oxipng Helper"
    HELPERS_DIR="${APP_PATH}/Contents/Helpers"
    mkdir -p "${HELPERS_DIR}"
    cp -f "${OXIPNG_SOURCE}" "${HELPERS_DIR}/oxipng"
    chmod 755 "${HELPERS_DIR}/oxipng"
    OXI_LIPO="$(lipo -info "${HELPERS_DIR}/oxipng")"
    echo "   oxipng: ${OXI_LIPO}"
    if [[ "${SIGNING_MODE}" == "adhoc" ]]; then
        codesign --force --options runtime --sign - "${HELPERS_DIR}/oxipng"
        codesign --force --options runtime --entitlements "${ROOT}/App/anShot.entitlements" --sign - "${APP_PATH}"
    else
        SIGN_ID="${CUSTOM_SIGN_IDENTITY:-$(codesign -dvvv "${APP_PATH}" 2>&1 | sed -n 's/^Authority=//p' | head -1 || true)}"
        if [[ -n "${SIGN_ID}" ]]; then
            codesign --force --options runtime --sign "${SIGN_ID}" "${HELPERS_DIR}/oxipng"
            codesign --force --options runtime --entitlements "${ROOT}/App/anShot.entitlements" --sign "${SIGN_ID}" "${APP_PATH}"
        fi
    fi
else
    echo "── 2.5/7 未提供随包 oxipng（跳过嵌入，运行时将自动探测本机路径或静默降级）"
fi

# ── 3. 产物校验：目标架构、版本号、签名
echo "── 3/7 校验产物"
BIN="${APP_PATH}/Contents/MacOS/${APP_NAME}"
ACTUAL_ARCHS="$(lipo -archs "${BIN}")"
echo "   架构切片：${ACTUAL_ARCHS}（请求：${BUILD_ARCHS}）"
# 按 --arch 请求逐一切片校验：默认 universal 仍要求 arm64 + x86_64 俱在。
for arch in ${BUILD_ARCHS}; do
    if [[ " ${ACTUAL_ARCHS} " != *" ${arch} "* ]]; then
        echo "产物缺少 ${arch} 切片" >&2
        exit 1
    fi
done
# 切片数量必须与请求完全一致：例如请求 arm64 时，若增量构建残留了旧的
# universal 产物，只做「包含 arm64」的检查会把它当成功并错贴 -arm64 文件名。
if [[ "$(wc -w <<<"${ACTUAL_ARCHS}")" -ne "$(wc -w <<<"${BUILD_ARCHS}")" ]]; then
    echo "产物切片数量（${ACTUAL_ARCHS}）与请求（${BUILD_ARCHS}）不一致；" >&2
    echo "若为上一轮不同架构的残留产物，请先删除 build-release/ 后重试。" >&2
    exit 1
fi

# 体积概览：主二进制、.app 总体积，以及每个切片的 __TEXT / __LINKEDIT。
# __LINKEDIT 是符号表所在段；若它与 __TEXT 同量级甚至更大，说明符号剥离
# 没有生效（这正是引入 Release 剥离配置前的实测症状）。
BIN_BYTES="$(stat -f%z "${BIN}")"
APP_BYTES="$(du -sk "${APP_PATH}" | awk '{print $1 * 1024}')"
echo "   主二进制：$(human_bytes "${BIN_BYTES}")（${BIN_BYTES} 字节）"
echo "   .app 总体积：$(human_bytes "${APP_BYTES}")"
for arch in ${BUILD_ARCHS}; do
    # `|| true`：size 对异常切片的非零退出不应被 set -e / pipefail 放大成发布失败；
    # 切片是否齐全已在上方用 lipo -archs 严格校验。
    TEXT_BYTES="$(size -m -arch "${arch}" "${BIN}" 2>/dev/null | awk '$1 == "Segment" && $2 == "__TEXT:" { print $3; exit }' || true)"
    LINKEDIT_BYTES="$(size -m -arch "${arch}" "${BIN}" 2>/dev/null | awk '$1 == "Segment" && $2 == "__LINKEDIT:" { print $3; exit }' || true)"
    echo "   [${arch}] __TEXT=$(human_bytes "${TEXT_BYTES:-0}")  __LINKEDIT=$(human_bytes "${LINKEDIT_BYTES:-0}")"
done

PLIST="${APP_PATH}/Contents/Info.plist"
PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST}")"
PLIST_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST}")"
PLIST_MIN="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${PLIST}")"
PLIST_AUTOMATION="$(/usr/libexec/PlistBuddy -c 'Print :AnShotAutomationVersion' "${PLIST}" 2>/dev/null || true)"
echo "   CFBundleShortVersionString=${PLIST_VERSION} CFBundleVersion=${PLIST_BUILD} LSMinimumSystemVersion=${PLIST_MIN} AnShotAutomationVersion=${PLIST_AUTOMATION}"
if [[ "${PLIST_VERSION}" != "${VERSION}" ]]; then
    echo "Info.plist 版本（${PLIST_VERSION}）与 project.yml（${VERSION}）不一致" >&2
    exit 1
fi
if [[ -z "${PLIST_AUTOMATION}" ]]; then
    echo "Info.plist 缺少非空的 AnShotAutomationVersion 自动化能力标记" >&2
    exit 1
fi

codesign --verify --strict --verbose=2 "${APP_PATH}" 2>&1 | sed 's/^/   /'
AUTHORITY="$(codesign -dvvv "${APP_PATH}" 2>&1 | grep -E '^Authority=' || true)"
if [[ "${SIGNING_MODE}" == "adhoc" ]]; then
    echo "   签名模式：Ad-hoc（无证书 CI 构建，可手动下载安装）"
elif [[ -z "${AUTHORITY}" ]]; then
    echo "产物未包含有效签名身份（Authority 为空），拒绝输出未签名发布包" >&2
    exit 1
else
    echo "   ${AUTHORITY}"
fi

# spctl 的结论**如实打印**：自签未公证必然是 rejected，这不是脚本的失败条件。
#
# ⚠️ 必须 `|| true`：pipefail 下，spctl 的「拦截」退出码会经管道传播上来，
# 被 set -e 当成致命错误——首版就这样在没有任何报错的情况下中途退出了。
# 这正是「检查退出码」纪律的另一面：**先分清哪些非零是正常结论**。
SPCTL_RESULT="$(spctl -a -vvv "${APP_PATH}" 2>&1 | head -2 | tr '\n' ' ' || true)"
echo "   Gatekeeper: ${SPCTL_RESULT}（自签 + 未公证的预期结果，见脚本头说明）"

# ── 4. 组装安装镜像的内容
echo "── 4/7 组装镜像内容"
mkdir -p "${STAGE}"
# ditto 而非 cp -R：保真拷贝 bundle 的全部元数据与签名信息
ditto "${APP_PATH}" "${STAGE}/${APP_NAME}.app"
ln -s /Applications "${STAGE}/Applications"

cat > "${STAGE}/安装说明.txt" <<EOF
anShot ${VERSION} 安装说明
────────────────────────────────────────

【安装】
1. 把左边的「anShot.app」拖到右边的「Applications」文件夹里。
2. 打开「访达 → 应用程序 → anShot」。

【首次打开可能被系统拦下】
本版本使用自签名，且未经过 Apple 公证，因此首次打开时系统的
「隐私与安全性」可能提示「无法打开，因为来自身份不明的开发者」。
放行方式（任选其一）：
  · 在「应用程序」里按住 Control 点击 anShot → 选择「打开」→ 再点「打开」；
  · 或打开「系统设置 → 隐私与安全性」，在页面下方找到关于 anShot 的提示，
    点「仍要打开」。
命令行方式（适合脚本）：
  xattr -dr com.apple.quarantine /Applications/anShot.app
注意：macOS 15 起 spctl --master-disable 已失效，不要用它。

【首次运行需要授予的权限】
· 屏幕录制：截图与录屏必需。系统设置 → 隐私与安全性 → 屏幕录制 → 勾选 anShot。
· 麦克风：仅在录制时勾选了「麦克风」才需要。

【anShot 在哪】
它是菜单栏应用，没有 Dock 图标。启动后请看屏幕**顶部菜单栏右上角**的
相机图标；点它可以截图，新装默认截图快捷键是 ⌃⇧A（长截图 ⌃⇧S、识字 ⌃⇧O）。

【卸载】
把「应用程序」里的 anShot.app 拖进废纸篓即可。若想一并清除配置：
  defaults delete com.anshot.app
EOF

# ── 5. 生成 DMG 与 zip
#
# 用 `diskutil image create from` 而不是 `hdiutil create`：后者已被系统标为废弃
# （macOS 27 上实测会输出 “hdiutil: WARNING: 'hdiutil create -volname …' is deprecated”）。
# **已实测**：两者都能产出可挂载的 UDZO 镜像；diskutil 产出的是 APFS 卷，
# 而最低系统基线是 13.0（APFS 自 10.13 起受支持），故不影响兼容性。
# 这条不是“反正能用就行”：发布脚本里的每条命令都会被长期复制，
# 用一个已声明废弃的命令会在将来的系统上突然变成硬错误。
echo "── 5/7 生成 DMG 与 zip"
DMG="${DIST}/${ARTIFACT_BASENAME}.dmg"
ZIP="${DIST}/${ARTIFACT_BASENAME}.zip"
# macOS 26+ 优先使用 `diskutil image create from`（消除 hdiutil 废弃告警）；
# macOS 15 及更早系统（如 GitHub Actions macos-15 runner）无此子命令，自动回退到 `hdiutil create`。
VOLUME_NAME="anShot ${VERSION}${ARCH_SUFFIX}"
MACOS_MAJOR="$(sw_vers -productVersion | awk -F. '{print $1}')"
if [[ "${MACOS_MAJOR:-0}" -ge 26 ]] && diskutil image create --help >/dev/null 2>&1; then
    diskutil image create from "${STAGE}" \
        --volumeName "${VOLUME_NAME}" \
        --format UDZO \
        "${DMG}" >>"${LOG}" 2>&1
else
    hdiutil create \
        -volname "${VOLUME_NAME}" \
        -srcfolder "${STAGE}" \
        -ov \
        -format UDZO \
        "${DMG}" >>"${LOG}" 2>&1
fi
# --sequesterRsrc 与 --keepParent：保留资源叉与顶层目录，解压即得完整的 .app
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "${ZIP}"
rm -rf "${STAGE}"

# ── 6. 校验和与发布说明
echo "── 6/7 校验和与发布说明"
( cd "${DIST}" && shasum -a 256 "${ARTIFACT_BASENAME}.dmg" "${ARTIFACT_BASENAME}.zip" > SHA256SUMS )
# 校验和文件自己也留在 dist/ 里，供下载后核对
sed 's/^/   /' "${DIST}/SHA256SUMS"
NOTES_SOURCE="${ROOT}/docs/release/release-notes-${VERSION}.md"
if [[ -f "${NOTES_SOURCE}" ]]; then
    cp "${NOTES_SOURCE}" "${DIST}/RELEASE-NOTES.md"
else
    echo "   未找到 ${NOTES_SOURCE}，跳过发布说明" >&2
fi

# ── 7. 摘要
echo "── 7/7 完成"
ls -lh "${DIST}" | tail -n +2 | sed 's/^/   /'
echo
echo "产物目录：${DIST}"
echo "人工冒烟（发布门禁的最后一步，必须由人做）："
echo "  1) open \"${DMG}\" 后把 anShot.app 拖入 /Applications"
echo "  2) 启动它，确认菜单栏出现图标、能截一次图"
echo "  3) 走一次 GIF 录制（选区 → 摄影机按钮 → 选 GIF → 开始 → 停止）"
echo "  4) diskutil eject \"/Volumes/${VOLUME_NAME}\" 卸载镜像"
