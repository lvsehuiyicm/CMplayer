// AGP 9 新 DSL：android { } 旧扩展入口（BaseAppModuleExtension）已弃用且为 error 级，
// 改用 configure<ApplicationExtension>（AGP 9.0 release notes「The `android` DSL
// classes now only implement the new public interfaces」）。
import com.android.build.api.dsl.ApplicationExtension

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    // Stage 5d 起 py 引擎内置：Chaquopy 随主程序构建（原 ext/plugin_python 工程，
    // 版本钉 17.0.0；插件 marker 在 Maven Central，见其 settings 注释）
    id("com.chaquo.python") version "17.0.0"
}

// 2.2.49 起 hierynomus（smbj + asn-one）是 jar 蜘蛛的宿主库（蜘蛛
// 走 SMB 时按原名解析），由 :catvod 显式声明。此前这里有一条
// configurations.all exclude(group = "com.hierynomus")，是当年为
// 砍 media3-datasource 传递挂的 SMB 栈死重加的——它把 :catvod 的
// smbj/asn-one 一并排除了，2.2.49 前两包 dex 里 hierynomus 定义类
// 为 0（check-build-171 定义类实查 FAIL 实锤）。本版删掉排除：
// smbj 进包后 media3 的 Smb* 数据源类也能正常链接（smb:// 播放
// 顺带可用），bcprov 体积代价接受（蜘蛛宿主库完整性优先）。

// Stage 5c 起 IJK 内置：桥实现类 IjkKernelBridge 已搬进主程序
// （android/app/src/main/kotlin/com/dsplayer/plugin/ijk/），native 库
// 来自这两条 Maven 依赖（坐标取自原插件工程，io.github.carguo 命名空间；
// PLAN §7.4 表里写的 com.github.gsyvideoplayer 开头是错的）。gsyijkjava
// = Java 类（tv.danmaku.ijk.media.player，无 so）；gsyvideoplayer-ex_so
// = 预编 so 载体（libijkffmpeg/libijkplayer/libijksdl，5 ABI——构建后
// 检查 APK 里是否只有 arm64-v8a 的 so）。
dependencies {
    implementation("io.github.carguo:gsyijkjava:1.0.0")
    implementation("io.github.carguo:gsyvideoplayer-ex_so:13.2.1")
    // J1 jar 加载：TVBox spider 运行时支持库（:catvod 模块，FongMi fork 原样搬入）。
    implementation(project(":catvod"))
    // 2.2.42 蜘蛛原生弹窗接回：qrcode 字段是待编码文本，本机用 ZXing
    // 生成二维码位图（只用 core 的 MultiFormatWriter；2.2.38 删过）。
    implementation("com.google.zxing:core:3.5.3")
    // 2.2.49 蜘蛛宿主库补齐（版本与 FongMi fork 一致）：配置中心的
    // 网盘开关/线路开关等框是蜘蛛自己用宿主界面画的（2.2.48 真机
    // trace 全程零 dialog 记录），画开关要 MaterialSwitch、弹框要
    // Material/AppCompat 主题——此前没装 material/appcompat、主题是
    // 原生 Theme.Light，开关画不出来只剩纯行。jsoup/snakeyaml 是
    // 蜘蛛载荷按原名解析的宿主库（snakeyaml LoaderOptions 在 2.2.48
    // 真机 trace 实锤 NOT-FOUND）。整包 keep 见 proguard-rules.pro；
    // 主题见 styles.xml NormalTheme（Material3 DayNight）。
    implementation("com.google.android.material:material:1.14.0")
    implementation("androidx.appcompat:appcompat:1.8.0")
    implementation("org.jsoup:jsoup:1.23.2")
    implementation("org.yaml:snakeyaml:2.2")
    // 3.0.3：Exo DASH 清单解析要 XmlPullParserFactory 实现——包内无
    // kxml2 时 DashManifestParser 抛「Couldn't create
    // XmlPullParserFactory instance」，哔哩 jar 源 DASH 播放全灭
    //（trace_18 实锤）。kxml2 自带 META-INF/services 注册
    // org.kxml2.io.KXmlParser，keep 见 proguard-rules.pro。
    implementation("net.sf.kxml:kxml2:2.3.0")
}

// 3.0.3 构建修正：sardine-android 传递带入 xpp3，与 kxml2 同含
// org.xmlpull.v1.* 四个类，checkReleaseDuplicateClasses 拦截
//（Build #227 实锤）。两库提供同一套 XmlPullParser API，统一用
// kxml2（Exo DASH 的标准搭配，服务注册齐全），排除 xpp3。
configurations.configureEach {
    exclude(group = "xpp3", module = "xpp3")
}
    // J1 jar 加载：:catvod 的 Download.java 用了 java.time / java.nio.file
    //（API 26+），minSdk 24 必须脱糖（与 :catvod 模块同开）。
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs_nio:2.1.5")
}


