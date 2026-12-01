package com.dsplayer.ds_player

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import java.security.MessageDigest

/**
 * 插件包签名校验（2026-10-22 外部 2.1.9 报告 §1「插件劫持」修复）。
 *
 * ## 为什么必须有
 * 插件 so 由 `System.load` / `PathClassLoader` 加载进**主进程**，与本体同 uid、
 * 同 SELinux 域。此前的判定条件只有 `getPackageInfo(pkg, 0)`——包存在即可信。
 * 也就是说：任何人装一个包名为 `com.zhulong.plugin.ffmpeg` 的 APK（任意签名），
 * 他的 so 就会被链进本项目进程，在 `JNI_OnLoad` 里继承本体的全部权限
 * （网络 / 全部文件 / 悬浮窗 / 安装包），直接读私有目录里的授权码原文。
 *
 * ## 信任模型（2026-10-22 第二版：不能破坏三方插件生态）
 * 判定三级，**任一命中即放行**：
 * 1. **钉死证书**（[PINNED]）：官方插件与本机 debug 构建；
 * 2. **用户装机时记录的证书**（TOFU，见 [recordFromApk]）：凡经过本应用
 *    安装链（插件市场 / 导入插件包）装上的 APK，在拉起系统安装器**之前**
 *    读取该 APK 文件的签名证书并记进 `pkg → certs`。用户主动点「安装」
 *    就是一次显式授权，三方作者用自己的 keystore 签也能正常跑，零额外操作；
 * 3. 其余 → 拒绝（[Verdict.FOREIGN]）。
 *
 * 为什么不是「只认官方证书」：那会让三方插件包（各自 keystore 签名）全部
 * 失效——插件市场/二进制插件体系是产品能力，不能为安全一刀切掉。
 *
 * 为什么不是「只按包名白名单」：报告已实测冒充包能装上并抢占同一个包名，
 * 包名本身不构成任何证明。
 *
 * ⚠️ 换开发机（`~/.android/debug.keystore` 重新生成）后必须重编插件并更新
 * [PINNED]，否则插件会被判不可信。日志 `[plugin-trust] reject` 是唯一线索。
 * 同步守卫：`test/plugin_trust_pins_test.dart` 断言 [PINNED] 与
 * `lib/services/asset_pack.dart` 的证书常量逐字一致（防单边改动）。
 */
object PluginTrust {
    private const val TAG = "plugin-trust"
    private const val PREFS = "dsplayer_plugin_trust"

    /**
     * 允许加载的插件签名证书 SHA-256（小写 hex，无冒号）。
     *
     * 该值不是秘密：就是本 APK 自己的证书（xu 的 keystore，CN=烛龙）。
     * 放在 dex 里不带出新的可攻击面。
     */
    private val PINNED = setOf(
        // 烛龙签名（xu 的 keystore，CN=烛龙；主程序与插件同签）
        "b08bbcbf6a694b39bfeca8caf02619bbb0b8b726ebbc42564b74af478975677d",
    )

    /**
     * 判定结果。ABSENT 与 FOREIGN 必须分开：前者是「没装」，后者是「装了但
     * 签名未获信任」——UI 文案与处置完全不同（后者要给用户「信任并启用」的
     * 出口，否则三方包装了用不了且无从恢复）。
     */
    enum class Verdict { OK, FOREIGN, ABSENT }

    /** 校验 [pkg] 是否可信。用于诊断/日志，加载路径用 [isTrusted]。 */
    fun verify(ctx: Context, pkg: String): Verdict {
        val info = installedInfo(ctx, pkg) ?: return Verdict.ABSENT
        val certs = certsOf(info) ?: return Verdict.ABSENT
        if (certs.any { it in PINNED }) return Verdict.OK
        val recorded = recordedCerts(ctx, pkg)
        if (recorded.isNotEmpty() && certs.all { it in recorded }) {
            return Verdict.OK
        }
        android.util.Log.w(
            TAG,
            "reject pkg=$pkg certs=$certs（既非官方签名，也未经本应用装机记录）",
        )
        return Verdict.FOREIGN
    }

