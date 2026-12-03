// :catvod —— TVBox spider 运行时支持库（J1 jar 加载）。
// 来源：FongMi fork 的 :catvod 模块原样搬入（GPL-3.0，与本仓同许可证），
// 54 个 .java 未改一字；只有本文件按本仓 Gradle（Kotlin DSL、AGP 9.1.0）
// 重写——fork 的 Groovy build.gradle 用的 libs.* 版本目录本仓没有。
// 依赖版本与 fork 的 gradle/libs.versions.toml 一致；其中 brotli /
// sardine / smbj / zxing / startup / juniversalchardet 在 fork 里声明了
// 但没有任何源码 import，本模块不声明。
// 唯一例外 okhttp：fork 用 5.5.0（其 compileSdk 是 37），本仓 compileSdk
// 钉 36 + AGP 9.1.0（最高推荐 36），5.5.0 的 okhttp-android AAR 元数据
// 要求 minCompileSdk=37（构建 #67 的 :app:checkReleaseAarMetadata 失败）。
// 改用 5.4.0：同为 5.x（catvod 用的 OkHttp.VERSION 等 5.x API 都在），
// 其 AAR 元数据 minCompileSdk=36（Maven Central 实测），正好贴合本仓。
// AGP 9 新 DSL：android { } 旧扩展入口已弃用且为 error 级，改用
// configure<LibraryExtension>（与 app 模块同款修法）。
import com.android.build.api.dsl.LibraryExtension

plugins {
    id("com.android.library")
}

configure<LibraryExtension> {
    namespace = "com.github.catvod.crawler"
    compileSdk = 36

    defaultConfig {
        minSdk = 24
        // 消费方 proguard 规则：jar 爬虫只在运行时经 DexClassLoader 反射
        // 触达 catvod 类，R8 静态看不到引用会整包裁掉；consumer-rules.pro
        // 整包 keep（fork 原样）。
        consumerProguardFiles("consumer-rules.pro")
    }

    compileOptions {
        // J1 搬入时照 app 模块抄了 17，但 FongMi 原版 catvod 模块自己就是
        // 21（fork 的 catvod/build.gradle：source/targetCompatibility 均为
        // VERSION_21；Prefers.java:77 的 switch 模式匹配需要 -source 21）。
        // 只升本模块，app 模块保持 17 不动；CI 用 JDK 24，编 21 没问题。
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
        // Download.java 用了 java.time / java.nio.file（API 26+），minSdk 24
        // 必须脱糖；与 app 模块同开（fork 的 catvod 模块也开着）。
        // AGP 9 新 DSL：旧属性名（不带 is 前缀）已无法解析，
        // 新 DSL 的 CompileOptions 属性是 isCoreLibraryDesugaringEnabled。
        isCoreLibraryDesugaringEnabled = true
    }
}

dependencies {
    api("androidx.annotation:annotation:1.11.0")
    api("androidx.collection:collection:1.4.0")
    api("androidx.core:core:1.16.0")
    api("androidx.preference:preference:1.2.1")
    api("com.google.code.gson:gson:2.14.0")
    api("com.google.guava:guava:33.7.2-android")
    api("com.orhanobut:logger:2.2.0")
    api("com.squareup.okhttp3:okhttp:5.4.0")
    api("com.squareup.okhttp3:okhttp-dnsoverhttps:5.4.0")
    api("com.squareup.okhttp3:logging-interceptor:5.4.0")
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs_nio:2.1.5")
}
