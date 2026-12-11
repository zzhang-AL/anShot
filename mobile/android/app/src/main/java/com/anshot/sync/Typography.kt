package com.anshot.sync

import android.graphics.Typeface

/**
 * 排版字体令牌。
 */
internal object Typography {

    /** 标题 / 分组标题用：sans-serif-medium + BOLD。 */
    val mediumBold: Typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)

    /** 次级强调（胶囊、徽标、按钮）用：sans-serif-medium。 */
    val medium: Typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)

    /** 等宽（地址、房间口令、色值）用。 */
    val mono: Typeface = Typeface.MONOSPACE
}
