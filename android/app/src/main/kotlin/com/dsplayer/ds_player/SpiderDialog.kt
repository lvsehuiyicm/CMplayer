package com.dsplayer.ds_player

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.DialogInterface
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.Base64
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.AdapterView
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Spinner
import android.widget.TextView
import com.github.catvod.Runtime
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.MultiFormatWriter
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import java.util.EnumMap
import java.util.concurrent.CompletableFuture
import java.util.function.Function

/**
 * JSON 标量转文本（容错解析共用）：字符串原样，数字/布尔 toString，
 * 其余（含 JSONObject.NULL）空串。
 */
private fun scalarText(value: Any?): String {
    return when (value) {
        is String -> value
        is Number, is Boolean -> value.toString()
        else -> ""
    }
}

/**
 * 蜘蛛原生弹窗（2.2.26 建、2.2.38 删、2.2.42 接回并加取证与容错）：
 * 蜘蛛的 dialog JSON 直接在 Kotlin 侧渲染成 framework AlertDialog，
 * 不走 Dart/Flutter 往返。
 *
 * 协议（蜘蛛侧 catvod Dialog.show 调 Runtime.dialog(options, callback)
 * 进来；JSON 契约与 FongMi SpiderDialog 同款，本实现为 CMplayer 自研）：
 * - options：{title, message, qrcode, image, inputs[], buttons[],
 *   cancelable, copyable}；回结果 {"button": id, "values": {name: value}}。
 * - qrcode 是待编码的文本（不是图片），本机用 ZXing 生成二维码位图；
 *   若给的是 data:image 的 base64 串，按图片处理。
 * - image 是 base64 图片 data URI（data:image/...;base64,...）。
 * - inputs：text / textarea / password / number / phone（输入框）、
 *   select（下拉单选）、multiselect（勾选多选）。
 * - buttons：1~3 个走 AlertDialog 原生按钮；超过 3 个改成内容区竖排
 *   按钮列表（网盘列表这类长列表蜘蛛可能按按钮发）。close=false 的
 *   按钮走 callback 回蜘蛛拿更新 JSON（qrcode / message / image /
 *   values / close）就地刷新，不关框。
 * - 没给 buttons 时默认确定 + 取消；关框/取消回 null。
 *
 * 容错（2.2.42）：蜘蛛的 JSON 形状未必与契约严丝合缝（选项值是数字、
 * 开关是 1/0、选项是纯字符串数组、输入没给 name 等），一律宽容处理
 * 并把原始 options 与每一步结果记进 DialogTrace——2.2.26 时框一次
 * 没出来过，这版先看清蜘蛛到底发了什么，再谈修形。
 *
 * 线程：蜘蛛工作线程调进来，建 future 立刻返回；框的创建/显示一律主线程。
 * future 被取消（蜘蛛关了 Dialog）时主线程关框。Dart 侧蜘蛛弹窗服务
 * （lib/services/jar_plugin/spider_dialog*）自此休眠，不再被调用。
 */
object SpiderDialog {

    private val main = Handler(Looper.getMainLooper())
    private val BUTTONS = intArrayOf(
        DialogInterface.BUTTON_POSITIVE,
        DialogInterface.BUTTON_NEGATIVE,
        DialogInterface.BUTTON_NEUTRAL,
    )

    fun show(
        options: String,
        callback: Function<String, CompletableFuture<String>>?,
    ): CompletableFuture<String> {
        val result = CompletableFuture<String>()
        val activity = Runtime.activity()
        // 取证：先记原始 options（解析失败也要看得见蜘蛛发了什么）。
        DialogTrace.log(
            "dialog-show",
            "activity=${activity?.javaClass?.simpleName ?: "null"} " +
                "callback=${callback != null} options=$options",
        )
        if (activity == null) {
            DialogTrace.log("dialog-error", "No Activity available for dialog")
            result.completeExceptionally(
                IllegalStateException("No Activity available for dialog"),
            )
            return result
        }
        main.post {
            try {
                Request(activity, result, callback).show(options)
            } catch (e: Throwable) {
                DialogTrace.log(
                    "dialog-error",
                    "show failed: ${e.javaClass.simpleName}: ${e.message}",
                )
                result.completeExceptionally(e)
            }
        }
        return result
    }

