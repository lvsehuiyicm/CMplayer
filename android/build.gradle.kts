import org.jetbrains.kotlin.gradle.tasks.KotlinCompile

allprojects {
    repositories {
        // FongMi/media fork 构建产物（CI workflow 见 <media-fork>\.github\workflows\build-aar.yml）。
        // 必须排在 google() 之前：同坐标 androidx.media3:*:1.11.0 本地 repo 命中即整组走 fork，
        // 目录未就位时 404 自动回落 google() 官方版。
        maven { url = uri("$rootDir/../third_party/media3-fongmi-repo") }
        google()
        mavenCentral()
        // 2.2.49：sardine-android（WebDAV，jar 蜘蛛宿主库）在 jitpack 发布。
        maven { url = uri("https://jitpack.io") }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// 强制 Flutter 插件 compileSdk ≥ 36（wakelock_plus 等 AAR metadata 要求），
// 绕过 https://issuetracker.google.com/issues/199180389
subprojects {
    afterEvaluate {
        if (project.extensions.findByName("android") != null) {
            val androidExtension =
                project.extensions.getByName("android") as com.android.build.gradle.BaseExtension

            if (androidExtension.namespace == null) {
                androidExtension.namespace = project.group.toString()
            }

            // :catvod 自带 Java 21 语法（Prefers.java:77 的 switch 模式匹配），
            // 本模块自己定的是 21；根文件 afterEvaluate 跑在模块脚本之后，
            // 在此统一盖 17 会把 :catvod 的 21 盖掉，javac 仍拿 -source 17
            // （构建 #66 复现）。只对 :catvod 分流到 21，其余子工程保持 17；
            // 命名空间兜底、Kotlin jvmTarget、compileSdk 提升三项对 :catvod
            // 不变（它 compileSdk 已是 36、无 Kotlin 源码，均为空操作）。
            val javaVersion =
                if (project.name == "catvod") JavaVersion.VERSION_21
                else JavaVersion.VERSION_17
            androidExtension.compileOptions {
                sourceCompatibility = javaVersion
                targetCompatibility = javaVersion
            }

            project.tasks.withType<KotlinCompile>().configureEach {
                compilerOptions {
                    jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
                }
            }

            val pluginCompileSdkStr = androidExtension.compileSdkVersion
            val pluginCompileSdk = pluginCompileSdkStr
                ?.removePrefix("android-")
                ?.toIntOrNull()
            if (pluginCompileSdk != null && pluginCompileSdk < 36) {
                project.logger.error(
                    "Warning: Overriding compileSdk version in Flutter plugin: ${project.name} " +
                            "from $pluginCompileSdk to 36.\n"
                )
                androidExtension.setCompileSdkVersion(36)
            }
        }
    }
}

subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