// DsPlayer Open 为 1.0.0 后继版：release 必须与已发布的 1.0.0（v1.0.0，用
// debug keystore 签名）**同签名**，否则老用户无法覆盖升级。故 release 恒用
// debug keystore（本地 ~/.android/debug.keystore，指纹 b08bbcbf…77d），
// 不引入独立 release keystore——open 版无授权校验，签名无安全意义，维护
// 可覆盖升级优先。这样任何构建环境（有没有 key.properties）签名都一致。

configure<ApplicationExtension> {
    namespace = "com.dsplayer.ds_player"
    compileSdk = 36

    // 不定义自定义 release signingConfig：release 一律用系统默认 debug
    // keystore 签名（见 buildTypes.release 的 signingConfig）。

    // Stage 5b 起 MPV 内置：media_kit 的 libmpv.so /
    // libmedia_kit_native_event_loop.so 不再剔除——依赖 AAR 自带的 so 随主程序
    // 打包（方案 A：只从 excludes 删这两行，不拷插件的 jniLibs，避免与 AAR
    // 重复冲突；CI 构建后检查 APK 里有 lib/arm64-v8a/libmpv.so 即证实）。
    // Stage 5c 起 FFmpeg 也内置：media3-decoder-ffmpeg AAR 自带的 8 个 so
    // （libavcodec/avformat/avutil/swscale/swresample/avfilter/avdevice/
    // libffmpegJNI）不再剔除，随主程序打包（方案 A 同理）。libc++_shared.so
    // 不在 AAR 里，随主程序 jniLibs 拷入一份（见
    // android/app/src/main/jniLibs/arm64-v8a/libc++_shared.so，原 FFmpeg
    // 插件 jniLibs 的副本——libavcodec.so 动态依赖它，缺它
    // UnsatisfiedLinkError；Flutter 引擎不自带该文件）。
    // 例外：libmediakitandroidhelper.so 是 JNI 库（MediaKitAndroidHelper 静态块
    // System.loadLibrary），跨包 dlopen 无法向 JVM 注册 native 方法，必须随本体打包。
    packaging {
        jniLibs {
            // so 压缩存储（默认 extractNativeLibs=false 不压缩对齐，libflutter/
            // libapp 合计 ~19MB 原样占体积）；安装时系统解压，加载性能无可感知
            // 差异，分发体积近乎减半
            useLegacyPackaging = true
            excludes += setOf(
                // drpy3 源运行时（hosts/fjs/APK接入指南.md §2 方式 A）：fjs 引擎
                // so 由「fjs 插件 APK」跨包 dlopen 提供（同 plugin_qjs 模式），
                // 本体仅保留 frb Dart 层（零 native 体积）。桌面 Windows 不走
                // 此剔除，fjs.dll 由 cargokit 正常编入 exe 目录。
                "**/libfjs.so",
            )
        }
    }
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // J1 jar 加载：:catvod 的 Download.java 用了 java.time / java.nio.file
        //（API 26+），minSdk 24 必须脱糖（与 :catvod 模块同开）。
        // AGP 9 新 DSL：旧属性名（不带 is 前缀）已无法解析，
        // 新 DSL 的 CompileOptions 属性是 isCoreLibraryDesugaringEnabled。
        isCoreLibraryDesugaringEnabled = true
    }

    // 资源语言限定（docs/infra/APK-SIZE-20MB.md §4.3 微优化）
    // AGP 9 新 DSL：defaultConfig 里的旧语言限定写法已弃用，改用
    // androidResources.localeFilters（行为不变：只留 zh/en）。
    androidResources {
        localeFilters += setOf("zh", "en")
    }

    defaultConfig {
        // 身份 = 2.0.0 CMplayer 全新应用：包名 com.cmplayer.tv，与旧版
        // com.zhulong.tv 不同 ⇒ 老用户须卸载旧版重装，应用内数据不保留
        // （/sdcard/cmplayer 下的源文件还在，重导即可）；签名仍用同一把
        // debug keystore（指纹不变）。
        // namespace 保持 com.dsplayer.ds_player 不动（Kotlin 目录/插件桥同包名）。
        applicationId = "com.cmplayer.tv"
        // minSdk/targetSdk 显式钉死，不随 Flutter SDK 漂移（flutter.minSdkVersion=24）
        minSdk = 24
        // targetSdk 28：为「端内执行插件」（app 数据目录 dlopen/exec 下载的二进制/脚本引擎）
        // 保留能力——Android 10 (API 29) 起 W^X 限制按 targetSdk >= 29 生效，targetSdk 28
        // 在新系统上仍可 exec/dlopen 应用数据目录内的文件。
        // compileSdk 仍随插件生态要求保持 36（见 android/build.gradle.kts subprojects 补丁）。
        // 代价：非 Play 渠道分发无 35 门槛；新系统上大屏兼容模式（letterbox）。
        targetSdk = 28
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 只留 arm64-v8a：Flutter 引擎、MPV、QJS、host jniLibs 全是 arm64；
        // IJK 的 ex_so AAR 自带 5 个 ABI，不加这行会把 armeabi-v7a/x86_64
        // 的 IJK/FFmpeg so 也打进包（白白变大，armeabi-v7a 的 FFmpeg
        // 还缺 libc++_shared.so）。32 位机本来也装不了这个包（引擎无 32 位 so）。
        ndk {
            // Flutter 3.35+ 起 Flutter Gradle Plugin 会先把 abiFilters 预填成
            // {armeabi-v7a, arm64-v8a, x86_64}，直接 += 是空操作（arm64 已在集合里）。
            // 必须先 clear 再 addAll（Flutter 官方 breaking-change 文档 Option 2 原样写法）。
            // 5d 起还是构建前提：Chaquopy 的 Python 3.12 不支持 armeabi-v7a，
            // abiFilters 里留着它，Gradle 配置期就报 "Python 3.12 is not available
            // for the ABI 'armeabi-v7a'"，编不出来。
            abiFilters.clear()
            abiFilters.addAll(listOf("arm64-v8a"))
        }
    }

    buildTypes {
        debug {
            // debug 独立包名：与 release 数据隔离——flutter run/覆盖安装时
            // debug(versionCode 无 ABI 偏移) 对 release 拆分包是「降级」，
            // 会触发卸载清数据；隔离后互不影响
            applicationIdSuffix = ".debug"
        }
        release {
            // **恒用 debug keystore 签名**（与已发布的 1.0.0 v1.0.0 同款，
            // `signingConfigs.getByName("debug")`），任何构建环境签名一致
            // ⇒ 老用户从 1.0.0 覆盖升级不受签名阻碍。open 版无授权校验，
            // 不引入独立 release keystore（签名仅用于可覆盖升级一致性）。
            signingConfig = signingConfigs.getByName("debug")
            // R8 full + 资源收缩（docs/infra/APK-SIZE-20MB.md §4.3）
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    lint {
        // 非 Play 渠道分发（Releases 侧载），targetSdk 28 为端内插件执行能力
        // 预留（docs/plugin/PLUGIN-DESIGN.md §六），忽略 Play 的 targetSdk 过期检查
        disable += "ExpiredTargetSdkVersion"
    }

    // AGP 9 默认关闭 AIDL 编译：Python 爬虫插件桥的 IPySpiderService.aidl
    // 依赖它生成 Stub（docs/plugin/PY-PLUGIN-DESIGN.md §6.1）
    buildFeatures {
        aidl = true
    }
}

// Stage 5d 起 py 引擎内置（原 ext/plugin_python/app/build.gradle.kts 的
// chaquopy 块原样搬入）：Python 3.12 + pip 9 个包；jsonpath 用
// android/app/wheels/ 下的本地预构建 wheel（--find-links 指 ${projectDir}/wheels，
// projectDir 在此即 android/app）。buildPython 取 CHAQUOPY_PYTHON 环境变量，
// 未设则用系统 python3.12（CI 见 build.yml 说明）。
chaquopy {
    defaultConfig {
        version = "3.12"
        // Python 3.12（17.0.0 硬性要求主次版本一致；CI 用 3.12.16）
        buildPython(System.getenv("CHAQUOPY_PYTHON") ?: "python3.12")
        pip {
            // 国内镜像加速纯 Python 包（清华源实测包下载 403，换阿里源）；
            // lxml/pycryptodome 的 Android wheel 只在 chaquo 官方仓库
            // （docs/plugin/PY-PLUGIN-DESIGN.md §3.1 镜像边界）
            options("--index-url", "https://mirrors.aliyun.com/pypi/simple/")
            options("--extra-index-url", "https://chaquo.com/pypi-13.1/")
            // jsonpath 在 PyPI 从未发过 wheel 且 chaquo 仓库无构建（404 实测），
            // 17.0.0 强制 --only-binary 下唯一出路：构建机预构建 universal wheel
            // 放 wheels/ 本地消费（jsonpath-0.82.2-py3-none-any.whl，纯 py 永久可用）
            options("--find-links", "${projectDir}/wheels")
            install("requests")
            install("lxml")
            install("pycryptodome")
            install("pyquery")
            // bs4 纯 Python，PyPI/阿里源有 universal wheel，无需进 wheels/ 预构建
            install("beautifulsoup4")
            install("jsonpath")
            install("json5")
            install("jinja2")
            install("cachetools")
        }
        // 源脚本以真实文件形态 import base.*（§四 _load_module_from_file）
        extractPackages("base")
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
