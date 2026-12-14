package com.dsplayer.ds_player

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import java.net.URL

/**
 * 后台灵动岛悬浮窗（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七，2026-09-12 用户定向）：
 * 形态=岛形胶囊且开关开时，app 退到后台/桌面在**状态栏挖孔位置**保留黑胶囊岛
 * （歌名 + 封面 + 播放态），点击拉起本 app——与前台自绘岛（Flutter 版
 * IslandCapsule）同位同形，前后台视觉连续。
 *
 * 实现边界：
 * - TYPE_APPLICATION_OVERLAY + FLAG_LAYOUT_NO_LIMITS 使窗口可延伸进状态栏区域，
 *   贴顶居中即包裹居中挖孔摄像头；需「显示在其他应用上层」权限（跳系统授权页）。
 * - 挖孔位置取居中假设（K60 Ultra 等主流居中打孔机型命中）；非居中挖孔机型
 *   退化为顶部居中胶囊。
 * - 全部 UI 操作收口主线程 Handler；窗口随进程死亡自动消失，无 service 常驻。
 * - 封面网络加载走单线程池 + 就地缩放，仅更新匹配 URL（防旧图回填）。
 */
object IslandOverlay {
    private val main = Handler(Looper.getMainLooper())
    private val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var wm: WindowManager? = null
    private var appCtx: Context? = null
    private var root: LinearLayout? = null
    private var titleView: TextView? = null
    private var playView: TextView? = null
    private var coverView: ImageView? = null
    private var shown = false
    private var loadedCoverUrl: String? = null

    fun isPermission(ctx: Context): Boolean = Settings.canDrawOverlays(ctx)

    fun requestPermission(activity: Activity) {
        val i = Intent(
            Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
            Uri.parse("package:" + activity.packageName),
        )
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(i)
    }

    /** 退后台呈现（已显示则仅更新内容）；未授权静默跳过 */
    @JvmStatic
    fun show(ctx: Context, title: String, cover: String?, playing: Boolean) {
        if (!isPermission(ctx)) return
        main.post {
            try {
                val c = ctx.applicationContext
                appCtx = c
                if (root == null) build(c)
                apply(title, cover, playing)
                val manager = wm ?: c.getSystemService(Context.WINDOW_SERVICE) as WindowManager
                wm = manager
                if (!shown) {
                    val v = root ?: return@post
                    manager.addView(v, lp(c))
                    shown = true
                }
            } catch (_: Exception) {
                shown = false
            }
        }
    }

    /** 曲目/播放态变化跟随（未显示时 no-op） */
    @JvmStatic
    fun update(ctx: Context, title: String, cover: String?, playing: Boolean) {
        if (!shown) return
        main.post {
            if (shown) {
                try {
                    apply(title, cover, playing)
                } catch (_: Exception) {
                }
            }
        }
    }

    /** 回前台/清队列收岛 */
    @JvmStatic
    fun hide() {
        main.post {
            val v = root
            if (shown && v != null) {
                try {
                    wm?.removeView(v)
                } catch (_: Exception) {
                }
            }
            shown = false
        }
    }

    private fun lp(ctx: Context): WindowManager.LayoutParams {
        val barH = statusBarHeight(ctx)
        val p = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                or WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
            PixelFormat.TRANSLUCENT,
        )
        p.gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
        // 紧贴状态栏正下方（2026-09-12 实测定形）：贴进状态栏区域（y<=0）时
        // 触摸被系统状态栏窗口拦截（岛点不动）、系统图标压叠（融合差）；下移
        // 一位贴着状态栏下沿是可交互的极限位
        p.y = barH
        p.x = 0
        return p
    }

    private fun build(ctx: Context) {
        val d = ctx.resources.displayMetrics.density
        val barH = statusBarHeight(ctx)
        val pad = (6 * d).toInt()
        val coverSize = barH - pad * 2
        val panel = LinearLayout(ctx).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(pad * 2, 0, pad * 2, 0)
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#0B0B0C"))
                cornerRadius = barH / 2f
            }
            // 点击岛拉起本 app（后台启动豁免：持 SYSTEM_ALERT_WINDOW 权限）
            setOnClickListener {
                try {
                    val i = Intent(ctx, MainActivity::class.java)
                    i.addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK
                            or Intent.FLAG_ACTIVITY_SINGLE_TOP
                    )
                    ctx.startActivity(i)
                } catch (_: Exception) {
                }
            }
        }
        val iv = ImageView(ctx).apply {
            layoutParams = LinearLayout.LayoutParams(coverSize, coverSize).apply {
                marginEnd = pad
            }
            clipToOutline = true
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) {
                    outline.setOval(0, 0, view.width, view.height)
                }
            }
            scaleType = ImageView.ScaleType.CENTER_CROP
        }
        val tv = TextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = (120 * d).toInt()
        }
        val play = TextView(ctx).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = pad }
        }
        panel.addView(iv)
        panel.addView(tv)
        panel.addView(play)
        root = panel
        coverView = iv
        titleView = tv
        playView = play
    }

    private fun apply(title: String, cover: String?, playing: Boolean) {
        titleView?.text = title
        playView?.text = if (playing) "❚❚" else "▶"
        val iv = coverView
        if (iv == null || cover.isNullOrEmpty()) {
            iv?.setImageDrawable(null)
            return
        }
        if (cover == loadedCoverUrl) return // 封面未变不重拉
        loadedCoverUrl = cover
        val c = appCtx ?: return
        pool.execute {
            try {
                val raw = BitmapFactory.decodeStream(URL(cover).openStream())
                    ?: return@execute
                val size = statusBarHeight(c) * 2
                val bmp = Bitmap.createScaledBitmap(
                    raw, size, size, true,
                )
                main.post {
                    // 就绪时 URL 又变了（快速切歌）→ 丢弃旧图
                    if (shown && cover == loadedCoverUrl) {
                        coverView?.setImageBitmap(bmp)
                    }
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun statusBarHeight(ctx: Context): Int {
        val id = ctx.resources.getIdentifier("status_bar_height", "dimen", "android")
        return if (id > 0) ctx.resources.getDimensionPixelSize(id)
        else (24 * ctx.resources.displayMetrics.density).toInt()
    }

    /** 回前台强制收岛（MainActivity.onResume 直调兜底：Dart 侧生命周期
     *  回调可能时序错后，实测热启动下岛残留叠在前台内容上） */
    @JvmStatic
    fun forceHideIfShowing() = hide()
}