    /** 加载路径的单一判据（`System.load` / `PathClassLoader` / `bindService` 之前必须调用）。 */
    fun isTrusted(ctx: Context, pkg: String): Boolean = verify(ctx, pkg) == Verdict.OK

    /** 该包当前安装版本的证书（诊断/UI 展示用；未装返回空集）。 */
    fun installedCerts(ctx: Context, pkg: String): Set<String> =
        installedInfo(ctx, pkg)?.let { certsOf(it) } ?: emptySet()

    // ---- TOFU 信任记录（pkg → 已授权证书集）----

    private fun keyOf(pkg: String) = "pkg:$pkg"

    fun recordedCerts(ctx: Context, pkg: String): Set<String> =
        prefs(ctx).getStringSet(keyOf(pkg), null)
            ?.mapTo(mutableSetOf()) { it.lowercase() }
            ?: emptySet()

    /**
     * 记录「用户已授权该包由这些证书签名」。
     *
     * 语义是**按包绑定**而不是「全局信任某证书」：三方作者的证书只对用户
     * 亲手装过的那几个包生效，不能用来给别的包（如冒充的官方插件）背书。
     */
    fun record(ctx: Context, pkg: String, certs: Set<String>): Boolean {
        if (pkg.isEmpty() || certs.isEmpty()) return false
        val lower = certs.mapTo(mutableSetOf()) { it.lowercase() }
        return prefs(ctx).edit()
            .putStringSet(keyOf(pkg), lower)
            .commit()
            .also { ok ->
                android.util.Log.i(TAG, "record pkg=$pkg certs=$lower ok=$ok")
            }
    }

    /** 信任当前**已安装**的版本（用户在插件中心点了「信任并启用」）。 */
    fun recordInstalled(ctx: Context, pkg: String): Boolean {
        val certs = installedCerts(ctx, pkg)
        if (certs.isEmpty()) return false
        return record(ctx, pkg, certs)
    }

    /**
     * 在**拉起系统安装器之前**从 APK 文件读取 (包名, 证书) 并记录。
     *
     * 这是三方插件的零摩擦入口：所有经过本应用的 APK 安装最终都走
     * `MainActivity.installApkFromCache`，在这里读 APK 归档信息即可拿到
     * **用户即将安装的那个文件**的证书——与安装后的实际签名必然一致
     * （Android 安装器强制签名与更新一致性）。
     *
     * 返回记录的包名；解析失败返回 null（此时不记录，装完后加载会被拒，
     * 用户可在插件中心点「信任」）。
     */
    fun recordFromApk(ctx: Context, path: String): String? {
        val info = archiveInfo(ctx, path) ?: return null
        val pkg = info.packageName ?: return null
        val certs = certsOf(info) ?: return null
        if (certs.isEmpty()) return null
        // 官方卡片已覆盖的情况不必写库（省一次 commit）
        if (certs.any { it in PINNED }) return pkg
        record(ctx, pkg, certs)
        return pkg
    }

    /** 清掉某包的信任记录（卸载/排查用）。 */
    fun forget(ctx: Context, pkg: String) {
        prefs(ctx).edit().remove(keyOf(pkg)).commit()
    }

    // ---- 底层 ----

    private fun prefs(ctx: Context) =
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun installedInfo(ctx: Context, pkg: String): PackageInfo? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            ctx.packageManager.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            ctx.packageManager.getPackageInfo(pkg, PackageManager.GET_SIGNATURES)
        }
    } catch (_: Exception) {
        null
    }

    private fun archiveInfo(ctx: Context, path: String): PackageInfo? = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            ctx.packageManager.getPackageArchiveInfo(
                path, PackageManager.GET_SIGNING_CERTIFICATES,
            )
        } else {
            @Suppress("DEPRECATION")
            ctx.packageManager.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES)
        }
    } catch (_: Exception) {
        null
    }

    private fun certsOf(info: PackageInfo): Set<String>? {
        val signers = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else {
            @Suppress("DEPRECATION")
            info.signatures
        } ?: return null
        if (signers.isEmpty()) return null
        return signers.mapTo(mutableSetOf()) { sha256Hex(it.toByteArray()) }
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it) }
}
