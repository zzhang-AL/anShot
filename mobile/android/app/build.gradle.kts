import java.io.File

plugins {
    id("com.android.application")
}

// 从仓库根目录 project.yml 读取统一版本号与构建号，保证全端单一事实源。
fun readProjectYmlValue(key: String): String? {
    val projectYml = rootProject.projectDir.parentFile?.parentFile?.resolve("project.yml") ?: return null
    if (!projectYml.isFile) return null
    val pattern = Regex("""^\s*${Regex.escape(key)}:\s*"([^"]+)"\s*$""")
    projectYml.useLines { lines ->
        for (raw in lines) {
            val match = pattern.find(raw)
            if (match != null) return match.groupValues[1].trim()
        }
    }
    return null
}

// 读取固定正式签名凭据：优先环境变量（CI Secrets），其次本机受保护的 ~/.anshot/android-signing.env。
fun resolveReleaseSigningParams(): Map<String, String> {
    val result = mutableMapOf<String, String>()
    val keys = listOf(
        "ANDROID_KEYSTORE_PATH",
        "ANDROID_KEYSTORE_PASSWORD",
        "ANDROID_KEY_ALIAS",
        "ANDROID_KEY_PASSWORD"
    )
    for (k in keys) {
        val envVal = System.getenv(k)?.trim()
        if (!envVal.isNullOrEmpty()) result[k] = envVal
    }
    if (result.size < keys.size) {
        val localEnv = File(System.getProperty("user.home"), ".anshot/android-signing.env")
        if (localEnv.isFile) {
            localEnv.forEachLine { raw ->
                val line = raw.trim()
                if (line.isEmpty() || line.startsWith("#")) return@forEachLine
                val idx = line.indexOf('=')
                if (idx > 0) {
                    val k = line.substring(0, idx).trim()
                    val v = line.substring(idx + 1).trim()
                    if (k in keys && v.isNotEmpty() && !result.containsKey(k)) {
                        result[k] = v
                    }
                }
            }
        }
    }
    return result
}

val resolvedVersionName: String =
    (project.findProperty("appVersionName") as? String)?.trim()?.takeIf { it.isNotEmpty() }
        ?: readProjectYmlValue("MARKETING_VERSION")
        ?: "1.1.4"

val resolvedVersionCode: Int =
    (project.findProperty("appVersionCode") as? String)?.trim()?.toIntOrNull()
        ?: readProjectYmlValue("CURRENT_PROJECT_VERSION")?.toIntOrNull()
        ?: 69

val releaseSigningParams = resolveReleaseSigningParams()
val releaseKeystoreFile = releaseSigningParams["ANDROID_KEYSTORE_PATH"]?.let { File(it) }
val hasValidReleaseKeystore =
    releaseKeystoreFile != null &&
        releaseKeystoreFile.isFile &&
        !releaseSigningParams["ANDROID_KEYSTORE_PASSWORD"].isNullOrEmpty() &&
        !releaseSigningParams["ANDROID_KEY_ALIAS"].isNullOrEmpty() &&
        !releaseSigningParams["ANDROID_KEY_PASSWORD"].isNullOrEmpty()

if (System.getenv("ANDROID_REQUIRE_RELEASE_SIGNING") == "true" && !hasValidReleaseKeystore) {
    throw GradleException("发布构建要求固定正式 Android 签名密钥，但未检测到有效的 ANDROID_KEYSTORE_* 配置。")
}

android {
    namespace = "com.anshot.sync"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.anshot.sync"
        minSdk = 26
        targetSdk = 36
        versionCode = resolvedVersionCode
        versionName = resolvedVersionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    buildFeatures {
        buildConfig = true
    }

    sourceSets {
        getByName("main") {
            // 直接复用仓库单一事实源 sync-server/web（约 120 KB），供手机内置局域网主机托管 /pair 引导页与官方快捷指令
            assets.directories.add("../../../sync-server/web")
        }
    }

    androidResources {
        // 仅保留中英文资源，剔除 AppCompat / Material / ZXing 内置的 70+ 种冗余多语言资源，减小 arsc 内存映射
        localeFilters += listOf("zh", "en")
    }

    signingConfigs {
        if (hasValidReleaseKeystore) {
            create("release") {
                storeFile = releaseKeystoreFile
                storePassword = releaseSigningParams.getValue("ANDROID_KEYSTORE_PASSWORD")
                keyAlias = releaseSigningParams.getValue("ANDROID_KEY_ALIAS")
                keyPassword = releaseSigningParams.getValue("ANDROID_KEY_PASSWORD")
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            signingConfig = if (hasValidReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    packaging {
        resources {
            excludes += setOf(
                "META-INF/INDEX.LIST",
                "META-INF/io.netty.versions.properties",
                "META-INF/DEPENDENCIES",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
                "META-INF/AL2.0",
                "META-INF/LGPL2.1",
                "META-INF/native-image/**",
                "META-INF/*.version",
                "DebugProbesKt.bin",
                "org/fusesource/jansi/**",
                "kotlin/*.kotlin_builtins",
                "kotlin/**/*.kotlin_builtins"
            )
        }
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.google.android.material:material:1.12.0")
    implementation("androidx.recyclerview:recyclerview:1.4.0")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    // 轻量协程嵌入式局域网 HTTP + RFC 6455 WebSocket 服务端（取代 1,731 行手写 Socket 解析）
    // 剔除桌面终端原生库 jansi（Windows DLL/macOS jnilib）、HOCON 配置文件解析器与全量 kotlin-reflect（纯代码配置路由无需反射）
    val ktorVersion = "3.1.3"
    implementation("io.ktor:ktor-server-core:$ktorVersion") {
        exclude(group = "org.fusesource.jansi")
        exclude(group = "com.typesafe", module = "config")
        exclude(group = "org.jetbrains.kotlin", module = "kotlin-reflect")
    }
    implementation("io.ktor:ktor-server-cio:$ktorVersion") {
        exclude(group = "org.fusesource.jansi")
        exclude(group = "com.typesafe", module = "config")
        exclude(group = "org.jetbrains.kotlin", module = "kotlin-reflect")
    }
    implementation("io.ktor:ktor-server-websockets:$ktorVersion") {
        exclude(group = "org.fusesource.jansi")
        exclude(group = "com.typesafe", module = "config")
        exclude(group = "org.jetbrains.kotlin", module = "kotlin-reflect")
    }

    // 现代 Camera2/CameraX 硬件连续相位对焦 + 点击对焦 + 捏合变焦，彻底取代老旧失焦的 Camera1 zxing-android-embedded
    val cameraXVersion = "1.4.2"
    implementation("androidx.camera:camera-core:$cameraXVersion")
    implementation("androidx.camera:camera-camera2:$cameraXVersion")
    implementation("androidx.camera:camera-lifecycle:$cameraXVersion")
    implementation("androidx.camera:camera-view:$cameraXVersion")
    implementation("com.google.zxing:core:3.5.3")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
