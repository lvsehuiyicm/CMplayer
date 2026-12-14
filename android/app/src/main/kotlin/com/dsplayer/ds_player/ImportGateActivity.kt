package com.dsplayer.ds_player

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.View
import android.widget.CheckBox
import android.widget.CompoundButton
import android.widget.TextView
import android.widget.Toast
import java.io.File
import java.net.HttpURLConnection
import java.net.URL

/**
 * 外部导入的中转门（docs/ui/IMPORT-AUTO-ROUTE-DESIGN.md，宿主机制见
 * docs/ui/IMPORT-BACK-NAV-DESIGN.md）：承接三类外部输入——
 * 1. 「用 DsPlayer 打开」源文件（VIEW/SEND，多格式自动路由）
 * 2. dsplayer://sub 订阅导入深链（lang 参数明确，无需识别）
 * 两者同属一次性导入任务：完成/取消/返回键 finish（standard 新实例，
 * 无复用竞态）后独立 task 清空回来源 app，
 * 主任务全程 paused 零打扰。
 *
 * 文件导入按 §四规则表自动路由（扩展名 + .js 内容嗅探），识别不出的归集
 * spider/txt/；勾选「自动识别保存位置」默认勾上且 SharedPreferences 记忆，
 * 去勾出现 9 目录单选手选。无权限时把原 intent 转发 MainActivity 走既有
 * Dart 全流程（弹窗 + 授权 + SAF 兜底），行为不劣于旧链路。
 */
class ImportGateActivity : Activity() {
    companion object {
        private const val TAG = "ImportGate"
        // 路由目录表（§三 目录总表；与 Dart sub_link_import.dart 两处同步改）
        private val DIRS = mapOf(
            "dr2" to "/sdcard/cmplayer pro/spider/dr2",
            "dr3" to "/sdcard/cmplayer pro/spider/dr3",
            "js" to "/sdcard/cmplayer pro/spider/js",
            "hipy" to "/sdcard/cmplayer pro/spider/hipy",
            "catvod" to "/sdcard/cmplayer pro/spider/catvod",
            "php" to "/sdcard/cmplayer pro/spider/php",
            "json" to "/sdcard/cmplayer pro/json",
            "jx" to "/sdcard/cmplayer pro/jx",
            "txt" to "/sdcard/cmplayer pro/spider/txt",
            // ds（drpyS）源：落端内 node 服务的源目录，由 drpyS 服务端扫描消费
            "ds" to "/sdcard/cmplayer pro/server/node/drpy-node/spider/js",
            // html（Web）源：单 .html/.htm 与 *.web.json 清单，由
            // syncWebLocalSources 扫描入库（名称带 (WEB) 后缀）
            "html" to "/sdcard/cmplayer pro/spider/html",
        )
        // sub 深链 lang 枚举（py 为 hipy 别名，防存量链接失效）
        private val SUB_LANGS = setOf(
            "ds", "dr2", "dr3", "js", "hipy", "catvod", "php", "json", "jx", "txt", "html")
        private const val PREF = "import_gate"
        private const val PREF_AUTO = "auto_detect"

        /** 安装核心（单源文件落盘）：startInstall 专用——同名覆盖/
         * 变体清理/null 字节拦截逻辑单点维护，勿在调用方复刻。
         * 返回 Result<最终文件名>，成功方负责 notifySourceInstalled */
        fun installSourceBytes(
            bytes: ByteArray, name: String, lang: String, dirPath: String,
            finalNameOverride: String? = null,
        ): Result<String> = runCatching {
            if (lang == "hipy" && bytes.contains(0)) {
                throw IllegalArgumentException("文件内容异常（含空字节，非文本 py 源）")
            }
            val cleanName = name.split('/').last().split('\\').last()
            val dir = File(dirPath)
            if (!dir.exists()) dir.mkdirs()
            val finalName = finalNameOverride ?: cleanName
            val dst = File(dir, finalName)
            if (finalName != cleanName) {
                val stripped = stripAllVariantsStatic(cleanName)
                dir.listFiles()?.forEach { f ->
                    if (f.name != finalName && stripAllVariantsStatic(f.name) == stripped) {
                        f.delete()
                    }
                }
            }
            if (dst.exists() && dst.readBytes().contentEquals(bytes)) {
                finalName // 同名同内容幂等
            } else {
                dst.writeBytes(bytes)
                finalName
            }
        }

        private fun stripAllVariantsStatic(name: String): String {
            var cur = name
            while (true) {
                val m = Regex("^(.+?)[\\s\u3000]*\\((\\d+)\\)(\\.[^.]+)$").find(cur) ?: return cur
                val next = m.groupValues[1] + m.groupValues[3]
                if (next == cur) return cur
                cur = next
            }
        }
    }

