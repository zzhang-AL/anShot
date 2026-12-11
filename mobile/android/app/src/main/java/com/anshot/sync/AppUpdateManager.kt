package com.anshot.sync

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.FileProvider
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.net.URI
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Android 端应用内自动更新引擎（与 macOS 端同源 GitHub Releases 契约）。
 *
 * - 零新增第三方依赖：复用已有的 OkHttp + 标准 MessageDigest；
 * - 语义版本 + 同版本构建号热修双维比较（例如 `v1.1.2 (build 67)` > `1.1.2 (66)`）；
 * - 24 小时节流 + ETag 304 复用，省流量防匿名 API 限流；
 * - 下载严格校验 HTTPS 与 GitHub 可信下载域名，落盘后流式核验 `SHA256SUMS` 完整性；
 * - 经由 `FileProvider` 安全调起系统包安装器，配合固定正式签名实现无缝覆盖升级。
 */
object AppUpdateManager {

    /** 分端发布后拉取 Releases 列表并按 Android 轨道筛选，互不干扰 macOS/服务端。 */
    const val RELEASES_LIST_API = "https://api.github.com/repos/zzhang-AL/anShot/releases?per_page=30"
    const val RELEASES_PAGE_URL = "https://github.com/zzhang-AL/anShot/releases"
    const val ANDROID_APK_ASSET_NAME = "anShot-Sync-Android.apk"
    const val SHA256SUMS_ASSET_NAME = "SHA256SUMS"

    private const val PREFS_NAME = "anshot_update_prefs"
    private const val KEY_LAST_CHECK_MS = "last_check_ms"
    // 切换为列表端点后使用独立缓存键，避免复用旧版 `/releases/latest` 的 ETag。
    private const val KEY_ETAG = "last_releases_etag"
    private const val KEY_CACHED_JSON = "cached_releases_json"
    private const val KEY_SKIPPED_KEY = "skipped_release_key"

    private const val AUTO_CHECK_INTERVAL_MS = 24L * 60L * 60L * 1000L
    private const val MAX_APK_BYTES = 80L * 1024L * 1024L
    private const val UPDATES_CACHE_DIR = "app_updates"

    private val TRUSTED_DOWNLOAD_HOSTS = setOf(
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    )

    /** 语义版本号（与 macOS `AppVersion.swift` 严格同源比较规则）。 */
    data class SemVer(
        val components: List<Int>,
        val prerelease: String? = null
    ) : Comparable<SemVer> {

        override fun compareTo(other: SemVer): Int {
            val count = maxOf(components.size, other.components.size)
            for (i in 0 until count) {
                val lhs = if (i < components.size) components[i] else 0
                val rhs = if (i < other.components.size) other.components[i] else 0
                if (lhs != rhs) return lhs.compareTo(rhs)
            }
            return when {
                prerelease == null && other.prerelease == null -> 0
                prerelease == null -> 1
                other.prerelease == null -> -1
                else -> prerelease.compareTo(other.prerelease)
            }
        }

        override fun toString(): String {
            val base = components.joinToString(".")
            return if (prerelease != null) "$base-$prerelease" else base
        }

        companion object {
            fun parse(raw: String): SemVer? {
                var text = raw.trim()
                if (text.isEmpty()) return null
                if (text.startsWith("v") || text.startsWith("V")) {
                    text = text.substring(1)
                }
                val plusIdx = text.indexOf('+')
                if (plusIdx >= 0) {
                    text = text.substring(0, plusIdx)
                }
                var numericPart = text
                var suffix: String? = null
                val dashIdx = text.indexOf('-')
                if (dashIdx >= 0) {
                    numericPart = text.substring(0, dashIdx)
                    suffix = text.substring(dashIdx + 1)
                    if (suffix.isEmpty() || suffix.any { it.isWhitespace() }) return null
                }
                val parts = numericPart.split('.')
                if (parts.isEmpty()) return null
                val parsed = ArrayList<Int>(parts.size)
                for (p in parts) {
                    if (p.isEmpty() || !p.all { it in '0'..'9' }) return null
                    val v = p.toIntOrNull() ?: return null
                    parsed.add(v)
                }
                return SemVer(parsed, suffix)
            }
        }
    }

