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
 * 蜘蛛原生弹窗（Koreplay / FongMi 走法）：蜘蛛的 dialog JSON 直接在 Kotlin
 * 侧渲染成 framework AlertDialog，不走 Dart/Flutter 往返。
 *
 * 协议（与 FongMi SpiderDialog 同款，蜘蛛侧 catvod Dialog.show 调
 * Runtime.dialog(options, callback) 进来）：
 * - options：{title, message, qrcode, image, inputs[], buttons[],
 *   cancelable, copyable}；回结果 {"button": id, "values": {name: value}}。
 * - qrcode 是待编码的文本（不是图片），本机用 ZXing 生成二维码位图。
 * - image 是 base64 图片 data URI（data:image/...;base64,...）。
 * - inputs：text / textarea / password / number / phone（输入框）、
 *   select（下拉单选）；multiselect 不支持（蜘蛛没在用，来了就报错）。
 * - buttons：1~3 个；close=false 的按钮走 callback 回蜘蛛拿更新 JSON
 *   （qrcode / message / image / values / close）就地刷新，不关框。
 * - 没给 buttons 时默认确定 + 取消；关框/取消回 null。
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
        if (activity == null) {
            result.completeExceptionally(
                IllegalStateException("No Activity available for dialog"),
            )
            return result
        }
        main.post {
            try {
                Request(activity, result, callback).show(options)
            } catch (e: Throwable) {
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
            bindInputs(content, if (json.has("inputs")) json.getJSONArray("inputs") else null)
            val scroll = ScrollView(activity).apply { addView(content) }
            builder.setView(scroll)
            bindButtons(builder, if (json.has("buttons")) json.getJSONArray("buttons") else null)
            val created = builder.create()
            created.setCancelable(flag(json, "cancelable", true))
            created.setOnDismissListener { result.complete(null) }
            dialog = created
            if (!result.isDone) {
                created.show()
                for ((which, opts) in buttons) {
                    created.getButton(which)?.setOnClickListener { onButton(which, opts) }
                }
                setEnabled(true)
                focusInput()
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
            if (code !is String || code.isBlank()) {
                throw IllegalArgumentException("Dialog qrcode must be a nonempty string")
            }
            val bitmap = qrBitmap(code, dp(220))
                ?: throw IllegalArgumentException("Dialog qrcode cannot be encoded")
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
            if (source !is String) {
                throw IllegalArgumentException("Dialog image must be a string")
            }
            if (source.isEmpty()) {
                imageView?.setImageDrawable(null)
                imageView?.visibility = View.GONE
                return
            }
            if (!source.startsWith("data:image/") || !source.contains(";base64,")) {
                throw IllegalArgumentException("Dialog image requires a base64 image data URI")
            }
            val bytes = Base64.decode(
                source.substringAfter(";base64,"),
                Base64.DEFAULT,
            )
            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                ?: throw IllegalArgumentException("Dialog image could not be decoded")
            imageView?.setImageBitmap(bitmap)
            imageView?.visibility = View.VISIBLE
        }

        private fun bindInputs(content: LinearLayout, fields: JSONArray?) {
            if (fields == null) return
            for (i in 0 until fields.length()) addInput(content, fields.getJSONObject(i))
        }

        private fun addInput(content: LinearLayout, field: JSONObject) {
            val name = field.getString("name")
            if (name.isBlank() || inputs.containsKey(name)) {
                throw IllegalArgumentException("Dialog input names must be nonempty and unique")
            }
            val type = field.optString("type", "text")
            val label = TextView(activity).apply { text = field.optString("label", name) }
            content.addView(
                label,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ),
            )
            val multiple = type == "multiselect"
            if (multiple) throw IllegalArgumentException("Unsupported dialog input type: multiselect")
            val view: View = if (type == "select") {
                createSelect()
            } else {
                createText(type)
            }
            content.addView(
                view,
                LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = dp(8) },
            )
            val min = inputLimit(field, "minLength", 0)
            val max = inputLimit(field, "maxLength", Int.MAX_VALUE)
            if (max < min) throw IllegalArgumentException("Invalid dialog input limits")
            val choices =
                if (view is Spinner) readChoices(field.getJSONArray("options")) else emptyList()
            val control = Input(
                view = view,
                required = flag(field, "required", false),
                min = min,
                max = max,
                choices = choices,
                initialEnabled = flag(field, "enabled", true),
            )
            if (view is Spinner) bindSelect(control, view)
            val value: Any = if (field.has("value")) field.get("value") else ""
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

        private fun readChoices(items: JSONArray): List<Choice> {
            if (items.length() == 0) {
                throw IllegalArgumentException("Dialog choices require at least one option")
            }
            val values = HashSet<String>()
            val choices = ArrayList<Choice>()
            for (i in 0 until items.length()) {
                val option = items.getJSONObject(i)
                val value = option.get("value")
                if (value !is String || value.isBlank() || !values.add(value)) {
                    throw IllegalArgumentException("Dialog option values must be nonempty unique strings")
                }
                val caption = if (option.has("label")) option.get("label") else value
                if (caption !is String || caption.isBlank()) {
                    throw IllegalArgumentException("Dialog option labels must be nonempty strings")
                }
                choices.add(Choice(value, caption))
            }
            return choices
        }

        private fun inputLimit(field: JSONObject, key: String, fallback: Int): Int {
            if (!field.has(key)) return fallback
            val value = field.get(key)
            if (value !is Number || value.toDouble() != value.toInt().toDouble() || value.toInt() < 0) {
                throw IllegalArgumentException("Invalid dialog input limit: $key")
            }
            return value.toInt()
        }

        private fun flag(json: JSONObject, name: String, fallback: Boolean): Boolean {
            if (!json.has(name)) return fallback
            val value = json.get(name)
            if (value !is Boolean) {
                throw IllegalArgumentException("Dialog $name must be a boolean")
            }
            return value
        }

        private fun inputType(type: String): Int {
            return when (type) {
                "text" -> InputType.TYPE_CLASS_TEXT
                "textarea" -> InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE
                "phone" -> InputType.TYPE_CLASS_PHONE
                "number" -> InputType.TYPE_CLASS_NUMBER
                "password" -> InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
                else -> throw IllegalArgumentException("Unsupported dialog input type: $type")
            }
        }

        private fun bindButtons(builder: AlertDialog.Builder, buttonsJson: JSONArray?) {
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
                    result.complete(null)
                }
                return
            }
            if (buttonsJson.length() < 1 || buttonsJson.length() > BUTTONS.size) {
                throw IllegalArgumentException("Dialog requires 1 to 3 buttons")
            }
            val ids = HashSet<String>()
            for (i in 0 until buttonsJson.length()) {
                addButton(builder, readButton(buttonsJson.getJSONObject(i), ids), BUTTONS[i])
            }
        }

        private fun readButton(button: JSONObject, ids: HashSet<String>): ButtonOptions {
            val id = button.getString("id")
            val label = button.getString("label")
            if (id.isBlank() || label.isBlank() || !ids.add(id)) {
                throw IllegalArgumentException("Dialog buttons require unique ids and nonempty labels")
            }
            val close = flag(button, "close", true)
            if (!close && callback == null) {
                throw IllegalArgumentException("Nonclosing dialog buttons require callback")
            }
            return ButtonOptions(
                id = id,
                label = label,
                close = close,
                fields = validateNames(
                    if (button.has("validate")) button.getJSONArray("validate") else null,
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
            if (names == null) return inputs.keys.toSet()
            val selected = HashSet<String>()
            for (i in 0 until names.length()) {
                val name = names.getString(i)
                if (!inputs.containsKey(name)) {
                    throw IllegalArgumentException("Unknown dialog input: $name")
                }
                selected.add(name)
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
                if (!validateInputs(button)) return
                val event = inputEvent(button.id)
                if (button.close || callback == null) {
                    result.complete(event)
                    close()
                } else {
                    startAction(which, button, event)
                }
            } catch (e: JSONException) {
                result.completeExceptionally(e)
            } catch (e: RuntimeException) {
                result.completeExceptionally(e)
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
                result.completeExceptionally(error)
                close()
                return
            }
            try {
                applyUpdate(
                    which,
                    button,
                    if (update == null) JSONObject() else JSONObject(update),
                )
            } catch (e: JSONException) {
                result.completeExceptionally(e)
                close()
            } catch (e: RuntimeException) {
                result.completeExceptionally(e)
                close()
            }
        }

        private fun applyUpdate(which: Int, button: ButtonOptions, patch: JSONObject) {
            if (patch.has("qrcode")) setQRCode(patch.get("qrcode"))
            if (patch.has("message")) setMessage(patch.getString("message"))
            if (patch.has("image")) setImage(patch.get("image"))
            applyValues(if (patch.has("values")) patch.getJSONObject("values") else null)
            setEnabled(true)
            val close = flag(patch, "close", button.close)
            if (close) {
                result.complete(inputEvent(button.id))
                close()
            } else {
                focusButton(which)
            }
        }

        private fun applyValues(values: JSONObject?) {
            if (values == null) return
            val updates = LinkedHashMap<Input, Any>()
            val keys = values.keys()
            while (keys.hasNext()) {
                val name = keys.next()
                val input = inputs[name]
                    ?: throw IllegalArgumentException("Unknown dialog input: $name")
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
            for (input in inputs.values) input.enabled = enabled && input.enabled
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
        initialEnabled: Boolean,
    ) {
        // `enabled` 属性的 setter 同时开关输入框本身：替代原来与属性
        // 合成 setter 签名冲突的显式 setEnabled() 方法（2.2.26 编译错）。
        var enabled: Boolean = initialEnabled
            set(value) {
                field = value
                view.isEnabled = value
            }

        var selected: String = ""

        fun value(): Any {
            return if (view is Spinner) {
                selected
            } else {
                (view as EditText).text.toString()
            }
        }

        fun checkValue(value: Any) {
            if (view is Spinner) {
                if (value !is String) {
                    throw IllegalArgumentException("Dialog input values must be strings")
                }
                getChoice(value)
            } else {
                if (value !is String) {
                    throw IllegalArgumentException("Dialog input values must be strings")
                }
            }
        }

        fun setValue(value: Any) {
            if (view is Spinner) {
                val choice = getChoice(value as String)
                val position = choices.indexOf(choice)
                (view as Spinner).setSelection(if (position >= 0) position else 0)
                selected = value as String
            } else {
                (view as EditText).setText(value as String)
            }
            clearError()
        }

        fun focus(): Boolean = view.requestFocus()

        fun clearError() {
            if (view is EditText) view.error = null
        }

        fun validate(): Boolean {
            val text = if (view is Spinner) selected else (view as EditText).text.toString()
            val length = text.codePointCount(0, text.length)
            if (required && text.isBlank()) {
                setError("必填")
            } else if (length > 0 && length < min) {
                setError("最少 $min 字")
            } else if (length > max) {
                setError("最多 $max 字")
            }
            return (view as? EditText)?.error == null
        }

        private fun setError(message: String?) {
            if (view is EditText) view.error = message
        }

        private fun getChoice(value: String): Choice? {
            if (value.isEmpty()) return null
            return choices.firstOrNull { it.value == value }
                ?: throw IllegalArgumentException("Unknown dialog select value: $value")
        }
    }
}
