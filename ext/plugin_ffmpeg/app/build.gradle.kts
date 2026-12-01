plugins {
    id("dsplayer.plugin-convention")
}

android {
    namespace = "com.dsplayer.plugin.ffmpeg"

    defaultConfig {
        applicationId = "com.zhulong.plugin.ffmpeg"
        versionCode = 3
        // 插件升版本双处同步：必须与 assets/plugin.json 的 pluginVersion 一起改
        //（convention 的 checkPluginVersion task 强制校验）
        versionName = "1.0.2"
    }
}