    /** 一条导入路由：lang（通知 Dart 分发刷新用）、落盘目录、识别展示名 */
    private data class Route(val lang: String, val dir: String, val displayName: String)

    // processIntent 代数：singleTask 复用实例时新 intent 作废在途异步回调
    private var generation = 0

    // 动作进行中防抖；读流/下载期间主按钮禁用
    private var installing = false
    private var pendingBytes: ByteArray? = null
    private var pendingName: String? = null
    private var pendingFileRoute: Route? = null
    private var pendingSub: SubResolve? = null

    // 去勾「自动识别」后的手选目录 key；null = 未手选（默认跟随识别结果）
    private var manualLang: String? = null

    // 同名覆盖：规范名（剥 QQ 缓存 (n) 后缀后的名字）与是否将覆盖
    private var pendingResolution: NameResolution? = null

    // 多选批量导入（SEND_MULTIPLE）：逐文件 autoRoute 混合归位
    private class MultiItem(val name: String, val bytes: ByteArray, val route: Route)
    private var multiItems: List<MultiItem>? = null

    private lateinit var titleView: TextView
    private lateinit var messageView: TextView
    private lateinit var installView: TextView
    private lateinit var autoCheck: CheckBox
    private lateinit var detectArea: View
    private lateinit var detectName: TextView
    private lateinit var radioArea: View
    private lateinit var dirline: TextView
    private lateinit var overwriteView: TextView

