package com.anshot.sync

import android.content.Context
import androidx.annotation.StringRes

/**
 * 连接状态 → 界面文案的唯一映射层。
 *
 * - 输入是结构化的 [SyncStatus]（`state` / `errorCode` / `retryInSec` / `channel`）与两个开关位；
 * - 输出是资源 id + 参数，不持有 Context，因此可被纯 JVM 单测锁定；
 * - `state == IDLE` 且 `connected == false` 时视为「旧版 :sync 进程未提供结构化状态」，
 *   按 `label` 关键字回落推断（跨版本兼容），正常路径不解析 label。
 */
internal object StatusPresenter {

    enum class Tone { ONLINE, WARN, OFFLINE, DANGER }

    sealed class Text {
        data class Plain(@param:StringRes val resId: Int) : Text()
        data class Arg1(@param:StringRes val resId: Int, val arg1: String) : Text()
        data class Arg2(@param:StringRes val resId: Int, val arg1: String, val arg2: String) : Text()
        data class Raw(val value: String) : Text()
    }

    data class Presentation(
        val tone: Tone,
        val pill: Text,
        val title: Text,
        val detail: Text,
        val needsKeyFix: Boolean = false
    )

    fun present(status: SyncStatus, isEnabled: Boolean, isConfigured: Boolean): Presentation {
        if (!isConfigured) {
            return Presentation(
                tone = Tone.OFFLINE,
                pill = Text.Plain(R.string.status_pill_not_configured),
                title = Text.Plain(R.string.settings_status_not_configured),
                detail = Text.Plain(R.string.settings_status_not_configured_sub)
            )
        }
        if (!isEnabled) {
            return Presentation(
                tone = Tone.OFFLINE,
                pill = Text.Plain(R.string.status_pill_paused),
                title = Text.Plain(R.string.settings_status_paused),
                detail = Text.Plain(R.string.settings_status_paused_sub)
            )
        }

        val state = resolveState(status)
        val errorCode = resolveErrorCode(status)

        if (errorCode == SyncErrorCode.AUTH_403) {
            return Presentation(
                tone = Tone.DANGER,
                pill = Text.Plain(R.string.status_pill_auth_failed),
                title = Text.Plain(R.string.status_title_auth_failed),
                detail = Text.Plain(R.string.status_detail_auth_failed),
                needsKeyFix = true
            )
        }

        return when (state) {
            SyncState.CONNECTED -> connectedPresentation(status)
            SyncState.SEARCHING -> Presentation(
                tone = Tone.WARN,
                pill = Text.Plain(R.string.status_pill_searching),
                title = Text.Plain(R.string.status_title_searching),
                detail = Text.Plain(R.string.status_detail_searching)
            )
            SyncState.SWITCHING -> Presentation(
                tone = Tone.WARN,
                pill = Text.Plain(R.string.status_pill_switching),
                title = Text.Plain(R.string.status_title_switching),
                detail = Text.Plain(R.string.status_detail_switching)
            )
            SyncState.RECONNECTING -> {
                val sec = status.retryInSec
                Presentation(
                    tone = Tone.WARN,
                    pill = if (sec > 0L) {
                        Text.Arg1(R.string.status_pill_reconnecting, sec.toString())
                    } else {
                        Text.Plain(R.string.status_pill_reconnecting_plain)
                    },
                    title = if (sec > 0L) {
                        Text.Arg1(R.string.status_title_reconnecting, sec.toString())
                    } else {
                        Text.Plain(R.string.status_title_reconnecting_plain)
                    },
                    detail = Text.Plain(R.string.status_detail_reconnecting)
                )
            }
            SyncState.PAUSED -> Presentation(
                tone = Tone.OFFLINE,
                pill = Text.Plain(R.string.status_pill_paused),
                title = Text.Plain(R.string.settings_status_paused),
                detail = Text.Plain(R.string.settings_status_paused_sub)
            )
            else -> Presentation(
                tone = Tone.WARN,
                pill = Text.Plain(R.string.status_pill_connecting),
                title = Text.Plain(R.string.status_title_connecting),
                detail = Text.Plain(R.string.status_detail_connecting)
            )
        }
    }

    private fun connectedPresentation(status: SyncStatus): Presentation {
        val peers = status.peers.coerceAtLeast(1).toString()
        val rtt = status.rttMs
        val detail = when (status.channel) {
            SyncChannel.LOCAL_HOST -> Text.Plain(R.string.status_detail_connected_local_host)
            SyncChannel.LAN -> Text.Plain(R.string.status_detail_connected_lan)
            SyncChannel.TAILSCALE -> Text.Plain(R.string.status_detail_connected_tailscale)
            SyncChannel.FALLBACK_SELF_HOSTED -> Text.Plain(R.string.status_detail_connected_fallback)
            SyncChannel.UNKNOWN -> Text.Plain(R.string.status_detail_connected_unknown)
        }
        return if (status.channel == SyncChannel.LOCAL_HOST) {
            Presentation(
                tone = Tone.ONLINE,
                pill = Text.Plain(R.string.status_pill_local_host),
                title = Text.Arg1(R.string.status_title_local_host, peers),
                detail = detail
            )
        } else {
            Presentation(
                tone = Tone.ONLINE,
                pill = if (rtt != null) {
                    Text.Arg1(R.string.status_pill_connected_rtt, rtt.toString())
                } else {
                    Text.Plain(R.string.status_pill_connected)
                },
                title = if (rtt != null) {
                    Text.Arg2(R.string.status_title_connected_rtt, peers, rtt.toString())
                } else {
                    Text.Arg1(R.string.status_title_connected, peers)
                },
                detail = detail
            )
        }
    }

    /** 结构化状态缺失（旧版 :sync 进程）时按 label 关键字回落。 */
    private fun resolveState(status: SyncStatus): SyncState {
        if (status.state != SyncState.IDLE) return status.state
        if (status.connected) return SyncState.CONNECTED
        val label = status.label
        return when {
            label.contains("寻找") -> SyncState.SEARCHING
            label.contains("切换") || label.contains("切至") -> SyncState.SWITCHING
            label.contains("重连") -> SyncState.RECONNECTING
            label.contains("已停止") -> SyncState.PAUSED
            label.contains("连接中") || label.contains("正在连接") -> SyncState.CONNECTING
            else -> SyncState.IDLE
        }
    }

    private fun resolveErrorCode(status: SyncStatus): SyncErrorCode {
        if (status.errorCode != SyncErrorCode.NONE) return status.errorCode
        return if (status.label.contains("403")) SyncErrorCode.AUTH_403 else SyncErrorCode.NONE
    }

    fun resolve(context: Context, text: Text): String = when (text) {
        is Text.Plain -> context.getString(text.resId)
        is Text.Arg1 -> context.getString(text.resId, text.arg1)
        is Text.Arg2 -> context.getString(text.resId, text.arg1, text.arg2)
        is Text.Raw -> text.value
    }
}
