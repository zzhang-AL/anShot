package com.anshot.sync

import android.content.Context
import android.graphics.Typeface
import android.widget.TextView

/**
 * 排版令牌（Kotlin 侧 TextView 工厂）。
 *
 * 本项目零 XML layout、全部 `TextView(context).apply { … }` 代码构建，
 * 用 XML `textAppearance` 需要每次 `setTextAppearance` 且仍要二次覆盖字号字重，
 * 因此排版令牌收敛在这里：字号只保留 6 档、字重只保留 3 种。
 */
internal object Typography {

    /** 标题 / 分组标题用：sans-serif-medium + BOLD。 */
    val mediumBold: Typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)

    /** 次级强调（胶囊、徽标、按钮）用：sans-serif-medium。 */
    val medium: Typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)

    /** 等宽（地址、房间口令、色值）用。 */
    val mono: Typeface = Typeface.MONOSPACE

    const val SIZE_TITLE = 20f
    const val SIZE_SECTION = 16f
    const val SIZE_BODY = 15f
    const val SIZE_CAPTION = 13f
    const val SIZE_MICRO = 11.5f
    const val SIZE_MONO = 12.5f

    fun title(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_TITLE
        typeface = mediumBold
    }

    fun section(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_SECTION
        typeface = mediumBold
    }

    fun body(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_BODY
    }

    fun caption(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_CAPTION
    }

    fun micro(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_MICRO
    }

    fun mono(context: Context, text: CharSequence = ""): TextView = TextView(context).apply {
        this.text = text
        textSize = SIZE_MONO
        typeface = mono
    }
}