    private val radios = linkedMapOf<String, CompoundButton>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_import_gate)
        titleView = findViewById(R.id.gate_title)
        messageView = findViewById(R.id.gate_message)
        installView = findViewById(R.id.gate_install)
        autoCheck = findViewById(R.id.gate_auto)
        detectArea = findViewById(R.id.gate_detect_name)
        detectName = detectArea as TextView
        radioArea = findViewById(R.id.gate_radio_area)
        dirline = findViewById(R.id.gate_dirline)
        overwriteView = findViewById(R.id.gate_overwrite)
        bindRadios()
        // scrim 点击与取消同义（确认卡片居中，scrim 即卡片外区域）
        findViewById<View>(R.id.gate_scrim).setOnClickListener { dismissToSource() }
        findViewById<View>(R.id.gate_cancel).setOnClickListener { dismissToSource() }
        installView.setOnClickListener {
            if (installing) return@setOnClickListener
            when {
                pendingSub != null -> startDownload()
                multiItems != null -> startMultiInstall()
                else -> startInstall()
            }
        }
        // 勾选状态跨次记忆（§五：SharedPreferences 持久化）
        autoCheck.isChecked =
            getSharedPreferences(PREF, MODE_PRIVATE).getBoolean(PREF_AUTO, true)
        autoCheck.setOnCheckedChangeListener { _, checked ->
            getSharedPreferences(PREF, MODE_PRIVATE).edit().putBoolean(PREF_AUTO, checked).apply()
            renderRouteArea()
        }
        processIntent(intent)
    }

    private fun bindRadios() {
        val ids = mapOf(
            "dr2" to R.id.gate_r_dr2, "dr3" to R.id.gate_r_dr3, "js" to R.id.gate_r_js,
            "hipy" to R.id.gate_r_hipy, "catvod" to R.id.gate_r_catvod, "php" to R.id.gate_r_php,
            "json" to R.id.gate_r_json, "jx" to R.id.gate_r_jx, "txt" to R.id.gate_r_txt,
            "ds" to R.id.gate_r_ds, "html" to R.id.gate_r_html,
        )
        ids.forEach { (lang, id) ->
            val rb = findViewById<CompoundButton>(id)
            radios[lang] = rb
            rb.setOnCheckedChangeListener { _, checked ->
                // 手动互斥（多行布局下 RadioGroup 只管直接子 view）
                if (checked) {
                    radios.forEach { (k, other) -> if (k != lang) other.isChecked = false }
                    manualLang = lang
                    renderDirline()
                }
            }
        }
    }

    private fun processIntent(intent: Intent?) {
        generation++
        installing = false
        pendingBytes = null
        pendingName = null
        pendingFileRoute = null
        pendingSub = null
        manualLang = null
        pendingResolution = null
        multiItems = null
        overwriteView.visibility = View.GONE
        titleView.text = "检测到可用的源"
        installView.text = "安装"
        autoCheck.visibility = View.VISIBLE
        setInstallEnabled(false)
        if (intent == null) {
            dismissToSource()
            return
        }
        if (intent.scheme == "dsplayer") {
            processSub(intent)
            return
        }
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            processMultiple(intent)
            return
        }
        // 备份恢复 zip（BACKUP-RESTORE-DESIGN §5.5）：不走源安装流程，原样
        // 转发主 activity（handleIncomingIntent 拷缓存文件后转 Dart 恢复
        // 预览——冷启动 pendingIncoming 机制自然兼容）
        val gateUri = intent.data
        val gateName = if (gateUri != null)
            PyPluginBridge.queryDisplayName(this, gateUri) ?: gateUri.lastPathSegment ?: ""
        else ""
        if (gateName.lowercase().endsWith(".zip")) {
            Log.d(TAG, "backup zip, forward to MainActivity")
            forwardToMain(intent)
            return
        }
        // VIEW → data；SEND → EXTRA_STREAM（与 PyPluginBridge 旧链路同口径，取第一个）
        val uri = intent.data
            ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
        if (uri == null) {
            toast("无效的导入请求")
            Log.d(TAG, "incoming intent without data/stream, ignored")
            dismissToSource()
            return
        }
        // 存储权限缺失：转发主 app 走 Dart 全流程（弹窗/授权/SAF 兜底），
        // 主任务被拉起属可接受降级（已授权场景 gate 全程原生闭环）
        if (!PyPluginBridge.hasStoragePermission(this)) {
            Log.d(TAG, "no storage permission, forward to MainActivity")
            forwardToMain(intent)
            return
        }
        val gen = generation
        val name = PyPluginBridge.queryDisplayName(this, uri)
            ?: uri.lastPathSegment ?: "source"
        messageView.text = "「$name」\n\n读取中…"
        Thread {
            var bytes: ByteArray? = null
            var readError = ""
            try {
                bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
            } catch (e: Exception) {
                readError = "${e.javaClass.simpleName}: ${e.message}"
            }
            runOnUiThread {
                if (gen != generation || isFinishing || isDestroyed) return@runOnUiThread
                if (bytes == null) {
                    toast("源文件「$name」读取失败：${readError.ifEmpty { "无法读取文件内容" }}")
                    dismissToSource()
                    return@runOnUiThread
                }
                // 空内容无路由意义，直接拒绝（识别失败也应是有内容的文件）
                if (bytes.isEmpty()) {
                    toast("源文件「$name」内容为空")
                    dismissToSource()
                    return@runOnUiThread
                }
                val route = autoRoute(name, bytes)
                messageView.text = "「$name」（${humanSize(bytes.size)}）"
                pendingBytes = bytes
                pendingName = name
                // QQ/网盘下载缓存会把同一源的更新版本存成叠加变体名（xxx.js →
                // xxx (1).py → xxx (1) (1).py…）——按最内层规范名匹配目录里
                // 任意一层已有版本视为版本更迭：提示覆盖、写回规范名，安装时
                // 清掉全部叠加层（否则服务源目录堆积多份历史版本）
                val resolution = resolveFileName(File(route.dir), name)
                pendingResolution = resolution
                showFileRoute(route)
                if (resolution.existing != null) {
                    overwriteView.text =
                        "⚠ 已存在同名源「${resolution.existing}」，确认后将覆盖为本次版本"
                    overwriteView.visibility = View.VISIBLE
                } else {
                    overwriteView.visibility = View.GONE
                }
                setInstallEnabled(true)
            }
        }.start()
    }

    /**
     * 多选批量导入（ACTION_SEND_MULTIPLE，MT 管理器多选源文件→分享）：
     * EXTRA_STREAM 携带 URI 列表（py/js 混合）。逐文件独立 autoRoute——
     * 各自归位正是自动路由的价值；勾选自动识别 = 各归各位，去勾 = 全部
     * 落到单选目录（与单文件语义一致）。读流失败/空内容的文件计入失败，
     * toast 汇总，不影响其余文件。
     */
    private fun processMultiple(intent: Intent) {
        val uris: List<Uri> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
        }
        if (uris.isEmpty()) {
            toast("无效的导入请求")
            Log.d(TAG, "SEND_MULTIPLE without stream, ignored")
            dismissToSource()
            return
        }
        if (!PyPluginBridge.hasStoragePermission(this)) {
            Log.d(TAG, "no storage permission, forward to MainActivity")
            forwardToMain(intent)
            return
        }
        val gen = generation
        messageView.text = "共 ${uris.size} 个文件\n\n读取中…"
        Thread {
            val items = mutableListOf<MultiItem>()
            val failed = mutableListOf<Pair<String, String>>()
            uris.forEach { uri ->
                val name = PyPluginBridge.queryDisplayName(this, uri)
                    ?: uri.lastPathSegment
                if (name.isNullOrEmpty()) return@forEach
                try {
                    val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                    if (bytes == null || bytes.isEmpty()) {
                        failed += name to "内容为空"
                        return@forEach
                    }
                    items += MultiItem(name, bytes, autoRoute(name, bytes))
                } catch (e: Exception) {
                    failed += name to "${e.javaClass.simpleName}: ${e.message}"
                }
            }
            runOnUiThread {
                if (gen != generation || isFinishing || isDestroyed) return@runOnUiThread
                if (items.isEmpty()) {
                    toast("全部文件读取失败：${failed.joinToString("、") { it.first }}")
                    dismissToSource()
                    return@runOnUiThread
                }
                multiItems = items
                titleView.text = "检测到 ${items.size} 个可用的源"
                messageView.text = buildString {
                    append("共 ${items.size} 个源文件（${humanSize(items.sumOf { it.bytes.size })}）")
                    items.forEach { append("\n· ${it.name} → ${it.route.displayName}") }
                }
                // 手选预选不设：多文件无单一默认目录，去勾场景强制用户显式选择
                manualLang = null
                radios.forEach { (_, rb) -> rb.isChecked = false }
                detectName.text = "各文件按类型归位（勾选自动识别）"
                val overwrites = items.count {
                    resolveFileName(File(it.route.dir), it.name).existing != null
                }
                if (overwrites > 0) {
                    overwriteView.text = "⚠ $overwrites 个文件与已有源同名，确认后将覆盖"
                    overwriteView.visibility = View.VISIBLE
                } else {
                    overwriteView.visibility = View.GONE
                }
                renderRouteArea()
                setInstallEnabled(true)
            }
        }.start()
    }

    /** 多文件批量安装：逐个落盘（复用同名覆盖收敛），按 lang 去重通知刷新 */
    private fun startMultiInstall() {
        if (installing) return
        val items = multiItems ?: return
        if (!autoCheck.isChecked && manualLang == null) {
            toast("请先选择保存目录（或勾选自动识别）")
            return
        }
        installing = true
        setInstallEnabled(false)
        val gen = generation
        val useAuto = autoCheck.isChecked
        val manual = manualLang
        Thread {
            var ok = 0
            val failed = mutableListOf<String>()
            val langs = LinkedHashSet<String>()
            items.forEach { item ->
                try {
                    val route = if (useAuto) item.route
                    else Route(
                        manual!!, DIRS[manual] ?: item.route.dir, item.route.displayName)
                    val bytes = item.bytes
                    val cleanName = item.name.split('/').last().split('\\').last()
                    if (route.lang == "hipy" && bytes.contains(0)) {
                        throw IllegalArgumentException("非文本 py 源")
                    }
                    val dir = File(route.dir)
                    if (!dir.exists()) dir.mkdirs()
                    val res = resolveFileName(dir, cleanName)
                    val finalName = res.finalName
                    if (res.existing != null && finalName != cleanName) {
                        val stripped = stripAllVariants(cleanName)
                        dir.listFiles()?.forEach { f ->
                            if (f.name != finalName && stripAllVariants(f.name) == stripped) {
                                f.delete()
                            }
                        }
                    }
                    File(dir, finalName).writeBytes(bytes)
                    ok++
                    langs += route.lang
                } catch (e: Exception) {
                    failed += "${item.name}（${e.message}）"
                }
            }
            runOnUiThread {
                if (gen != generation || isFinishing || isDestroyed) return@runOnUiThread
                // 按涉及 lang 去重通知 Dart 刷新（py+js 混合各刷一次）
                langs.forEach { PyPluginBridge.notifySourceInstalled("批量x$ok", it) }
                toast(
                    if (failed.isEmpty()) "已导入 $ok 个源文件"
                    else "已导入 $ok 个，失败 ${failed.size} 个：" +
                        failed.take(3).joinToString("、") + if (failed.size > 3) " 等" else ""
                )
                dismissToSource()
            }
        }.start()
    }

    /** 文件名解析结果：finalName=确认后实际落盘名；existing=命中的已有文件（null=非重复） */
    private class NameResolution(
        val finalName: String,
        val existing: String?,
    )

    /**
     * 同名规范化（无限叠加版）：QQ 反复下载同一文件时缓存名逐层叠加
     * （裤佬全家桶.py → 裤佬全家桶 (1).py → 裤佬全家桶 (1) (1).py…）。
     * 循环剥离全部变体层得到最内层规范名；目录里存在规范名或**任意中间
     * 变体层**即视为同一源的版本更迭 → 确认后覆盖写回规范名。目录里没有
     * 同主体文件时按原名落盘（源标题本身可能合法带括号数字，不误改）。
     */
    private fun resolveFileName(dir: File, name: String): NameResolution {
        val clean = name.split('/').last().split('\\').last()
        val stripped = stripAllVariants(clean)
        if (File(dir, stripped).exists()) {
            // 规范名已存在：直接覆盖它（clean==stripped 的纯同名也走这里）
            return NameResolution(stripped, stripped)
        }
        if (stripped != clean) {
            // 规范名不在，但可能存在历史中间变体（如旧版堆积的 xxx (1).py）
            dir.listFiles()?.firstOrNull {
                it.name != clean && stripAllVariants(it.name) == stripped
            }?.let { return NameResolution(stripped, it.name) }
        }
        if (File(dir, clean).exists()) {
            return NameResolution(clean, clean)
        }
        return NameResolution(clean, null)
    }

    /** 循环剥掉全部变体层：「裤佬全家桶 (1) (1).py」→「裤佬全家桶.py」 */
    private fun stripAllVariants(name: String): String {
        var cur = name
        while (true) {
            val v = parseCachedVariant(cur) ?: return cur
            val next = v.first + v.second
            if (next == cur) return cur
            cur = next
        }
    }

    /**
     * 下载缓存变体名解析：「裤佬全家桶 (1).py」→ (裤佬全家桶, .py)。
     * 容忍 (n) 前的半角/全角空格；裸 (1).py（无主体名）不算变体防误吞。
     * canonical 检测与旧版本变体清理共用，保证口径一致。
     */
    private fun parseCachedVariant(name: String): Pair<String, String>? {
        val m = Regex("^(.+?)[\\s\u3000]*\\((\\d+)\\)(\\.[^.]+)$").find(name) ?: return null
        return m.groupValues[1] to m.groupValues[3]
    }

    // ============ 自动路由（§四规则表，按序短路） ============

    private fun autoRoute(name: String, bytes: ByteArray): Route {
        val n = name.lowercase()
        return when {
            // Web 源：*.web.json 清单（双后缀，必须先于 .json 判定防误吞）
            // 与 .html/.htm 单文件——由 syncWebLocalSources 扫描入库
            n.endsWith(".web.json") -> Route("html", DIRS["html"]!!, "web 清单源")
            n.endsWith(".html") || n.endsWith(".htm") ->
                Route("html", DIRS["html"]!!, "web html 源")
            n.endsWith(".py") -> Route("hipy", DIRS["hipy"]!!, "hipy py 源")
            n.endsWith(".php") -> Route("php", DIRS["php"]!!, "php 源")
            n.endsWith(".json") -> Route("json", DIRS["json"]!!, "json 配置")
            n.endsWith(".js") -> {
                val text = String(bytes, Charsets.UTF_8)
                // cat 直连源强特征，置顶防被 ds/dr3 误吞（cat 源可能同时
                // 含 var rule/async 甚至 meta: 字段）
                val isCat = text.contains("export default new Spider") ||
                    text.contains("__jsEvalReturn")
                val isDrpy3 = text.contains("export default") &&
                    (text.contains("defineSource") || text.contains("meta:"))
                // ds（drpyS）源判定必须在 dr2 之前：ds 源同样含 var rule 字段。
                // 两路特征：①@header lang:'ds' 自声明（官方工具生成，drpy-node
                // 191 样本 100% 带，但分享源可能被剥掉头部）；②var rule + 
                // async/await（ds 源基本特征，drpy-node 样本 82%；drpy2/QJS
                // 老源不用 async 风格）。误判由手选 ds 兜底纠正。
                val isDs = (text.contains("@header") &&
                    Regex("""lang:\s*['"]ds['"]""").containsMatchIn(text)) ||
                    (text.contains("var rule") &&
                        (text.contains("async") || text.contains("await")))
                when {
                    isCat -> Route("catvod", DIRS["catvod"]!!, "cat 源")
                    isDs -> Route("ds", DIRS["ds"]!!, "ds 源")
                    isDrpy3 -> Route("dr3", DIRS["dr3"]!!, "drpy3 源")
                    text.contains("var rule") -> Route("dr2", DIRS["dr2"]!!, "drpy2 源")
                    else -> Route("txt", DIRS["txt"]!!, "未能识别")
                }
            }
            else -> Route("txt", DIRS["txt"]!!, "未能识别")
        }
    }

    /** 呈现文件导入的路由区：勾选时识别结果，去勾时 9 目录单选（默认选中跟随识别） */
    private fun showFileRoute(route: Route) {
        pendingFileRoute = route
        detectName.text = if (route.lang == "txt") "未能识别" else "识别为：${route.displayName}"
        detectName.setTextColor(if (route.lang == "txt") 0xFFB3261E.toInt() else 0xDE000000.toInt())
        // 手选默认跟随识别结果
        manualLang = route.lang
        radios.forEach { (k, rb) -> rb.isChecked = k == route.lang }
        renderRouteArea()
    }

    /** 按「自动识别」勾选态切换 识别结果 ⇄ 目录单选 两块区域 */
    private fun renderRouteArea() {
        val auto = autoCheck.isChecked
        detectArea.visibility = if (auto) View.VISIBLE else View.GONE
        radioArea.visibility = if (auto) View.GONE else View.VISIBLE
        renderDirline()
    }

    private fun renderDirline() {
        // 多文件去勾未手选：无单一默认目录，强制显式选择（startMultiInstall 有同款校验）
        if (multiItems != null && !autoCheck.isChecked && manualLang == null) {
            dirline.text = "存储位置\n（请选择保存目录）"
            return
        }
        val r = activeRoute()
        dirline.text = "存储位置\n${r.dir}/"
    }

    /** 当前生效路由：勾选 → 识别结果；去勾 → 手选 */
    private fun activeRoute(): Route {
        val fallback = pendingFileRoute ?: Route("txt", DIRS["txt"]!!, "未能识别")
        if (autoCheck.isChecked) return fallback
        val lang = manualLang ?: fallback.lang
        return Route(lang, DIRS[lang] ?: fallback.dir, fallback.displayName)
    }

    // ============ py 等文件安装 ============

    private fun startInstall() {
        if (installing) return
        val bytes = pendingBytes ?: return
        val name = pendingName ?: return
        val route = activeRoute()
        installing = true
        setInstallEnabled(false)
        val gen = generation
        Thread {
            // 安装核心已抽 companion.installSourceBytes（智能安装 channel 共用）
            val result = installSourceBytes(
                bytes, name, route.lang, route.dir, pendingResolution?.finalName)
            runOnUiThread {
                if (gen != generation || isFinishing || isDestroyed) return@runOnUiThread
                result.fold(onSuccess = { installed ->
                    // 通知 Dart 刷新对应源列表（engine 未起/未就绪静默丢弃，
                    // SiteController 启动自扫兜底）
                    PyPluginBridge.notifySourceInstalled(installed, route.lang)
                    val where = if (route.lang == "txt") "已归集到 txt" else "已安装"
                    toast("$where：${route.dir}/$installed（${humanSize(bytes.size)}）")
                }, onFailure = { e ->
                    toast("源文件安装失败：${e.message}")
                })
                dismissToSource()
            }
        }.start()
    }

    // ============ dsplayer://sub 订阅导入 ============
    // 校验/目录映射/文件名规整逐条对齐 Dart SubLinkImport（两处同步改）

    private class SubResolve(
        val reason: String?,
        val lang: String,
        val fileName: String,
        val dir: String,
        val url: String = "",
    ) {
        val target: String get() = "$dir/$fileName"
    }

    private fun processSub(intent: Intent) {
        // sub 的 lang 由链接明确：不出现「自动识别」勾选区
        autoCheck.visibility = View.GONE
        detectArea.visibility = View.GONE
        radioArea.visibility = View.GONE
        val d = intent.data
        if (d == null || d.host != "sub") {
            toast("无效的导入请求")
            dismissToSource()
            return
        }
        val lang = d.getQueryParameter("lang") ?: ""
        val name = d.getQueryParameter("name") ?: ""
        val url = d.getQueryParameter("url") ?: ""
        val r = resolveSub(lang, name, url)
        if (r.reason != null) {
            toast("订阅链接无效：${r.reason}")
            dismissToSource()
            return
        }
        if (!PyPluginBridge.hasStoragePermission(this)) {
            Log.d(TAG, "no storage permission, forward to MainActivity")
            forwardToMain(intent)
            return
        }
        titleView.text = "检测到订阅源"
        installView.text = "下载"
        messageView.text = buildString {
            append("下载地址\n$url\n\n存储位置\n${r.target}")
            if (File(r.target).exists()) append("\n\n⚠ 同名文件已存在，保存将覆盖。")
        }
        pendingSub = r
        setInstallEnabled(true)
    }

    private fun resolveSub(lang: String, name: String, url: String): SubResolve {
        var l = lang.trim().lowercase()
        // 存量链接兼容：py 已并入 hipy（§六）
        if (l == "py") l = "hipy"
        if (l !in SUB_LANGS) {
            return SubResolve("不支持的 lang：$lang（支持 ${SUB_LANGS.joinToString("/")}）", "", "", "")
        }
        val fileName = fileNameOf(name, l)
        if (fileName.isEmpty()) return SubResolve("文件名不合法", "", "", "")
        val u = url.trim()
        if (!(u.startsWith("http://") || u.startsWith("https://"))) {
            return SubResolve("下载地址不合法", "", "", "")
        }
        // 明文 HTTP 仅放行本机/局域网（2026-10-20 外部评估 DS-04）：
        // 公网 http 订阅可被链路篡改注入恶意源；LAN/回环是本地 drpyS 等
        // 服务的刚需，保持可用。
        if (u.startsWith("http://") && !isPrivateHost(u)) {
            return SubResolve("明文 http 仅支持局域网/本机地址，请改用 https", "", "", "")
        }
        return SubResolve(null, l, fileName, DIRS[l] ?: "", url = u)
    }

    /** 提取 URL host 并判定是否本机/内网（回环 + RFC1918 + localhost） */
    private fun isPrivateHost(u: String): Boolean {
        val host = try {
            java.net.URI(u).host?.lowercase() ?: return false
        } catch (_: Exception) {
            return false
        }
        if (host == "localhost" || host == "::1") return true
        if (host.startsWith("127.") || host.startsWith("10.") ||
            host.startsWith("192.168.")
        ) return true
        if (host.startsWith("172.")) {
            val seg = host.split('.').getOrNull(1)?.toIntOrNull() ?: return false
            if (seg in 16..31) return true
        }
        return false
    }

    /** name 规整：剥路径成分、拒危险名、无后缀按 lang 补齐。非法返回 "" */
    private fun fileNameOf(rawName: String, lang: String): String {
        var n = rawName.replace('\\', '/').trim()
        val slash = n.lastIndexOf('/')
        if (slash >= 0) n = n.substring(slash + 1).trim()
        if (n.isEmpty() || n == "." || n == "..") return ""
        val dot = n.lastIndexOf('.')
        // 已带后缀：点号后 1-4 个字符视为后缀（.js/.json/.php/.py/.txt 等；
        // v1.2.3beta 这类版本串点后超长不算后缀，照常补齐）
        val hasExt = dot > 0 && (n.length - dot) <= 5
        return if (hasExt) n else n + extOf(lang)
    }

    private fun extOf(lang: String): String = when (lang) {
        "json", "jx" -> ".json"
        "hipy" -> ".py"
        "php" -> ".php"
        "txt" -> ".txt"
        "html" -> ".html"
        else -> ".js"
    }

    private fun startDownload() {
        if (installing) return
        val sub = pendingSub ?: return
        installing = true
        setInstallEnabled(false)
        installView.text = "下载中…"
        val gen = generation
        Thread {
            val result = runCatching { downloadBytes(sub.url) }
            runOnUiThread {
                if (gen != generation || isFinishing || isDestroyed) return@runOnUiThread
                result.fold(onSuccess = { bytes ->
                    val saved = runCatching {
                        val f = File(sub.target)
                        f.parent?.let { File(it).mkdirs() }
                        f.writeBytes(bytes)
                    }
                    if (saved.isFailure) {
                        installing = false
                        toast("订阅源下载失败：${saved.exceptionOrNull()?.message}")
                        installView.text = "下载"
                        setInstallEnabled(true)
                        return@runOnUiThread
                    }
                    // 有本端消费端的 lang 落盘后让前台 app 实时入库（其余与
                    // Dart 版行为一致：由各自消费端下次使用/扫描时发现）
                    PyPluginBridge.notifySourceInstalled(sub.fileName, sub.lang)
                    toast("已保存：${sub.dir}/${sub.fileName}（${humanSize(bytes.size)}）")
                    dismissToSource()
                }, onFailure = { e ->
                    installing = false
                    toast("订阅源下载失败：${e.message}")
                    installView.text = "下载"
                    setInstallEnabled(true)
                })
            }
        }.start()
    }

    /** 直链下载，对齐 Dart SubLinkImport.fetch（UA/超时） */
    private fun downloadBytes(url: String): ByteArray {
        val conn = URL(url).openConnection() as HttpURLConnection
        conn.connectTimeout = 15000
        conn.readTimeout = 30000
        conn.setRequestProperty("User-Agent", "DsPlayer/0.1")
        try {
            val code = conn.responseCode
            if (code != 200) throw RuntimeException("HTTP $code")
            return conn.inputStream.use { it.readBytes() }
        } finally {
            conn.disconnect()
        }
    }

    // ============ 公共 ============

    private fun setInstallEnabled(enabled: Boolean) {
        installView.isEnabled = enabled
        installView.alpha = if (enabled) 1f else 0.4f
    }

    private fun forwardToMain(original: Intent) {
        try {
            val i = Intent(original).setClass(this, MainActivity::class.java)
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(i)
        } catch (e: Exception) {
            Log.w(TAG, "forward to main failed: $e")
        }
        dismissToSource()
    }

    /**
     * 结束导入会话、回到来源 app（finish 后独立 task 清空，系统显示来源）。
     * launchMode=standard：每个 intent 新建实例，不存在「复用垂死实例收
     * onNewIntent 不显示窗口」（singleTask 竞态）或「退后台 task 被 ROM
     * 拉不前台」（moveTaskToBack 缺陷）问题——两方案均模拟器实测否决。
     */
    private fun dismissToSource() {
        finish()
    }

    override fun onBackPressed() {
        dismissToSource()
    }

    private fun toast(msg: String) {
        // applicationContext：退后台/finish 后 toast 仍完整展示
        Toast.makeText(applicationContext, msg, Toast.LENGTH_LONG).show()
    }

    private fun humanSize(bytes: Int): String = when {
        bytes < 1024 -> "${bytes}B"
        bytes < 1024 * 1024 -> String.format("%.1fKB", bytes / 1024.0)
        else -> String.format("%.1fMB", bytes / 1024.0 / 1024.0)
    }
}
