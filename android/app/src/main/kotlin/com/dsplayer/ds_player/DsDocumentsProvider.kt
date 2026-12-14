package com.dsplayer.ds_player

import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsProvider
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException

/**
 * SAF 挂载服务：把应用私有目录以 DocumentsProvider 形式暴露给
 * 系统 文件选择器与第三方文件管理器（MT 管理器「添加存储」等），
 * 无 root 设备即可浏览/管理应用内文件。
 *
 * 挂载范围（2026-10-09 定稿：只挂内部单一 root）：
 * - data root = 应用私有数据目录全树（/data/user/0/<pkg>/，含 files/
 *   cache/databases/shared_prefs/code_cache/no_backup 等）。
 *   原 external root（Android/data/<pkg>）已删——MT 挂载列表出现两个
 *   同名条目徒增混淆，且该目录 MT 经系统 SAF 授权后本可直管。
 *
 * 已知限制（2026-10-09 小米实锤，非本类代码问题）：宿主进程未启动时，
 * 跨应用查询 provider 需系统拉起本进程，MIUI WakePathChecker 按「自启动」
 * 管控（wakeType=4 Reject，日志可搜 MIUILOG-AutoStart）——未授权自启动的
 * 设备上 MT 弹「进程未启动，无法获取文件列表」。用户侧解法：系统设置给
 * 本应用开「自启动」（appops op 10008 allow 后实测链路全通）。
 *
 * 标准单 root 形态（同系统 ExternalStorageProvider）：title=应用名、
 * icon=应用图标、available_bytes=分区可用空间。
 *
 * 访问链路：第三方 app 无 MANAGE_DOCUMENTS（signature 权限），只能经
 * 系统 DocumentsUI 授权后的 URI 访问——与系统「外部存储」provider 同机制。
 * documentId 直接使用绝对路径；所有入口经 [fileFor] canonical 校验，
 * 落在挂载根之外即拒绝（防 .. 逃逸）。
 * 兼容性：tree/document URI 不含 root id，且旧授权（root=filesDir）的
 * documentId 仍在新 data root 之内——升级后旧挂载继续可用，重新挂载一次
 * 即可看到 dataDir 全树。
 */
class DsDocumentsProvider : DocumentsProvider() {

