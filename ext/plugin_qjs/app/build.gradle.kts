plugins {
    id("dsplayer.plugin-convention")
}

android {
    namespace = "com.dsplayer.plugin.qjs"

    defaultConfig {
        applicationId = "com.zhulong.plugin.qjs"
        versionCode = 6
        // 插件升版本双处同步：必须与 assets/plugin.json 的 pluginVersion 一起改
        //（convention 的 checkPluginVersion task 强制校验）
        versionName = "1.0.5"
    }
}
