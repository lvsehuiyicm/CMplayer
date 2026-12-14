package com.dsplayer.ds_player

import android.app.Activity
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 通用文件/目录选择桥（MethodChannel 'com.dsplayer/path_picker'）：
 * SAF OPEN_DOCUMENT / OPEN_DOCUMENT_TREE 的统一原生通道，Dart 侧入口是
 * services/path_picker.dart 的 [PathPicker]。
 *
 * 2026-10-03 自 PyPluginBridge 归位（历史错位：通道最早因服务表单路径插入
 * 建在 py 插件桥上，后添加接口/动作选择器/音乐雷达等通用场景全部涌入，与
 * py 插件无任何关系）。PyPluginBridge 保留的存储权限/appops 通道是另一回事。
 *
 * 厂商兼容三件套（2026-10-03，对齐 FongMi FileChooser）：
 * ① 钉标准 DocumentsUI 直达（探测通过时零操作，vivo 等厂商文件管理接管的
 *    机型由此绕开）；② 探测落空回落 createChooser 面板（用户从「文件管理/
 *    文件」双入口选原生）；③ 结果侧物理路径三级兜底（authority 解析 →
 *    _data 列 → cache 拷贝），永不失败。
 */
object PathPickerBridge {
    private const val TAG = "PathPickerBridge"
    private const val CHANNEL = "com.dsplayer/path_picker"
    const val REQ_TREE = 0x7002
    const val REQ_DOC = 0x7003

    // 标准 DocumentsUI 候选包名（AOSP 原名 + GMS 版）：SAF 两选择器钉包
    // 强制走原生文件浏览器——vivo 等厂商 ROM 让自家文件管理接管 ACTION_OPEN_*
    // 返回私有 provider URI，Dart decodeSafPath 解不出物理路径
    private val DOC_UI_PKGS = arrayOf("com.android.documentsui", "com.google.android.documentsui")

    private var main = Handler(Looper.getMainLooper())
    private var activity: Activity? = null
    private var appContext: android.content.Context? = null

    fun register(act: Activity, messenger: io.flutter.plugin.common.BinaryMessenger) {
        activity = act
        appContext = act.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openTreePicker" -> openTreePicker(act, result)
                "openDocumentPicker" -> openDocumentPicker(act, result)
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 探测候选 DocumentsUI 里哪个真能响应 [intent]（纯解析不启动）。
     *
     * 必须先探测再启动（2026-10-03 小米实锤）：对「包不存在」的候选直接
     * startActivity 虽同步抛 ActivityNotFoundException，但系统侧会把这次
     * 失败启动异步收场成一次 RESULT_CANCELED 回调——该假 cancel 抢先消费
     * pendingReply（Dart 收 null 视作用户取消），随后真选择器的结果被
     * reply==null 无声丢弃，表现即「选了文件不回填」。只启动探测通过的
     * 候选，全程单次启动。返回 null = 无候选可直达，由调用方回落
     * createChooser 面板（用户从面板选原生/厂商任一入口）。
     */
    private fun pickDocUiPkg(act: Activity, intent: Intent): String? {
        for (pkg in DOC_UI_PKGS) {
            val probe = Intent(intent).setPackage(pkg)
            if (act.packageManager.queryIntentActivities(
                    probe, PackageManager.MATCH_DEFAULT_ONLY).isNotEmpty()) {
                return pkg
            }
            Log.i(TAG, "docui $pkg not resolvable")
        }
        return null
    }

    /**
     * SAF 文件夹授权（兼容模式）：拉起系统目录选择器，用户确认后持久化读写。
     * EXTRA_INITIAL_URI 定位到手机根目录（内部存储根，primary:）：用户的源
     * 文件夹都在自家目录里（1ACM 等），默认打开 app 自己的 cmplayer pro 目录
     * 反而要一级一级退回根目录再找；cmplayer pro 文件夹本身选了还会报
     * “无法使用此文件夹”。结果经 MainActivity.onActivityResult 回 [onTreeResult]。
     *
     * 同 openDocumentPicker 钉标准 DocumentsUI 包名：防厂商文件管理接管
     * OPEN_DOCUMENT_TREE 返回私有 provider URI。
     */
    private fun openTreePicker(act: Activity, result: MethodChannel.Result) {
        pendingTreeReply = result
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            // SHOW_ADVANCED（FongMi 同款）：让 DocumentsUI 显示「内部存储」等
            // 高级存储根入口（部分定制 UI 默认隐藏）
            putExtra("android.content.extra.SHOW_ADVANCED", true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(
                    android.provider.DocumentsContract.EXTRA_INITIAL_URI,
                    android.provider.DocumentsContract.buildDocumentUri(
                        "com.android.externalstorage.documents", "primary:")
                )
            }
        }
        launchPicker(act, i, REQ_TREE, "openTreePicker")
        // 结果经 MainActivity.onActivityResult 回 onTreeResult；失败已 result.error
    }