    companion object {
        private val DEFAULT_ROOT_PROJECTION = arrayOf(
            DocumentsContract.Root.COLUMN_ROOT_ID,
            DocumentsContract.Root.COLUMN_TITLE,
            DocumentsContract.Root.COLUMN_ICON,
            DocumentsContract.Root.COLUMN_FLAGS,
            DocumentsContract.Root.COLUMN_DOCUMENT_ID,
            DocumentsContract.Root.COLUMN_AVAILABLE_BYTES,
        )
        private val DEFAULT_DOC_PROJECTION = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_FLAGS,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            DocumentsContract.Document.COLUMN_SIZE,
        )
    }

    private class RootDef(val id: String, val dir: File)

    private lateinit var roots: List<RootDef>
    private var rootLabel = "DsPlayer"

    override fun onCreate(): Boolean {
        val ctx = context ?: return false
        rootLabel = runCatching {
            ctx.packageManager.getApplicationLabel(ctx.applicationInfo).toString()
        }.getOrDefault("DsPlayer")
        // canonical 化与 fileFor 的比较基准对齐（个别 ROM /data/data↔/data/user/0
        // symlink 布局下，基准不一致会把合法路径误判成「未挂载」）
        roots = listOf(RootDef("data", File(ctx.applicationInfo.dataDir).canonicalFile))
        return true
    }

    /// displayName 直接拼进 File(parent, name)，provider 是 exported 组件——
    /// 含分隔符或 .. 的名字可把写入点挪到挂载根之外，一律拒绝
    private fun requireSafeName(name: String) {
        if (name.isEmpty() || name == "." || name == ".." ||
            name.contains(File.separatorChar) || name.contains('\\')
        ) throw IllegalArgumentException("非法文件名: $name")
    }

    private fun fileFor(documentId: String): File {
        val f = File(documentId).canonicalFile
        val inside = roots.any { f == it.dir || f.path.startsWith(it.dir.path + File.separator) }
        if (!inside) throw FileNotFoundException("未挂载的路径: $documentId")
        return f
    }

    private fun mimeOf(f: File): String =
        if (f.isDirectory) DocumentsContract.Document.MIME_TYPE_DIR
        else MimeTypeMap.getSingleton().getMimeTypeFromExtension(f.extension.lowercase())
            ?: "application/octet-stream"

    private fun docFlags(f: File): Int {
        var flags = DocumentsContract.Document.FLAG_SUPPORTS_DELETE or
                DocumentsContract.Document.FLAG_SUPPORTS_RENAME or
                DocumentsContract.Document.FLAG_SUPPORTS_WRITE
        if (f.isDirectory) {
            flags = flags or DocumentsContract.Document.FLAG_DIR_SUPPORTS_CREATE
        }
        // 挂载根本身只读：不允许删除/改名
        if (roots.any { it.dir == f }) {
            flags = flags and (DocumentsContract.Document.FLAG_SUPPORTS_DELETE or
                    DocumentsContract.Document.FLAG_SUPPORTS_RENAME).inv()
        }
        return flags
    }

    private fun includeFile(cursor: MatrixCursor, f: File) {
        // 根文档的 display name 用应用名而非目录名「data」——MT 等文件管理器
        // 显示存储名读的是根文档 display name，不是 root title
        val isRoot = roots.any { it.dir == f }
        cursor.newRow().apply {
            add(DocumentsContract.Document.COLUMN_DOCUMENT_ID, f.absolutePath)
            add(DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                if (isRoot) rootLabel else f.name)
            add(DocumentsContract.Document.COLUMN_MIME_TYPE, mimeOf(f))
            add(DocumentsContract.Document.COLUMN_FLAGS, docFlags(f))
            add(DocumentsContract.Document.COLUMN_LAST_MODIFIED, f.lastModified())
            add(DocumentsContract.Document.COLUMN_SIZE, if (f.isDirectory) 0L else f.length())
        }
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val p = projection ?: DEFAULT_ROOT_PROJECTION
        val ctx = context ?: return MatrixCursor(p)
        return MatrixCursor(p).apply {
                for (r in roots) {
                    if (!r.dir.exists() && !r.dir.mkdirs()) continue
                    newRow().apply {
                        add(DocumentsContract.Root.COLUMN_ROOT_ID, r.id)
                        add(DocumentsContract.Root.COLUMN_TITLE, rootLabel)
                    add(DocumentsContract.Root.COLUMN_ICON, ctx.applicationInfo.icon)
                    add(DocumentsContract.Root.COLUMN_FLAGS,
                        DocumentsContract.Root.FLAG_SUPPORTS_CREATE or
                                DocumentsContract.Root.FLAG_SUPPORTS_IS_CHILD or
                                DocumentsContract.Root.FLAG_LOCAL_ONLY)
                    add(DocumentsContract.Root.COLUMN_DOCUMENT_ID, r.dir.absolutePath)
                    add(DocumentsContract.Root.COLUMN_AVAILABLE_BYTES, r.dir.usableSpace)
                }
            }
        }
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val f = fileFor(documentId)
        if (!f.exists()) throw FileNotFoundException("不存在: $documentId")
        return MatrixCursor(projection ?: DEFAULT_DOC_PROJECTION).apply { includeFile(this, f) }
    }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val parent = fileFor(parentDocumentId)
        if (!parent.isDirectory) throw FileNotFoundException("不是目录: $parentDocumentId")
        return MatrixCursor(projection ?: DEFAULT_DOC_PROJECTION).apply {
            // 目录在前、名称不分大小写排序，文件管理器场景的标准展示
            parent.listFiles()
                ?.sortedWith(compareByDescending<File> { it.isDirectory }.thenBy { it.name.lowercase() })
                ?.forEach { includeFile(this, it) }
        }
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean =
        documentId.startsWith(parentDocumentId.trimEnd(File.separatorChar) + File.separator)

    override fun openDocument(
        documentId: String,
        mode: String,
        signal: CancellationSignal?,
    ): ParcelFileDescriptor {
        val f = fileFor(documentId)
        // 受保护数据（hive/插件与服务安装态/L1 备份）只许读：写模式一律拒。
        // 2026-10-20 红队 P0 实证：isProtectedDataPath 原先只挂在 deleteDocument，
        // openDocument 的 w 模式仍可改写 files/hive/**（授权状态 proLicenseKey 就在
        // 那里）——删除防护对「篡改」无效。浏览/导出仍放行，不伤 MT 管理用途。
        if (isProtectedDataPath(f) && 'w' in mode) {
            throw UnsupportedOperationException(
                "受保护的应用数据（hive/L1 备份/插件与服务安装态）只读，读写请用应用内功能")
        }
        // 写模式（parseMode 的 w/wt/rwt 均带 MODE_CREATE）允许直接开不存在文件
        // 创建——对齐 AOSP FileSystemProvider 行为；纯读才要求存在
        if (!f.exists() && 'w' !in mode) throw FileNotFoundException("不存在: $documentId")
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.parseMode(mode))
    }

    override fun createDocument(
        parentDocumentId: String,
        mimeType: String,
        displayName: String,
    ): String {
        val parent = fileFor(parentDocumentId)
        if (!parent.isDirectory) throw FileNotFoundException("不是目录: $parentDocumentId")
        if (isProtectedDataPath(File(parent, displayName))) {
            throw UnsupportedOperationException(
                "受保护的应用数据（hive/L1 备份/插件与服务安装态）只读")
        }
        requireSafeName(displayName)
        var name = displayName
        var f = File(parent, name)
        // 撞名自动加后缀（name (1).ext），批量复制不中断
        if (f.exists()) {
            val dot = name.lastIndexOf('.')
            val base = if (dot > 0) name.substring(0, dot) else name
            val ext = if (dot > 0) name.substring(dot) else ""
            var i = 1
            do {
                f = File(parent, "$base ($i)$ext")
                i++
            } while (f.exists())
        }
        val ok = if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) f.mkdirs()
        else f.createNewFile()
        if (!ok) throw IllegalStateException("创建失败: ${f.absolutePath}")
        return f.absolutePath
    }

    override fun deleteDocument(documentId: String) {
        val f = fileFor(documentId)
        if (roots.any { it.dir == f }) throw UnsupportedOperationException("不能删除挂载根")
        if (isProtectedDataPath(f)) {
            throw UnsupportedOperationException(
                "受保护的应用数据（hive/L1 备份/插件与服务安装态），请在应用内管理")
        }
        if (!f.deleteRecursively()) throw IllegalStateException("删除失败: $documentId")
    }

    // 数据加固 G6（BACKUP-RESTORE-DESIGN §四）：hive/、L1 JSON 备份、
    // plugins/、services/ 是 app 管理的数据本体与安装态——外部文件管理器
    // 递归删除 = 整库丢失（L1 与数据同区会一起死），一律拒绝；novels/
    // 与其余目录是用户内容，放行。L2 备份 zip 在公共区 sdcard/cmplayer pro/
    // backup/ 的不归本 provider 管辖；**权限回落 appSupport/backup/ 的
    // zip 自 2026-10-20 起同样只读**（红队 P5R 实锤可被 SAF 授权方截断/
    // 篡改——备份面 DoS；用户取走备份=读操作不受影响，导入导出走应用内
    // 备份中心），推翻此前「用户自管理语义放行」的口径
    private fun isProtectedDataPath(f: File): Boolean {
        val dataRoot = roots.firstOrNull { it.id == "data" }?.dir ?: return false
        val rel = f.relativeToOrNull(dataRoot)?.path ?: return false
        return rel == "files/hive" || rel.startsWith("files/hive/") ||
            (rel.startsWith("files/") && rel.endsWith("_backup.json")) ||
            rel == "files/plugins" || rel.startsWith("files/plugins/") ||
            rel == "files/services" || rel.startsWith("files/services/") ||
            // L2 备份 zip（2026-10-20 红队 P5R 实锤遗漏：经 SAF 可把自动备份
            // 截断/篡改——备份面 DoS/污染）。zip 不含机密，此处只防外部改写：
            // 读/浏览/复制出去仍放行，导入导出用应用内备份中心。
            rel == "files/backup" || rel.startsWith("files/backup/")
    }

    override fun renameDocument(documentId: String, displayName: String): String {
        val f = fileFor(documentId)
        if (roots.any { it.dir == f }) throw UnsupportedOperationException("不能重命名挂载根")
        // 改名是「绕过写保护」的常规手段（改名后再写回原位），与写同等对待
        if (isProtectedDataPath(f)) {
            throw UnsupportedOperationException(
                "受保护的应用数据（hive/L1 备份/插件与服务安装态）不可改名")
        }
        requireSafeName(displayName)
        val parent = f.parentFile ?: throw FileNotFoundException("无父目录")
        val target = File(parent, displayName)
        if (!f.renameTo(target)) throw IllegalStateException("重命名失败: $documentId")
        return target.absolutePath
    }
}
