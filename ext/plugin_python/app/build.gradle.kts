plugins {
    id("com.android.application")
    id("com.chaquo.python")
}

android {
    namespace = "com.dsplayer.plugin.python"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.dsplayer.plugin.python"
        minSdk = 24
        // targetSdk 28（docs/plugin/PY-PLUGIN-DESIGN.md §3.1）：①Android 12+ 前台服务后台
        // 启动限制按 targetSdk≥31 生效，被本体 bind 冷启动时 onCreate 调
        // startForeground 必须无障碍；②侧载分发无 Play 政策压力，与本体对齐；
        // ③legacy storage 视图因零存储权限声明而无效——勿据此添加存储权限
        // （铁律见 docs/plugin/PY-FS-GUARD-DESIGN.md §三·P0）。连带免掉 specialUse 类型。
        targetSdk = 28
        versionCode = 24
        versionName = "1.2.2"

        ndk {
            // Python 3.12 起仅 64 位，插件单出 arm64 包（真机目标 ABI）
            abiFilters += listOf("arm64-v8a")
        }
    }

    // AGP 9 默认关闭 AIDL 编译（IPySpiderService Stub 生成依赖它）
    buildFeatures {
        aidl = true
    }

    lint {
        // 侧载分发 + targetSdk 28（FGS 启动限制规避），无 Play 政策压力
        disable += "ExpiredTargetSdkVersion"
    }

    signingConfigs {
        create("release") {
            // 本机 debug keystore 签名（同 plugin_mpv：插件包与本体签名无需一致）
            val home = System.getenv("USERPROFILE") ?: System.getProperty("user.home")
            val ks = home + "/.android/debug.keystore"
            storeFile = file(ks)
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildTypes {
        release {
            // 混淆 + 资源收缩：Chaquopy 自带 consumer proguard 规则保运行时反射；
            // AIDL Stub/插件入口由 proguard-rules.pro 双保险 keep
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            signingConfig = signingConfigs.getByName("release")
        }
    }

    packaging {
        // so 压缩存储（同 plugin_mpv 范式）：libpython3.12.so 安装时系统解压，
        // 分发体积显著下降
        jniLibs.useLegacyPackaging = true
    }
}

chaquopy {
    defaultConfig {
        version = "3.12"
        // Windows 构建机钉 Python 3.12（17.0.0 硬性要求主次版本一致；本机已验证 3.12.3）
        // CI (Linux) 用 CHAQUOPY_PYTHON 环境变量；本地 Windows 构建机沿用原来的路径.
        buildPython(System.getenv("CHAQUOPY_PYTHON") ?: "D:/Program Files/Python312/python.exe")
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
