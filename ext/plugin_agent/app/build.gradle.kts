plugins {
    id("dsplayer.plugin-convention")
}

android {
    namespace = "com.dsplayer.plugin.agent"

    defaultConfig {
        applicationId = "com.zhulong.plugin.agent"
        versionCode = 2
        // 插件升版本双处同步：必须与 assets/plugin.json 的 pluginVersion 一起改
        //（convention 的 checkPluginVersion task 强制校验）
        versionName = "1.1.0"
    }

    // Next.js 产物目录是 _next：AGP 默认 ignoreAssetsPattern 含 <dir>_*
    // （下划线开头目录被 aapt 忽略不打进 APK——真机实锤 404），覆盖去掉该段
    androidResources {
        ignoreAssetsPattern =
            "!.svn:!.git:!.gitignore:!.DS_Store:!*.scc:.*:!CVS:!thumbs.db:!picasa.ini:!*~"
    }
}

dsplayerPlugin {
    // 纯 Web 壳无原生代码，不声明 ABI 过滤（全 ABI 可装）
    abiFilters = emptyList()
}
