package com.dsplayer.ds_player

import android.os.Build
import android.os.Environment
import java.io.File
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 蜘蛛弹框取证日志（2.2.42）：把蜘蛛每次 Runtime.dialog 请求与结果
 * 追加写进手机存储 cmplayer pro/last-detail-trace.txt（与 Dart 侧
 * DetailTrace 同一个文件，xu 只需发这一个文件）。
 *
 * 背景：2.2.41 追踪证明蜘蛛 detailContent 返回空、Dart 走完后原生层
 * 杀进程；弹框通道 2.2.38 被删、2.2.26 有通道时框也没出来过。这一版
 * 接回弹框的同时把蜘蛛到底调没调 dialog、要的 options 是什么形状、
 * 结果如何全部记下来——框出来了是修复，没出来也有实锤可查。
 *
 * 只追加、同步写、永不抛（取证不能反过来弄死调用）。
 */
object DialogTrace {

    private val lock = Any()
    private val timeFormat = SimpleDateFormat("HH:mm:ss.SSS", Locale.US)

    fun log(name: String, info: String) {
        try {
            val dir = traceDir() ?: return
            val clean = sanitize(info).take(2000)
            synchronized(lock) {
                // SimpleDateFormat 非线程安全，格式化也放锁内。
                val stamp = timeFormat.format(Date())
                val line = "$stamp $name $clean\n"
                dir.mkdirs()
                FileOutputStream(File(dir, "last-detail-trace.txt"), true).use {
                    it.write(line.toByteArray(Charsets.UTF_8))
                    it.flush()
                }
            }
        } catch (_: Throwable) {
            // 取证写失败不挡弹框本身。
        }
    }

    private fun traceDir(): File? {
        // 与 Dart DetailTrace 同落点：/storage/emulated/0/cmplayer。
        // 只在 Android 写（本类只在 Android 原生层存在，恒为真；保留
        // 版本判断与 Dart 侧口径一致）。
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return null
        val root = Environment.getExternalStorageDirectory() ?: return null
        return File(root, "cmplayer pro")
    }

    /** 洗掉孤立代理与控制字符（与 Dart sanitizeUtf16 同口径的简化版）。 */
    private fun sanitize(text: String): String {
        val sb = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val c = text[i]
            when {
                c == '\n' || c == '\r' -> sb.append(' ')
                c.isHighSurrogate() -> {
                    if (i + 1 < text.length && text[i + 1].isLowSurrogate()) {
                        sb.append(c).append(text[i + 1])
                        i++
                    } else {
                        sb.append('\uFFFD')
                    }
                }
                c.isLowSurrogate() -> sb.append('\uFFFD')
                c.code < 0x20 -> sb.append(' ')
                else -> sb.append(c)
            }
            i++
        }
        return sb.toString()
    }
}