    /**
     * SAF 文件选择（服务表单路径插入，docs/plugin/SERVICE-PATH-INSERT-DESIGN.md
     * §3.3；添加接口「从 sdcard 选本地配置」同通道）：ACTION_OPEN_DOCUMENT
     * 拉系统选择器，EXTRA_INITIAL_URI 定位手机根目录（内部存储根，primary:，
     * Stage 8：用户的配置文件都在自家目录里，默认打开 cmplayer pro 目录反而要
     * 一级一级退回根目录再找——与 openTreePicker 同款）。一次性选择，不做
     * takePersistableUriPermission（不占授权槽位）；结果经
     * MainActivity.onActivityResult 回 [onDocResult]，物理路径由 Dart 侧解码
     * 或原生兜底链解析。
     *
     * 不带 CATEGORY_OPENABLE（2026-10-03 vivo 实锤：tree 钉包命中原生
     * DocumentsUI、doc 却回落被厂商接管——doc 链独有 OPENABLE 类别，厂商阉割
     * 版 DocumentsUI 的 filter 缺它则探测与启动双双落空）；DocumentsUI 本就只
     * 列文件系统条目，去掉无 UI 差异，探测与启动保持同一 intent 形态。
     * 三档启动策略同 [openTreePicker]：钉包直达 → chooser 面板兜底。
     */
    private fun openDocumentPicker(act: Activity, result: MethodChannel.Result) {
        pendingDocReply = result
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            type = "*/*"
            putExtra("android.content.extra.SHOW_ADVANCED", true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(
                    android.provider.DocumentsContract.EXTRA_INITIAL_URI,
                    android.provider.DocumentsContract.buildDocumentUri(
                        "com.android.externalstorage.documents", "primary:")
                )
            }
        }
        launchPicker(act, i, REQ_DOC, "openDocumentPicker")
    }

    /** 三档启动：钉包直达 → chooser 面板兜底；启动失败（无任何 handler）报 SAF_FAILED */
    private fun launchPicker(act: Activity, intent: Intent, req: Int, tag: String) {
        val pkg = pickDocUiPkg(act, intent)
        val reply = if (req == REQ_TREE) pendingTreeReply else pendingDocReply
        try {
            if (pkg != null) {
                act.startActivityForResult(intent.setPackage(pkg), req)
            } else {
                act.startActivityForResult(Intent.createChooser(intent, null), req)
            }
            Log.i(TAG, "$tag launched via ${pkg ?: "chooser"}")
        } catch (e: Exception) {
            if (req == REQ_TREE) pendingTreeReply = null else pendingDocReply = null
            reply?.error("SAF_FAILED", e.message, null)
        }
    }

    // SAF 文件夹授权（ACTION_OPEN_DOCUMENT_TREE）的待回复结果
    private var pendingTreeReply: MethodChannel.Result? = null

    // SAF 文件选择（ACTION_OPEN_DOCUMENT）的待回复结果
    private var pendingDocReply: MethodChannel.Result? = null

    /** 目录选择器返回：持久化读写授权并把 tree uri 报给 Dart */
    fun onTreeResult(uri: Uri?) {
        Log.i(TAG, "onTreeResult uri=$uri")
        val reply = pendingTreeReply
        pendingTreeReply = null
        if (uri == null) {
            main.post { reply?.success(null) } // 用户取消
            return
        }
        try {
            activity?.contentResolver?.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
            main.post { reply?.success(uri.toString()) }
        } catch (e: Exception) {
            main.post { reply?.error("SAF_FAILED", e.message, null) }
        }
    }

    /**
     * 文件选择器返回。externalstorage 标准 URI 原样交 Dart 解码；其余形态
     * （厂商文件管理私有 provider / file uri / downloads、media authority）
     * 在后台线程走物理路径兜底链（对齐 FongMi FileChooser，2026-10-03）：
     * file 直取 → document uri 按 downloads/media authority 解析 → _data 列
     * 直查 → 全部失败拷贝成 cache 文件（快照语义，最后兜底），能解析出则以
     * `file://` 形态回传（Dart 侧 PathPicker 直接识别）。取消 = null。
     */
    fun onDocResult(uri: Uri?) {
        Log.i(TAG, "onDocResult uri=$uri")
        val reply = pendingDocReply
        pendingDocReply = null
        if (uri == null) {
            main.post { reply?.success(null) }
            return
        }
        pool.execute {
            val raw = uri.toString()
            val out = if (raw.contains("com.android.externalstorage.documents")) raw
            else resolvePhysicalPath(uri)?.let { "file://$it" }
                ?: materializeToCache(uri)?.let { "file://$it" }
                ?: raw
            if (out != raw) Log.i(TAG, "onDocResult resolved=$out")
            main.post { reply?.success(out) }
        }
    }

    // 解析含 IO（_data 列查询/cache 拷贝），离开主线程执行
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "path-picker-resolve")
    }

    /** content/file URI → 物理路径尽力解析：document authority 解析优先，回落 _data 列直查 */
    private fun resolvePhysicalPath(uri: Uri): String? {
        if (uri.scheme == "file") return uri.path
        if (uri.scheme != "content") return null
        resolveDocumentPath(uri)?.let { return it }
        return queryDataColumn(uri)
    }

    /** DocumentsContract document uri 路径解析（downloads/media authority；externalstorage 形态不走此链，由 Dart 解码） */
    private fun resolveDocumentPath(uri: Uri): String? {
        val ctx = appContext ?: return null
        if (!android.provider.DocumentsContract.isDocumentUri(ctx, uri)) return null
        val docId = try {
            android.provider.DocumentsContract.getDocumentId(uri)
        } catch (e: Exception) {
            return null
        }
        val split = docId.split(":", limit = 2)
        return when (uri.authority) {
            "com.android.providers.downloads.documents" ->
                if (docId.startsWith("raw:")) docId.substring(4)
                else try {
                    val mediaStoreId = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && docId.startsWith("msf:")
                    val id = (if (mediaStoreId) docId.substring(4) else docId).toLong()
                    val download = if (mediaStoreId)
                        MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL)
                    else Uri.parse("content://downloads/public_downloads")
                    queryDataColumn(ContentUris.withAppendedId(download, id))
                } catch (e: NumberFormatException) {
                    null
                }
            "com.android.providers.media.documents" -> try {
                if (split.size < 2) return null
                val volume = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) MediaStore.VOLUME_EXTERNAL else "external"
                val base = when (split[0]) {
                    "image" -> MediaStore.Images.Media.getContentUri(volume)
                    "video" -> MediaStore.Video.Media.getContentUri(volume)
                    "audio" -> MediaStore.Audio.Media.getContentUri(volume)
                    else -> MediaStore.Files.getContentUri(volume)
                }
                queryDataColumn(ContentUris.withAppendedId(base, split[1].toLong()))
            } catch (e: NumberFormatException) {
                null
            }
            else -> null
        }
    }

    /** _data 列直查（厂商 provider 多在此给真实路径；列名为 OpenableColumns.DATA 字面值，该常量本工程解析异常故用字面值） */
    private fun queryDataColumn(uri: Uri): String? {
        return try {
            appContext?.contentResolver?.query(uri, arrayOf("_data"), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val idx = c.getColumnIndex("_data")
                    c.getString(idx)?.takeIf { it.startsWith("/") }
                } else null
            }
        } catch (e: Exception) {
            null
        }
    }

    /** 最后兜底：content uri 拷贝成 cache 文件返回物理路径（快照语义：源文件后续改动不跟随） */
    private fun materializeToCache(uri: Uri): String? {
        val ctx = appContext ?: return null
        return try {
            val dir = File(ctx.cacheDir, "pathpicker")
            dir.mkdirs()
            val name = queryDisplayName(uri) ?: "file"
            val target = File(dir, "${uri.hashCode()}_$name")
            ctx.contentResolver.openInputStream(uri)?.use { input ->
                target.outputStream().use { output -> input.copyTo(output) }
            } ?: return null
            target.path
        } catch (e: Exception) {
            Log.i(TAG, "materializeToCache failed: ${e.message}")
            null
        }
    }

    private fun queryDisplayName(uri: Uri): String? = try {
        appContext?.contentResolver?.query(uri, arrayOf("_display_name"), null, null, null)?.use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }
    } catch (e: Exception) {
        null
    }
}
