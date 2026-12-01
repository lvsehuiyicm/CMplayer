plugins {
    id("dsplayer.plugin-convention")
}

android {
    namespace = "com.dsplayer.plugin.ijk"

    defaultConfig {
        applicationId = "com.zhulong.plugin.ijk"
        versionCode = 3
        // 插件升版本双处同步：必须与 assets/plugin.json 的 pluginVersion 一起改
        //（convention 的 checkPluginVersion task 强制校验）
        // 1.0.0：首个版本——桥接式内核插件（DexClassLoader 同进程桥接，
        // docs/player/BRIDGE-KERNEL-DESIGN.md），承载 CarGuo 修正版 ijkplayer
        // 1.0.2：桥 options 透传 FORMAT 类 setOption——protocol_whitelist
        // 放行 rtmp 系直播协议（ffmpeg 编译白名单默认不含，真机黑屏实锤）
        versionName = "1.0.2"
        // ABI 必须在本工程显式声明：so 来自依赖 AAR（非工程 jniLibs），
        // convention 的 afterEvaluate abiFilters 注入对此不生效（实锤——
        // 缺此行产物带全 5 ABI；mpv 未踩中是因其 so 在工程 jniLibs 内）
        ndk {
            abiFilters.add("arm64-v8a")
        }
    }
}

dependencies {
    // CarGuo 修正版 ijkplayer（HTTPS/16K page size/NDK r22，io.github.carguo）：
    // gsyijkjava = tv.danmaku.ijk.media.player Java 类（无 so、零外部依赖）；
    // ex_so = 预编 so 载体（libijkffmpeg/libijkplayer/libijksdl，5 ABI，构建期
    // 被 convention 的 abiFilters 基线过滤到 arm64-v8a）
    implementation("io.github.carguo:gsyijkjava:1.0.0")
    implementation("io.github.carguo:gsyvideoplayer-ex_so:13.2.1")
}
