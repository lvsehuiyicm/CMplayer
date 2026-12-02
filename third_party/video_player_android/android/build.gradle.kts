group = "io.flutter.plugins.videoplayer"
version = "1.0-SNAPSHOT"

buildscript {
    val kotlinVersion = "2.3.0"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:8.13.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}
// FongMi fork 的 media3-datasource 拖入的 SMB 播放栈（smbj/bcprov，~1.2MB 死重）
// 由宿主 app 工程的 configurations.all exclude(group="com.hierynomus") 剔除——
// 本子工程的排除规则不传播到宿主解析树（实测无效），勿在此重复声明。

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

android {
    namespace = "io.flutter.plugins.videoplayer"
    compileSdk = flutter.compileSdkVersion

    defaultConfig {
        minSdk = 24
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    lint {
        checkAllWarnings = true
        warningsAsErrors = true
        disable.addAll(setOf("AndroidGradlePluginVersion", "InvalidPackage", "GradleDependency", "NewerVersionAvailable"))
        baseline = file("lint-baseline.xml")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    dependencies {
        val exoplayerVersion = "1.11.0"
        // androidx.media3 已切换为 FongMi/media fork（release-1.11.0-fongmi 分支，官方 1.11.0 + 82
        // 纯增量提交：FFmpeg 音/视频软解、DTS 全家/Dolby Vision/AV3A、容器与字幕增强）。
        // 坐标不变，解析由 DsPlayer android/build.gradle.kts allprojects 里的本地 maven repo
        // third_party/media3-fongmi-repo（排 google() 之前）命中 fork 版；CI 构建 workflow 在
        // <media-fork>\.github\workflows\build-aar.yml（hjdhnx/media fork）。
        implementation("androidx.media3:media3-exoplayer:${exoplayerVersion}")
        implementation("androidx.media3:media3-exoplayer-hls:${exoplayerVersion}")
        implementation("androidx.media3:media3-exoplayer-dash:${exoplayerVersion}")
        implementation("androidx.media3:media3-exoplayer-rtsp:${exoplayerVersion}")
        implementation("androidx.media3:media3-exoplayer-smoothstreaming:${exoplayerVersion}")
        // FFmpeg 软解扩展（FongMi fork 魔改：音频 + 视频 renderer，AC3/DTS/AV1/AVS3/Dolby Vision）。
        // 仅 classes 进 dex；libffmpegJNI + ffmpeg 库 so 由 AAR 自带、随主程序打包
        // （Stage 5c 起内置，不再剔除），FfmpegDecoderLoader 从主程序
        // nativeLibraryDir 按依赖序 System.load——加载失败时
        // FfmpegLibrary.isAvailable() 返回 false，DefaultRenderersFactory
        // 的反射挂载自动空转，回落官方 MediaCodec 路径。
        implementation("androidx.media3:media3-decoder-ffmpeg:${exoplayerVersion}")
        // RTMP 拉流客户端（老 ExoPlayer 官方 rtmp 扩展同源，maven central 预编译
        // aar 含 librtmp so）——RtmpDataSource 仅在 rtmp/rtmps scheme 分流时挂载，
        // http/https/HLS/DASH 路径零接触
        implementation("io.antmedia:rtmp-client:3.2.0")
        testImplementation("junit:junit:4.13.2")
        testImplementation("androidx.test:core:1.7.0")
        testImplementation("org.mockito:mockito-core:5.23.0")
        testImplementation("org.robolectric:robolectric:4.16")
        testImplementation("androidx.media3:media3-test-utils:${exoplayerVersion}")
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
            isReturnDefaultValues = true
            all {
                it.outputs.upToDateWhen { false }
                it.testLogging {
                    events("passed", "skipped", "failed", "standardOut", "standardError")
                    showStandardStreams = true
                }
                // The org.gradle.jvmargs property that may be set in gradle.properties does not impact
                // the Java heap size when running the Android unit tests. The following property here
                // sets the heap size to a size large enough to run the robolectric tests across
                // multiple SDK levels.
                it.jvmArgs("-Xmx4G")
            }
        }
    }
}