    private class Request(
        private val activity: Activity,
        private val result: CompletableFuture<String>,
        private val callback: Function<String, CompletableFuture<String>>?,
    ) {
        private val inputs = LinkedHashMap<String, Input>()
        private val buttons = LinkedHashMap<Int, ButtonOptions>()
        // buttons 超过 3 个时改竖排列表按钮（网盘列表这类长列表）；
        // 与原生按钮二选一，setEnabled 两边都管。
        private val listButtons = ArrayList<Button>()
        // 与 listButtons 同下标的按钮声明：更新包 buttons 补丁与
        // setEnabled 都要按声明的 enabled 开关列表按钮。
        private val listButtonOptions = ArrayList<ButtonOptions>()
        private var dialog: AlertDialog? = null
        private var messageView: TextView? = null
        private var copyButton: Button? = null
        private var qrcodeView: ImageView? = null
        private var imageView: ImageView? = null
        private var busy: CompletableFuture<String>? = null
        // 嵌套类拿不到外层 object 的 main Handler，自己持一个主线程 Handler。
        private val mainHandler = Handler(Looper.getMainLooper())

        fun show(options: String) {
            if (result.isDone) return
            // 蜘蛛关了 Dialog 会取消 future，主线程关框。
            result.whenComplete { _, _ ->
                if (result.isCancelled) mainHandler.post { close() }
            }
            val json = JSONObject(options)
            val builder = AlertDialog.Builder(activity)
                .setTitle(json.optString("title"))
            val content = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(24), dp(8), dp(24), dp(8))
            }
            bindMessage(content, flag(json, "copyable", false))
            setMessage(json.optString("message"))
            qrcodeView = addImage(content)
            imageView = addImage(content)
            if (json.has("qrcode")) setQRCode(json.get("qrcode"))
            if (json.has("image")) setImage(json.get("image"))
            bindInputs(content, json.optJSONArray("inputs"))
            val scroll = ScrollView(activity).apply { addView(content) }
            builder.setView(scroll)
            bindButtons(builder, content, json.optJSONArray("buttons"))
            val created = builder.create()
            created.setCancelable(flag(json, "cancelable", true))
            created.setOnDismissListener {
                DialogTrace.log("dialog-dismiss", "title=${json.optString("title")}")
                result.complete(null)
            }
            dialog = created
            if (!result.isDone) {
                created.show()
                for ((which, opts) in buttons) {
                    created.getButton(which)?.setOnClickListener { onButton(which, opts) }
                }
                setEnabled(true)
                focusInput()
                DialogTrace.log(
                    "dialog-shown",
                    "title=${json.optString("title")} inputs=${inputs.size} " +
                        "buttons=${buttons.size} listButtons=${listButtons.size}",
                )
            }
        }

        private fun dp(value: Int): Int =
            (value * activity.resources.displayMetrics.density).toInt()

        private fun bindMessage(content: LinearLayout, copyable: Boolean) {
            val view = TextView(activity).apply {
                setPadding(0, 0, 0, dp(8))
            }
            content.addView(
                view,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            messageView = view
            if (!copyable) return
            val copy = Button(activity).apply {
                setText(android.R.string.copy)
                setOnClickListener {
                    val manager =
                        activity.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    manager.setPrimaryClip(
                        ClipData.newPlainText(null, messageView?.text.toString()),
                    )
                }
            }
            val params = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ).apply { gravity = Gravity.END }
            content.addView(copy, params)
            copyButton = copy
        }

        private fun setMessage(text: String) {
            messageView?.text = text
            val visible = if (text.isEmpty()) View.GONE else View.VISIBLE
            messageView?.visibility = visible
            copyButton?.visibility = visible
        }

        private fun addImage(content: LinearLayout): ImageView {
            val view = ImageView(activity).apply {
                visibility = View.GONE
                scaleType = ImageView.ScaleType.FIT_CENTER
            }
            val params = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(220),
            ).apply {
                topMargin = dp(8)
                bottomMargin = dp(8)
            }
            content.addView(view, params)
            return view
        }

        private fun setQRCode(code: Any) {
            // 容错：qrcode 给的若是 base64 图片串，按图片显示；非字符串
            // 记日志忽略，不让整个框陪葬。
            if (code !is String || code.isBlank()) {
                DialogTrace.log("dialog-warn", "qrcode ignored: not a nonempty string")
                return
            }
            if (code.startsWith("data:image/")) {
                setImage(code)
                return
            }
            val bitmap = qrBitmap(code, dp(220))
            if (bitmap == null) {
                DialogTrace.log("dialog-warn", "qrcode ignored: cannot be encoded")
                return
            }
            qrcodeView?.setImageBitmap(bitmap)
            qrcodeView?.contentDescription = code
            qrcodeView?.visibility = View.VISIBLE
        }

        private fun qrBitmap(content: String, sizePx: Int): Bitmap? {
            return try {
                val hints = EnumMap<EncodeHintType, Any>(EncodeHintType::class.java)
                hints[EncodeHintType.CHARACTER_SET] = "UTF-8"
                hints[EncodeHintType.MARGIN] = 4
                val matrix = MultiFormatWriter().encode(
                    content,
                    BarcodeFormat.QR_CODE,
                    0,
                    0,
                    hints,
                )
                val width = maxOf(sizePx, matrix.width)
                val module = width / matrix.width
                val offset = (width - matrix.width * module) / 2
                val bitmap =
                    Bitmap.createBitmap(width, width, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(bitmap)
                canvas.drawColor(Color.WHITE)
                val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.BLACK }
                for (y in 0 until matrix.height) {
                    for (x in 0 until matrix.width) {
                        if (!matrix.get(x, y)) continue
                        val left = (offset + x * module).toFloat()
                        val top = (offset + y * module).toFloat()
                        canvas.drawRect(
                            left,
                            top,
                            left + module,
                            top + module,
                            paint,
                        )
                    }
                }
                bitmap
            } catch (e: Exception) {
                null
            }
        }

        private fun setImage(source: Any) {
            // 容错：非 base64 data URI（比如 http 图片地址）记日志忽略，
            // 框照常弹（扫码登录靠 qrcode 字段，不靠这个）。
            if (source !is String) {
                DialogTrace.log("dialog-warn", "image ignored: not a string")
                return
            }
            if (source.isEmpty()) {
                imageView?.setImageDrawable(null)
                imageView?.visibility = View.GONE
                return
            }
            if (!source.startsWith("data:image/") || !source.contains(";base64,")) {
                DialogTrace.log(
                    "dialog-warn",
                    "image ignored: not a base64 data URI: ${source.take(80)}",
                )
                return
            }
            val bitmap = try {
                val bytes = Base64.decode(
                    source.substringAfter(";base64,"),
                    Base64.DEFAULT,
                )
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
            } catch (_: Exception) {
                null
            }
            if (bitmap == null) {
                DialogTrace.log("dialog-warn", "image ignored: could not be decoded")
                return
            }
            imageView?.setImageBitmap(bitmap)
            imageView?.visibility = View.VISIBLE
        }

        private fun bindInputs(content: LinearLayout, fields: JSONArray?) {
            if (fields == null) return
            for (i in 0 until fields.length()) {
                try {
                    addInput(content, fields.getJSONObject(i), i)
                } catch (e: Throwable) {
                    // 单个输入建不出来只跳过它，不让整个框陪葬；形状记日志。
                    DialogTrace.log(
                        "dialog-warn",
                        "input[$i] skipped: ${e.javaClass.simpleName}: ${e.message}",
                    )
                }
            }
        }

        private fun addInput(content: LinearLayout, field: JSONObject, index: Int) {
            // 容错：没给 name 就编一个；重名加后缀。蜘蛛回读 values 时
            // 按 name 取，它没给 name 就不可能按名取，编名无害。
            var name = field.optString("name")
            if (name.isBlank()) name = "input_$index"
            if (inputs.containsKey(name)) name = "${name}_$index"
            val type = field.optString("type", "text")
            val multiple = type == "multiselect"
            val label = TextView(activity).apply { text = field.optString("label", name) }
            content.addView(
                label,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            val choices = if (type == "select" || multiple) {
                readChoices(field.optJSONArray("options"))
            } else {
                emptyList()
            }
            val view: View = when (type) {
                "select" -> createSelect()
                "multiselect" -> createMultiSelect(choices)
                else -> createText(type)
            }
            content.addView(
                view,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) },
            )
            val min = inputLimit(
                field,
                if (multiple) "minItems" else "minLength",
                inputLimit(field, "minLength", 0),
            )
            val max = maxOf(
                inputLimit(
                    field,
                    if (multiple) "maxItems" else "maxLength",
                    inputLimit(field, "maxLength", Int.MAX_VALUE),
                ),
                min,
            )
            val control = Input(
                view = view,
                required = flag(field, "required", false),
                min = min,
                max = max,
                choices = choices,
                multiple = multiple,
                initialEnabled = flag(field, "enabled", true),
            )
            if (view is Spinner) bindSelect(control, view)
            if (multiple) bindMultiSelect(control, view)
            val value: Any = when {
                field.has("value") -> field.get("value")
                multiple -> JSONArray()
                else -> ""
            }
            control.checkValue(value)
            control.setValue(value)
            inputs[name] = control
        }

        private fun createText(type: String): EditText {
            return EditText(activity).apply {
                inputType = inputType(type)
                isSingleLine = type != "textarea"
                if (type == "textarea") {
                    minLines = 3
                    gravity = Gravity.TOP or Gravity.START
                }
            }
        }

        private fun createSelect(): Spinner {
            // 选项由 bindSelect 填（要先读 options）。
            return Spinner(activity)
        }

        private fun bindSelect(control: Input, spinner: Spinner) {
            val labels = control.choices.map { it.label }
            spinner.adapter = ArrayAdapter(
                activity,
                android.R.layout.simple_spinner_dropdown_item,
                labels,
            )
            spinner.onItemSelectedListener = object : AdapterView.OnItemSelectedListener {
                override fun onItemSelected(
                    parent: AdapterView<*>,
                    view: View?,
                    position: Int,
                    id: Long,
                ) {
                    control.selected = control.choices.getOrNull(position)?.value ?: ""
                }

                override fun onNothingSelected(parent: AdapterView<*>) {}
            }
        }

        private fun createMultiSelect(choices: List<Choice>): LinearLayout {
            // 竖排勾选框：每个选项一个 CheckBox，tag 存选项 value。
            return LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                for (choice in choices) {
                    addView(
                        CheckBox(activity).apply {
                            text = choice.label
                            tag = choice.value
                        },
                        LinearLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.WRAP_CONTENT,
                        ),
                    )
                }
            }
        }

        private fun bindMultiSelect(control: Input, container: View) {
            val group = container as? ViewGroup ?: return
            for (i in 0 until group.childCount) {
                val box = group.getChildAt(i) as? CheckBox ?: continue
                box.setOnCheckedChangeListener { _, isChecked ->
                    val value = box.tag?.toString() ?: return@setOnCheckedChangeListener
                    if (isChecked) control.checked.add(value) else control.checked.remove(value)
                }
            }
        }

        private fun readChoices(items: JSONArray?): List<Choice> {
            // 容错：选项可以是 {value,label} 对象、纯字符串，或值是
            // 数字/布尔（转字符串）；空值/重值跳过不报错。options 缺失
            // 或为空回空列表（select 显示空下拉，框照常弹）。
            if (items == null) return emptyList()
            val values = HashSet<String>()
            val choices = ArrayList<Choice>()
            for (i in 0 until items.length()) {
                val raw = items.opt(i) ?: continue
                val value: String
                val label: String
                when (raw) {
                    is JSONObject -> {
                        value = scalarText(raw.opt("value"))
                        label = scalarText(raw.opt("label")).ifBlank { value }
                    }
                    else -> {
                        value = scalarText(raw)
                        label = value
                    }
                }
                if (value.isBlank() || !values.add(value)) continue
                choices.add(Choice(value, label.ifBlank { value }))
            }
            return choices
        }

        private fun inputLimit(field: JSONObject, key: String, fallback: Int): Int {
            // 容错：非数字/负数/小数一律回落，不报错。
            if (!field.has(key)) return fallback
            val value = field.opt(key)
            if (value !is Number) return fallback
            val asInt = value.toInt()
            return if (asInt < 0 || value.toDouble() != asInt.toDouble()) fallback else asInt
        }

        private fun flag(json: JSONObject, name: String, fallback: Boolean): Boolean {
            // 容错：开关接受布尔、数字（非 0 为真）、字符串 true/1。
            if (!json.has(name)) return fallback
            return when (val value = json.opt(name)) {
                is Boolean -> value
                is Number -> value.toInt() != 0
                is String -> value.equals("true", true) || value == "1"
                else -> fallback
            }
        }

        private fun inputType(type: String): Int {
            return when (type) {
                "textarea" -> InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
                "phone" -> InputType.TYPE_CLASS_PHONE
                "number" -> InputType.TYPE_CLASS_NUMBER
                "password" -> InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
                // text 与未知类型一律普通文本框，不报错。
                else -> InputType.TYPE_CLASS_TEXT
            }
        }

        private fun bindButtons(
            builder: AlertDialog.Builder,
            content: LinearLayout,
            buttonsJson: JSONArray?,
        ) {
            if (buttonsJson == null) {
                addButton(
                    builder,
                    ButtonOptions(
                        id = "ok",
                        label = activity.getString(android.R.string.ok),
                        close = true,
                        fields = inputs.keys.toSet(),
                        enabled = true,
                    ),
                    DialogInterface.BUTTON_POSITIVE,
                )
                builder.setNegativeButton(android.R.string.cancel) { _, _ ->
                    DialogTrace.log("dialog-button", "id=cancel (default)")
                    result.complete(null)
                }
                return
            }
            val ids = HashSet<String>()
            val parsed = ArrayList<ButtonOptions>()
            for (i in 0 until buttonsJson.length()) {
                val obj = buttonsJson.optJSONObject(i) ?: continue
                parsed.add(readButton(obj, ids, i))
            }
            if (parsed.isEmpty()) {
                // buttons 给了但一个都没解析出来：回落确定+取消，不报错。
                DialogTrace.log("dialog-warn", "buttons unparsable, fallback ok/cancel")
                bindButtons(builder, content, null)
                return
            }
            if (parsed.size <= BUTTONS.size) {
                for (i in parsed.indices) addButton(builder, parsed[i], BUTTONS[i])
                return
            }
            // 超过 3 个（网盘列表这类长列表）：内容区竖排按钮列表，
            // 点哪个走哪个的 button 事件；关框靠 cancelable/返回键。
            DialogTrace.log("dialog-warn", "buttons=${parsed.size} > 3, list mode")
            for (opts in parsed) {
                val button = Button(activity).apply {
                    text = opts.label
                    isEnabled = opts.enabled
                    setOnClickListener { onButton(DialogInterface.BUTTON_POSITIVE, opts) }
                }
                listButtonOptions.add(opts)
                content.addView(
                    button,
                    LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                    ).apply { bottomMargin = dp(4) },
                )
                listButtons.add(button)
            }
        }

        private fun readButton(button: JSONObject, ids: HashSet<String>, index: Int): ButtonOptions {
            // 容错：没 id 编一个、没 label 用 id、重 id 加后缀；
            // close=false 但没 callback 时按关框处理，不报错。
            var id = scalarText(button.opt("id"))
            if (id.isBlank()) id = "btn_$index"
            if (!ids.add(id)) id = "${id}_$index"
            val label = scalarText(button.opt("label")).ifBlank { id }
            val close = flag(button, "close", true) || callback == null
            return ButtonOptions(
                id = id,
                label = label,
                close = close,
                fields = validateNames(
                    if (button.has("validate")) button.optJSONArray("validate") else null,
                ),
                enabled = flag(button, "enabled", true),
            )
        }

        private fun addButton(
            builder: AlertDialog.Builder,
            button: ButtonOptions,
            which: Int,
        ) {
            buttons[which] = button
            when (which) {
                DialogInterface.BUTTON_POSITIVE ->
                    builder.setPositiveButton(button.label, null)

                DialogInterface.BUTTON_NEGATIVE ->
                    builder.setNegativeButton(button.label, null)

                DialogInterface.BUTTON_NEUTRAL ->
                    builder.setNeutralButton(button.label, null)
            }
        }

        private fun validateNames(names: JSONArray?): Set<String> {
            // 容错：validate 里写了不存在的输入名就忽略那一条。
            if (names == null) return inputs.keys.toSet()
            val selected = HashSet<String>()
            for (i in 0 until names.length()) {
                val name = scalarText(names.opt(i))
                if (inputs.containsKey(name)) selected.add(name)
            }
            return selected
        }

        private fun validateInputs(button: ButtonOptions): Boolean {
            var first: Input? = null
            for ((name, field) in inputs) {
                field.clearError()
                if (field.enabled && button.fields.contains(name) && !field.validate() && first == null) {
                    first = field
                }
            }
            first?.focus()
            return first == null
        }

        private fun onButton(which: Int, button: ButtonOptions) {
            if (result.isDone || busy != null || !button.enabled) return
            try {
                if (!validateInputs(button)) {
                    DialogTrace.log("dialog-warn", "button=${button.id} validation failed")
                    return
                }
                val event = inputEvent(button.id)
                DialogTrace.log("dialog-button", "event=$event")
                if (button.close || callback == null) {
                    DialogTrace.log("dialog-complete", "result=$event")
                    result.complete(event)
                    close()
                } else {
                    startAction(which, button, event)
                }
            } catch (e: JSONException) {
                DialogTrace.log("dialog-error", "button failed: ${e.message}")
                result.completeExceptionally(e)
                close()
            } catch (e: RuntimeException) {
                DialogTrace.log("dialog-error", "button failed: ${e.message}")
                result.completeExceptionally(e)
                close()
            }
        }

        private fun inputEvent(which: String): String {
            val values = JSONObject()
            for ((name, input) in inputs) values.put(name, input.value())
            return JSONObject().put("button", which).put("values", values).toString()
        }

        private fun startAction(which: Int, button: ButtonOptions, event: String) {
            setEnabled(false)
            val action = callback!!.apply(event)
            busy = action
            action.whenComplete { update, error ->
                mainHandler.post { completeAction(action, which, button, update, error) }
            }
        }

        private fun completeAction(
            current: CompletableFuture<String>,
            which: Int,
            button: ButtonOptions,
            update: String?,
            error: Throwable?,
        ) {
            if (result.isDone || busy !== current) return
            busy = null
            if (error != null) {
                DialogTrace.log(
                    "dialog-error",
                    "callback failed: ${error.javaClass.simpleName}: ${error.message}",
                )
                result.completeExceptionally(error)
                close()
                return
            }
            DialogTrace.log("dialog-update", "update=${update ?: "null"}")
            try {
                applyUpdate(
                    which,
                    button,
                    if (update == null) JSONObject() else JSONObject(update),
                )
            } catch (e: JSONException) {
                DialogTrace.log("dialog-error", "update failed: ${e.message}")
                result.completeExceptionally(e)
                close()
            } catch (e: RuntimeException) {
                DialogTrace.log("dialog-error", "update failed: ${e.message}")
                result.completeExceptionally(e)
                close()
            }
        }

        private fun applyUpdate(which: Int, button: ButtonOptions, patch: JSONObject) {
            if (patch.has("qrcode")) setQRCode(patch.get("qrcode"))
            if (patch.has("message")) setMessage(scalarText(patch.opt("message")))
            if (patch.has("image")) setImage(patch.get("image"))
            applyValues(if (patch.has("values")) patch.optJSONObject("values") else null)
            applyEnabledPatch(patch)
            setEnabled(true)
            val invalid = applyErrors(
                if (patch.has("errors")) patch.optJSONObject("errors") else null,
            )
            val close = flag(patch, "close", button.close)
            if (close && !invalid) {
                val event = inputEvent(button.id)
                DialogTrace.log("dialog-complete", "result=$event")
                result.complete(event)
                close()
            } else {
                focusButton(which)
            }
        }

        /** 更新包 inputs/buttons 补丁：改蜘蛛声明的可用状态（容错：未知项跳过）。 */
        private fun applyEnabledPatch(patch: JSONObject) {
            val inputStates = patch.optJSONArray("inputs")
            if (inputStates != null) {
                for (i in 0 until inputStates.length()) {
                    val entry = inputStates.optJSONObject(i) ?: continue
                    val name = scalarText(entry.opt("name"))
                    val input = inputs[name]
                    if (input == null) {
                        DialogTrace.log("dialog-warn", "update enabled for unknown input: $name")
                        continue
                    }
                    input.configEnabled = flag(entry, "enabled", input.configEnabled)
                }
            }
            val buttonStates = patch.optJSONArray("buttons")
            if (buttonStates != null) {
                for (i in 0 until buttonStates.length()) {
                    val entry = buttonStates.optJSONObject(i) ?: continue
                    val id = scalarText(entry.opt("id"))
                    val target = buttons.values.firstOrNull { it.id == id }
                        ?: listButtonOptions.firstOrNull { it.id == id }
                    if (target == null) {
                        DialogTrace.log("dialog-warn", "update enabled for unknown button: $id")
                        continue
                    }
                    target.enabled = flag(entry, "enabled", target.enabled)
                }
            }
        }

        /** 更新包 errors 补丁：错误落到对应输入框；有错不关框（回 true）。 */
        private fun applyErrors(errors: JSONObject?): Boolean {
            if (errors == null) return false
            var first: Input? = null
            var invalid = false
            val keys = errors.keys()
            while (keys.hasNext()) {
                val name = keys.next()
                val input = inputs[name]
                if (input == null) {
                    DialogTrace.log("dialog-warn", "update error for unknown input: $name")
                    continue
                }
                val error = if (errors.isNull(name)) null else scalarText(errors.opt(name))
                input.showError(error)
                if (!error.isNullOrEmpty()) {
                    invalid = true
                    if (input.enabled && first == null) first = input
                }
            }
            first?.focus()
            return invalid
        }

        private fun applyValues(values: JSONObject?) {
            if (values == null) return
            val updates = LinkedHashMap<Input, Any>()
            val keys = values.keys()
            while (keys.hasNext()) {
                val name = keys.next()
                val input = inputs[name]
                if (input == null) {
                    // 容错：蜘蛛回了不存在的输入名，记日志跳过。
                    DialogTrace.log("dialog-warn", "update value for unknown input: $name")
                    continue
                }
                val value = values.get(name)
                input.checkValue(value)
                updates[input] = value
            }
            for ((input, value) in updates) input.setValue(value)
        }

        private fun setEnabled(enabled: Boolean) {
            for (which in BUTTONS) {
                val button = dialog?.getButton(which)
                val options = buttons[which]
                button?.isEnabled = enabled && (options == null || options.enabled)
            }
            for (i in listButtons.indices) {
                listButtons[i].isEnabled = enabled && listButtonOptions[i].enabled
            }
            for (input in inputs.values) input.setBusyEnabled(enabled)
            copyButton?.isEnabled = enabled
        }

        private fun focusInput() {
            for (input in inputs.values) {
                if (input.enabled && input.focus()) return
            }
        }

        private fun focusButton(selected: Int) {
            val button = dialog?.getButton(selected)
            if (button != null && button.isEnabled && button.requestFocus()) return
            for (which in BUTTONS) {
                val other = dialog?.getButton(which)
                if (other != null && other.isEnabled && other.requestFocus()) return
            }
            focusInput()
        }

        private fun close() {
            dialog?.dismiss()
            dialog = null
            messageView = null
            copyButton = null
            qrcodeView = null
            imageView = null
            inputs.clear()
            buttons.clear()
            listButtons.clear()
            listButtonOptions.clear()
            busy = null
        }
    }

    private class ButtonOptions(
        val id: String,
        val label: String,
        val close: Boolean,
        val fields: Set<String>,
        var enabled: Boolean,
    )

    private class Choice(val value: String, val label: String) {
        override fun toString(): String = label
    }

    private class Input(
        private val view: View,
        private val required: Boolean,
        private val min: Int,
        private val max: Int,
        val choices: List<Choice>,
        val multiple: Boolean,
        initialEnabled: Boolean,
    ) {
        // 蜘蛛声明的可用状态（建框的 enabled 与更新包 inputs 补丁改它），
        // 与「忙碌时临时禁用」分开记：旧写法把两者写进同一个属性，
        // setEnabled(false) 后再 setEnabled(true) 算出 true && false，
        // 一次非关闭按钮往返后输入框从此全灰（2.2.48 修）。
        // multiselect 的 view 是勾选框容器，子勾选框一并开关。
        var configEnabled: Boolean = initialEnabled
            set(value) {
                field = value
                applyViewEnabled()
            }

        private var busyEnabled: Boolean = true

        /** 当前是否可用：蜘蛛声明可用且不在忙碌禁用中。 */
        val enabled: Boolean
            get() = configEnabled && busyEnabled

        init {
            applyViewEnabled()
        }

        /** 忙碌开关：只动控件本身，不覆盖蜘蛛声明的可用状态。 */
        fun setBusyEnabled(enabled: Boolean) {
            busyEnabled = enabled
            applyViewEnabled()
        }

        private fun applyViewEnabled() {
            val value = configEnabled && busyEnabled
            view.isEnabled = value
            val group = view as? ViewGroup ?: return
            for (i in 0 until group.childCount) group.getChildAt(i).isEnabled = value
        }

        /** 更新包 errors 补丁落到输入框上（文本框显示红字，其余只记状态）。 */
        fun showError(message: String?) {
            setError(message)
        }

        var selected: String = ""

        // multiselect 已勾选的选项 value 集（顺序按勾选先后）。
        val checked: MutableSet<String> = LinkedHashSet()

        fun value(): Any {
            return when {
                multiple -> JSONArray(checked.toList())
                view is Spinner -> selected
                else -> (view as? EditText)?.text?.toString() ?: ""
            }
        }

        /** 容错：任何形状都不抛，真正的归一化在 setValue 里做。 */
        fun checkValue(value: Any) {
            // 保留方法位（addInput/applyValues 调用点不变）；未知形状
            // 由 setValue 宽容处理，这里不拦截。
        }

        fun setValue(value: Any) {
            when {
                multiple -> {
                    checked.clear()
                    val wanted = ArrayList<String>()
                    when (value) {
                        is JSONArray -> for (i in 0 until value.length()) {
                            wanted.add(scalarText(value.opt(i)))
                        }
                        else -> wanted.add(scalarText(value))
                    }
                    for (item in wanted) {
                        if (item.isNotEmpty() && choices.any { it.value == item }) {
                            checked.add(item)
                        }
                    }
                    syncCheckBoxes()
                }
                view is Spinner -> {
                    val text = scalarText(value)
                    val choice = getChoice(text)
                    if (choice != null) {
                        val position = choices.indexOf(choice)
                        (view as Spinner).setSelection(if (position >= 0) position else 0)
                        selected = text
                    } else if (text.isNotEmpty()) {
                        DialogTrace.log("dialog-warn", "select value unknown: $text")
                    }
                }
                else -> (view as? EditText)?.setText(scalarText(value))
            }
            clearError()
        }

        private fun syncCheckBoxes() {
            val group = view as? ViewGroup ?: return
            for (i in 0 until group.childCount) {
                val box = group.getChildAt(i) as? CheckBox ?: continue
                val tag = box.tag as? String
                box.isChecked = tag != null && checked.contains(tag)
            }
        }

        fun focus(): Boolean {
            if (view.requestFocus()) return true
            val group = view as? ViewGroup ?: return false
            for (i in 0 until group.childCount) {
                if (group.getChildAt(i).requestFocus()) return true
            }
            return false
        }

        fun clearError() {
            if (view is EditText) view.error = null
        }

        fun validate(): Boolean {
            val length: Int
            val blank: Boolean
            when {
                multiple -> {
                    length = checked.size
                    blank = checked.isEmpty()
                }
                view is Spinner -> {
                    length = selected.codePointCount(0, selected.length)
                    blank = selected.isBlank()
                }
                else -> {
                    val text = (view as? EditText)?.text?.toString() ?: ""
                    length = text.codePointCount(0, text.length)
                    blank = text.isBlank()
                }
            }
            var ok = true
            if (required && blank) {
                setError("必填")
                ok = false
            } else if (length > 0 && length < min) {
                setError(if (multiple) "最少选 $min 项" else "最少 $min 字")
                ok = false
            } else if (length > max) {
                setError(if (multiple) "最多选 $max 项" else "最多 $max 字")
                ok = false
            }
            return ok
        }

        private fun setError(message: String?) {
            if (view is EditText) view.error = message
        }

        private fun getChoice(value: String): Choice? {
            if (value.isEmpty()) return null
            return choices.firstOrNull { it.value == value }
        }
    }
}