    /** GitHub Release 解析后的更新信息。 */
    data class ReleaseInfo(
        val tagName: String,
        val releaseName: String,
        val version: SemVer,
        val buildNumber: Int?,
        val apkAssetName: String,
        val apkDownloadUrl: String,
        val apkSizeBytes: Long,
        val sha256SumsUrl: String?,
        val htmlUrl: String,
        val notes: String
    ) {
        /** 用于忽略版本记录的唯一键（含构建号，支持同版本热修再次提示）。 */
        val releaseKey: String
            get() = if (buildNumber != null) "$version+$buildNumber" else version.toString()

        val displayTitle: String
            get() = "v$version"
    }

    /** 更新器状态机（UI 直接订阅渲染，支持抽屉开关间无缝保持进度）。 */
    sealed class UpdateState {
        data object Idle : UpdateState()
        data object Checking : UpdateState()
        data class UpToDate(val checkedAtMs: Long) : UpdateState()
        data class Available(val release: ReleaseInfo) : UpdateState()
        data class Downloading(
            val release: ReleaseInfo,
            val downloadedBytes: Long,
            val totalBytes: Long
        ) : UpdateState() {
            val progressPercent: Int
                get() = if (totalBytes > 0L) {
                    ((downloadedBytes * 100L) / totalBytes).toInt().coerceIn(0, 100)
                } else {
                    -1
                }
        }
        data class Verifying(val release: ReleaseInfo) : UpdateState()
        data class ReadyToInstall(val release: ReleaseInfo, val apkFile: File) : UpdateState()
        data class Failed(val message: String, val release: ReleaseInfo? = null) : UpdateState()
    }

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "anshot-app-updater").apply { isDaemon = true }
    }
    private val listeners = CopyOnWriteArraySet<(UpdateState) -> Unit>()
    private val currentStateRef = AtomicReference<UpdateState>(UpdateState.Idle)
    private val activeDownloadCall = AtomicReference<Call?>(null)
    private val downloadCancelled = AtomicBoolean(false)

    private val apiClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(12, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .followRedirects(true)
            .build()
    }

    private val downloadClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .followRedirects(true)
            .addNetworkInterceptor { chain ->
                val req = chain.request()
                val url = req.url.toString()
                if (!isTrustedDownloadUrl(url)) {
                    throw IOException("下载重定向目标不在可信域名内：${req.url.host}")
                }
                chain.proceed(req)
            }
            .build()
    }

    val currentState: UpdateState
        get() = currentStateRef.get()

    /** 当前是否正处于下载或完整性校验期（用于防止后台静置清理误杀 UI 进程导致更新中断）。 */
    val isBusy: Boolean
        get() = when (currentStateRef.get()) {
            is UpdateState.Downloading, is UpdateState.Verifying -> true
            else -> false
        }

    val currentVersionLabel: String
        get() = "v${BuildConfig.VERSION_NAME}"

    fun addListener(listener: (UpdateState) -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: (UpdateState) -> Unit) {
        listeners.remove(listener)
    }

    private fun publishState(state: UpdateState) {
        currentStateRef.set(state)
        mainHandler.post {
            for (listener in listeners) {
                runCatching { listener(state) }
            }
        }
    }

    // ── 纯逻辑解析与校验（供 JVM 单元测试直接覆盖）──────────────────────────

    /** 从 Release 标题或 tag 提取构建号，例如 `"anShot v1.1.2 (build 67)"` → `67`。 */
    internal fun extractBuildNumber(tagName: String, releaseName: String): Int? {
        val candidates = listOf(releaseName, tagName)
        val patterns = listOf(
            Regex("""(?i)\(\s*build\s*#?\s*(\d+)\s*\)"""),
            Regex("""(?i)\+build\.(\d+)"""),
            Regex("""(?i)\bbuild[\s._-]+(\d+)\b""")
        )
        for (source in candidates) {
            for (regex in patterns) {
                val match = regex.find(source)
                val value = match?.groupValues?.getOrNull(1)?.toIntOrNull()
                if (value != null && value > 0) return value
            }
        }
        return null
    }

    /** 判断远端发布是否严格新于当前已安装版本（SemVer 优先，同版本号比构建号）。 */
    internal fun isRemoteNewer(
        currentVersionName: String,
        currentVersionCode: Int,
        remoteVersion: SemVer,
        remoteBuildNumber: Int?
    ): Boolean {
        val current = SemVer.parse(currentVersionName) ?: return false
        val cmp = remoteVersion.compareTo(current)
        if (cmp > 0) return true
        if (cmp < 0) return false
        return remoteBuildNumber != null && remoteBuildNumber > currentVersionCode
    }

    /** 校验下载链接必须为 HTTPS 且指向受信任的 GitHub 下载域。 */
    internal fun isTrustedDownloadUrl(rawUrl: String): Boolean {
        val uri = runCatching { URI(rawUrl.trim()) }.getOrNull() ?: return false
        if (!uri.scheme.equals("https", ignoreCase = true)) return false
        val host = uri.host?.lowercase(Locale.ROOT) ?: return false
        return host in TRUSTED_DOWNLOAD_HOSTS || host.endsWith(".githubusercontent.com")
    }

    /**
     * 解析 Android 发布轨道的 tag 版本号：
     * - 接受独立分端标签 `android-v1.2.3`（剥离 `android-` 后解析）；
     * - 自动忽略滚动直链标签 `android-latest` 以及 `macos-*`、`server-*`、`ios-*` 等其他端标签；
     * - 向后兼容历史合并发布的 `v1.1.3` 标签。
     */
    internal fun parseAndroidTagVersion(tagName: String): SemVer? {
        val trimmed = tagName.trim()
        if (trimmed.isEmpty()) return null
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower.startsWith("macos-") || lower.startsWith("server-") || lower.startsWith("ios-")) {
            return null
        }
        val normalized = if (lower.startsWith("android-")) {
            trimmed.substring("android-".length)
        } else {
            trimmed
        }
        return SemVer.parse(normalized)
    }

    /**
     * 解析 GitHub Releases 列表（或兼容单条 Release 对象），挑选版本号最高的正式 Android 发布。
     *
     * 自动过滤 draft、prerelease、其他端 tag、滚动直链 `android-latest` 及无 `.apk` 资产的条目。
     */
    internal fun parseGitHubRelease(jsonText: String): ReleaseInfo? {
        val trimmed = jsonText.trim()
        if (trimmed.isEmpty()) return null
        if (trimmed.startsWith("[")) {
            val array = runCatching { JSONArray(trimmed) }.getOrNull() ?: return null
            var best: ReleaseInfo? = null
            for (i in 0 until array.length()) {
                val obj = array.optJSONObject(i) ?: continue
                val candidate = parseSingleGitHubRelease(obj) ?: continue
                val currentBest = best
                if (currentBest == null) {
                    best = candidate
                } else {
                    val cmp = candidate.version.compareTo(currentBest.version)
                    val isBetter = cmp > 0 || (
                        cmp == 0 &&
                            (candidate.buildNumber ?: 0) > (currentBest.buildNumber ?: 0)
                        )
                    if (isBetter) {
                        best = candidate
                    }
                }
            }
            return best
        }
        val root = runCatching { JSONObject(trimmed) }.getOrNull() ?: return null
        return parseSingleGitHubRelease(root)
    }

    private fun parseSingleGitHubRelease(root: JSONObject): ReleaseInfo? {
        if (root.optBoolean("draft", false)) return null
        if (root.optBoolean("prerelease", false)) return null

        val tagName = root.optString("tag_name", "").trim()
        val releaseName = root.optString("name", "").trim()
        val version = parseAndroidTagVersion(tagName) ?: return null
        val buildNum = extractBuildNumber(tagName, releaseName)
        val htmlUrl = root.optString("html_url", "").trim().ifEmpty { RELEASES_PAGE_URL }
        val body = root.optString("body", "").trim()

        val assets = root.optJSONArray("assets") ?: return null
        var exactApkName: String? = null
        var exactApkUrl: String? = null
        var exactApkSize = 0L
        var fallbackApkName: String? = null
        var fallbackApkUrl: String? = null
        var fallbackApkSize = 0L
        var shaSumsUrl: String? = null

        for (i in 0 until assets.length()) {
            val asset = assets.optJSONObject(i) ?: continue
            val name = asset.optString("name", "").trim()
            val url = asset.optString("browser_download_url", "").trim()
            val size = asset.optLong("size", 0L)
            if (name.isEmpty() || !isTrustedDownloadUrl(url)) continue

            when {
                name.equals(ANDROID_APK_ASSET_NAME, ignoreCase = true) -> {
                    exactApkName = name
                    exactApkUrl = url
                    exactApkSize = size
                }
                name.equals(SHA256SUMS_ASSET_NAME, ignoreCase = true) -> {
                    shaSumsUrl = url
                }
                fallbackApkUrl == null && name.lowercase(Locale.ROOT).endsWith(".apk") -> {
                    fallbackApkName = name
                    fallbackApkUrl = url
                    fallbackApkSize = size
                }
            }
        }

        val apkName = exactApkName ?: fallbackApkName ?: return null
        val apkUrl = exactApkUrl ?: fallbackApkUrl ?: return null
        val apkSize = if (exactApkUrl != null) exactApkSize else fallbackApkSize

        return ReleaseInfo(
            tagName = tagName,
            releaseName = releaseName,
            version = version,
            buildNumber = buildNum,
            apkAssetName = apkName,
            apkDownloadUrl = apkUrl,
            apkSizeBytes = apkSize,
            sha256SumsUrl = shaSumsUrl,
            htmlUrl = htmlUrl,
            notes = body
        )
    }

    /** 从标准 `SHA256SUMS` 文本中解析目标文件的 64 位小写 SHA-256 摘要。 */
    internal fun parseSha256Sums(content: String, targetFileName: String): String? {
        val hexRegex = Regex("""^[0-9a-fA-F]{64}$""")
        for (rawLine in content.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            val splitIdx = line.indexOfFirst { it == ' ' || it == '\t' }
            if (splitIdx <= 0) continue
            val hash = line.substring(0, splitIdx).trim()
            if (!hexRegex.matches(hash)) continue
            val rawName = line.substring(splitIdx).trim().removePrefix("*").removePrefix("./")
            val baseName = rawName.substringAfterLast('/')
            if (rawName.equals(targetFileName, ignoreCase = true) ||
                baseName.equals(targetFileName, ignoreCase = true)
            ) {
                return hash.lowercase(Locale.ROOT)
            }
        }
        return null
    }

    /** 流式计算本地文件的 SHA-256 小写十六进制摘要。 */
    internal fun computeSha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read <= 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    internal fun formatFileSize(bytes: Long): String {
        if (bytes <= 0L) return ""
        val kb = bytes / 1024.0
        if (kb < 1024.0) return String.format(Locale.US, "%.0f KB", kb)
        return String.format(Locale.US, "%.1f MB", kb / 1024.0)
    }

    // ── 运行时检查、下载与安装闭环 ──────────────────────────────────────────

    /** 启动清理过期 APK 缓存文件，避免占用手机存储空间。 */
    fun pruneStaleApkCache(context: Context) {
        val appCtx = context.applicationContext
        worker.execute {
            runCatching {
                val dir = File(appCtx.cacheDir, UPDATES_CACHE_DIR)
                if (!dir.isDirectory) return@runCatching
                val now = System.currentTimeMillis()
                val currentTag = "v${BuildConfig.VERSION_NAME}-${BuildConfig.VERSION_CODE}"
                dir.listFiles()?.forEach { file ->
                    val tooOld = now - file.lastModified() > 7L * 24L * 60L * 60L * 1000L
                    val isPart = file.name.endsWith(".part")
                    val isCurrentInstalled = file.name.contains(currentTag)
                    if (tooOld || isPart || isCurrentInstalled) {
                        file.delete()
                    }
                }
            }
        }
    }

    fun isReleaseSkipped(context: Context, release: ReleaseInfo): Boolean {
        val sp = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return sp.getString(KEY_SKIPPED_KEY, null) == release.releaseKey
    }

    fun skipRelease(context: Context, release: ReleaseInfo) {
        val sp = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        sp.edit().putString(KEY_SKIPPED_KEY, release.releaseKey).apply()
    }

    /** 24 小时节流后台静默检查更新（发现未忽略新版时回调主线程）。 */
    fun checkForUpdateIfDue(
        context: Context,
        onNewReleaseAvailable: (ReleaseInfo) -> Unit
    ) {
        val appCtx = context.applicationContext
        val sp = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val lastCheck = sp.getLong(KEY_LAST_CHECK_MS, 0L)
        if (now - lastCheck < AUTO_CHECK_INTERVAL_MS) {
            // 节流期内若本地已缓存有效新版且未忽略，直接恢复提示角标，不发网络请求
            val cachedJson = sp.getString(KEY_CACHED_JSON, null)
            if (!cachedJson.isNullOrBlank()) {
                val cached = parseGitHubRelease(cachedJson)
                if (cached != null && isRemoteNewer(
                        BuildConfig.VERSION_NAME,
                        BuildConfig.VERSION_CODE,
                        cached.version,
                        cached.buildNumber
                    ) && !isReleaseSkipped(appCtx, cached)
                ) {
                    if (currentStateRef.get() is UpdateState.Idle) {
                        publishState(UpdateState.Available(cached))
                    }
                    mainHandler.post { onNewReleaseAvailable(cached) }
                }
            }
            return
        }

        checkForUpdate(appCtx, manual = false) { state ->
            if (state is UpdateState.Available && !isReleaseSkipped(appCtx, state.release)) {
                onNewReleaseAvailable(state.release)
            }
        }
    }

    /** 主动或静默检查 GitHub 最新版本。 */
    fun checkForUpdate(
        context: Context,
        manual: Boolean,
        onFinished: ((UpdateState) -> Unit)? = null
    ) {
        val current = currentStateRef.get()
        if (current is UpdateState.Downloading || current is UpdateState.Verifying) {
            mainHandler.post { onFinished?.invoke(current) }
            return
        }

        val appCtx = context.applicationContext
        if (manual) {
            publishState(UpdateState.Checking)
        }

        worker.execute {
            val nextState = performCheckSync(appCtx, manual)
            // 并发守卫：检查回包期间若用户已启动下载或校验，绝不覆写活跃更新态。
            val latest = currentStateRef.get()
            if (latest is UpdateState.Downloading || latest is UpdateState.Verifying) {
                if (onFinished != null) {
                    mainHandler.post { onFinished(latest) }
                }
                return@execute
            }
            // 静默检查出错或已是最新时，不覆写用户已有的可用态/下载态
            if (manual || nextState is UpdateState.Available || nextState is UpdateState.ReadyToInstall) {
                publishState(nextState)
            }
            if (onFinished != null) {
                mainHandler.post { onFinished(nextState) }
            }
        }
    }

    private fun performCheckSync(appCtx: Context, manual: Boolean): UpdateState {
        val sp = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val cachedEtag = sp.getString(KEY_ETAG, null)
        val cachedJson = sp.getString(KEY_CACHED_JSON, null)

        val reqBuilder = Request.Builder()
            .url(RELEASES_LIST_API)
            .header("Accept", "application/vnd.github+json")
            .header("X-GitHub-Api-Version", "2022-11-28")
            .header("User-Agent", "anShot-Android/${BuildConfig.VERSION_NAME}")
        if (!cachedEtag.isNullOrBlank() && !cachedJson.isNullOrBlank()) {
            reqBuilder.header("If-None-Match", cachedEtag)
        }

        val releaseJson: String
        try {
            apiClient.newCall(reqBuilder.build()).execute().use { resp ->
                val now = System.currentTimeMillis()
                when (resp.code) {
                    200 -> {
                        val body = resp.body?.string().orEmpty()
                        if (body.isBlank()) {
                            return UpdateState.Failed("更新服务返回空响应")
                        }
                        val newEtag = resp.header("ETag")
                        sp.edit()
                            .putLong(KEY_LAST_CHECK_MS, now)
                            .putString(KEY_CACHED_JSON, body)
                            .apply {
                                if (!newEtag.isNullOrBlank()) {
                                    putString(KEY_ETAG, newEtag)
                                } else {
                                    remove(KEY_ETAG)
                                }
                            }
                            .apply()
                        releaseJson = body
                    }
                    304 -> {
                        sp.edit().putLong(KEY_LAST_CHECK_MS, now).apply()
                        releaseJson = cachedJson ?: return UpdateState.Failed("本地缓存缺失，请重试")
                    }
                    404 -> {
                        sp.edit().putLong(KEY_LAST_CHECK_MS, now).apply()
                        return UpdateState.UpToDate(now)
                    }
                    403, 429 -> {
                        return UpdateState.Failed("GitHub 接口访问频繁，请稍后再试")
                    }
                    else -> {
                        return UpdateState.Failed("检查更新失败（HTTP ${resp.code}）")
                    }
                }
            }
        } catch (e: Exception) {
            return UpdateState.Failed("无法连接更新服务器：${e.localizedMessage ?: "网络异常"}")
        }

        val release = parseGitHubRelease(releaseJson)
            ?: return UpdateState.UpToDate(System.currentTimeMillis())

        val hasUpdate = isRemoteNewer(
            currentVersionName = BuildConfig.VERSION_NAME,
            currentVersionCode = BuildConfig.VERSION_CODE,
            remoteVersion = release.version,
            remoteBuildNumber = release.buildNumber
        )
        if (!hasUpdate) {
            return UpdateState.UpToDate(System.currentTimeMillis())
        }

        // 若该版本 APK 已经下载完毕且仍在缓存中，直接进入可安装态，避免重复下载
        val cachedApk = cachedApkFile(appCtx, release)
        if (cachedApk.isFile && cachedApk.length() > 100_000L && (release.apkSizeBytes <= 0L || cachedApk.length() == release.apkSizeBytes)) {
            return UpdateState.ReadyToInstall(release, cachedApk)
        }

        if (!manual && isReleaseSkipped(appCtx, release)) {
            return UpdateState.UpToDate(System.currentTimeMillis())
        }
        return UpdateState.Available(release)
    }

    /** 后台流式下载 APK 并自动校验 SHA-256 完整性。 */
    fun downloadRelease(
        context: Context,
        release: ReleaseInfo,
        onReadyToInstall: ((File) -> Unit)? = null
    ) {
        val current = currentStateRef.get()
        if (current is UpdateState.Downloading || current is UpdateState.Verifying) return

        val appCtx = context.applicationContext
        downloadCancelled.set(false)
        publishState(UpdateState.Downloading(release, 0L, release.apkSizeBytes))

        worker.execute {
            val dir = File(appCtx.cacheDir, UPDATES_CACHE_DIR).apply { mkdirs() }
            val targetApk = cachedApkFile(appCtx, release)
            val partFile = File(dir, "${targetApk.name}.part")
            if (partFile.exists()) partFile.delete()

            try {
                if (!isTrustedDownloadUrl(release.apkDownloadUrl)) {
                    publishState(UpdateState.Failed("下载地址不在可信范围，已拒绝下载", release))
                    return@execute
                }

                val request = Request.Builder()
                    .url(release.apkDownloadUrl)
                    .header("User-Agent", "anShot-Android/${BuildConfig.VERSION_NAME}")
                    .build()
                val call = downloadClient.newCall(request)
                activeDownloadCall.set(call)

                val actualSha: String
                call.execute().use { resp ->
                    if (!resp.isSuccessful) {
                        publishState(UpdateState.Failed("安装包下载失败（HTTP ${resp.code}）", release))
                        return@execute
                    }
                    val body = resp.body
                        ?: run {
                            publishState(UpdateState.Failed("下载响应体为空", release))
                            return@execute
                        }
                    val total = body.contentLength().takeIf { it > 0L } ?: release.apkSizeBytes
                    if (total > MAX_APK_BYTES) {
                        publishState(UpdateState.Failed("安装包体积异常，已中止下载", release))
                        return@execute
                    }

                    var downloaded = 0L
                    var lastEmitMs = 0L
                    val buf = ByteArray(32 * 1024)
                    val digest = MessageDigest.getInstance("SHA-256")
                    body.byteStream().use { input ->
                        FileOutputStream(partFile).use { output ->
                            while (true) {
                                if (downloadCancelled.get()) {
                                    partFile.delete()
                                    publishState(UpdateState.Available(release))
                                    return@execute
                                }
                                val read = input.read(buf)
                                if (read <= 0) break
                                downloaded += read
                                if (downloaded > MAX_APK_BYTES) {
                                    partFile.delete()
                                    publishState(UpdateState.Failed("安装包超出大小上限，已中止", release))
                                    return@execute
                                }
                                digest.update(buf, 0, read)
                                output.write(buf, 0, read)
                                val now = System.currentTimeMillis()
                                if (now - lastEmitMs >= 120L) {
                                    lastEmitMs = now
                                    publishState(UpdateState.Downloading(release, downloaded, total))
                                }
                            }
                            output.fd.sync()
                        }
                    }
                    actualSha = digest.digest().joinToString("") { "%02x".format(it) }
                    publishState(UpdateState.Downloading(release, downloaded, maxOf(total, downloaded)))
                }

                if (downloadCancelled.get()) {
                    partFile.delete()
                    publishState(UpdateState.Available(release))
                    return@execute
                }

                // 完整性校验（Fail-Closed）：必须成功拉取并 100% 匹配 SHA256SUMS 才允许安装
                publishState(UpdateState.Verifying(release))
                val expectedSha = fetchExpectedSha256(release)
                if (expectedSha == null) {
                    partFile.delete()
                    publishState(UpdateState.Failed("无法获取安装包 SHA-256 校验清单，已拒绝安装", release))
                    return@execute
                }
                if (!actualSha.equals(expectedSha, ignoreCase = true)) {
                    partFile.delete()
                    publishState(UpdateState.Failed("安装包 SHA-256 校验未通过，文件已损坏", release))
                    return@execute
                }

                if (targetApk.exists()) targetApk.delete()
                if (!partFile.renameTo(targetApk)) {
                    partFile.copyTo(targetApk, overwrite = true)
                    partFile.delete()
                }
                publishState(UpdateState.ReadyToInstall(release, targetApk))
                if (onReadyToInstall != null) {
                    mainHandler.post { onReadyToInstall(targetApk) }
                }
            } catch (e: Exception) {
                partFile.delete()
                if (downloadCancelled.get()) {
                    publishState(UpdateState.Available(release))
                } else {
                    publishState(UpdateState.Failed("下载中断：${e.localizedMessage ?: "网络异常"}", release))
                }
            } finally {
                activeDownloadCall.set(null)
            }
        }
    }

    /** 取消正在进行的 APK 下载。 */
    fun cancelDownload() {
        downloadCancelled.set(true)
        activeDownloadCall.getAndSet(null)?.cancel()
    }

    private fun fetchExpectedSha256(release: ReleaseInfo): String? {
        val url = release.sha256SumsUrl ?: return null
        if (!isTrustedDownloadUrl(url)) return null
        return runCatching {
            val req = Request.Builder()
                .url(url)
                .header("User-Agent", "anShot-Android/${BuildConfig.VERSION_NAME}")
                .build()
            downloadClient.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) return@runCatching null
                val text = resp.body?.string().orEmpty()
                parseSha256Sums(text, release.apkAssetName)
            }
        }.getOrNull()
    }

    private fun cachedApkFile(context: Context, release: ReleaseInfo): File {
        val dir = File(context.cacheDir, UPDATES_CACHE_DIR).apply { mkdirs() }
        val safeTag = release.releaseKey.replace(Regex("""[^A-Za-z0-9._-]"""), "_")
        return File(dir, "anShot-Sync-Android-$safeTag.apk")
    }

    /** 是否已获系统「允许安装未知来源应用」授权（Android 8.0+）。 */
    fun canInstallPackages(context: Context): Boolean {
        return runCatching { context.packageManager.canRequestPackageInstalls() }.getOrDefault(true)
    }

    /** 构造直达本应用「安装未知应用」开关页的 Intent。 */
    fun buildInstallPermissionSettingsIntent(context: Context): Intent {
        return Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${context.packageName}")
        )
    }

    /** 经由 FileProvider 调起系统包安装器覆盖安装 APK。 */
    fun buildInstallApkIntent(context: Context, apkFile: File): Intent {
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile
        )
        return Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
    }
}
