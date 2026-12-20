# 保留跨进程桥接使用的枚举名
-keepclassmembers enum com.anshot.sync.SyncEngine$PushStatus {
    public static **[] values();
    public static ** valueOf(java.lang.String);
}

# 保留 CameraX Camera2 默认提供者，避免 R8 误裁剪反射初始化入口
-keep class androidx.camera.camera2.Camera2Config$DefaultProvider { *; }
-keep class * implements androidx.camera.core.CameraXConfig$Provider { *; }
-keepclassmembers class * extends android.view.View {
    public <init>(android.content.Context);
    public <init>(android.content.Context, android.util.AttributeSet);
    public <init>(android.content.Context, android.util.AttributeSet, int);
}

# OkHttp / Okio / Ktor CIO 可选 JVM/平台依赖不触发 R8 告警
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn io.ktor.**
-dontwarn org.slf4j.**
-dontwarn kotlinx.coroutines.**
-dontwarn java.lang.management.**
-dontwarn sun.misc.**
-dontwarn javax.annotation.**
-dontwarn org.codehaus.mojo.animal_sniffer.**
-dontwarn org.conscrypt.**
-dontwarn org.bouncycastle.**
-dontwarn org.openjsse.**
# 已在 Android 剔除的桌面端 Ktor 可选依赖（jansi / HOCON / kotlin-reflect）
-dontwarn org.fusesource.jansi.**
-dontwarn com.typesafe.config.**
-dontwarn kotlin.reflect.jvm.**
-dontwarn kotlin.reflect.full.**

-keep class io.ktor.server.cio.** { *; }

# 彻底移除生产环境冗余调试日志调用
-assumenosideeffects class android.util.Log {
    public static int v(...);
    public static int d(...);
}
