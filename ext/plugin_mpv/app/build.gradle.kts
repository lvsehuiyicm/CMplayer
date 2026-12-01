plugins {
    id("dsplayer.plugin-convention")
}

android {
    namespace = "com.dsplayer.plugin.mpv"

    defaultConfig {
        applicationId = "com.zhulong.plugin.mpv"
        versionCode = 6
        // 插件升版本双处同步：必须与 assets/plugin.json 的 pluginVersion 一起改
        //（convention 的 checkPluginVersion task 强制校验）
        // 1.0.2：libmpv 重编入 ff_dash_demuxer（DASH/MPD 原生播放，CI 构建含 libxml2）
        versionName = "1.0.2"
    }
}

dsplayerPlugin {
    // 唯一 ABI 例外：追加 x86_64 供模拟器播放测试（jniLibs 已有现成 x86_64 so）。
    // 前提是宿主进程本身跑在 x86_64（如 Android Studio x86_64 AVD 装宿主 x86_64
    // split 包）；houdini 转译环境（雷电等，宿主进程 arm64）dlopen x86_64 so 报
    // e_machine: 62 必拒，不靠转译救。基线 arm64-v8a 来自 convention。
    abiFilters = listOf("arm64-v8a", "x86_64")
}
