package com.anshot.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 锁定「结构化连接状态 → 界面文案」的映射，以及旧版 :sync 进程缺结构化字段时的 label 回落。
 */
class SyncStatusMappingTest {

    @Test
    fun `未配置与已暂停分别给出独立文案且为离线态`() {
        val notConfigured = StatusPresenter.present(
            SyncStatus(false, "未配置或未开启", state = SyncState.IDLE),
            isEnabled = false,
            isConfigured = false
        )
        assertEquals(StatusPresenter.Tone.OFFLINE, notConfigured.tone)
        assertEquals(R.string.settings_status_not_configured, (notConfigured.title as StatusPresenter.Text.Plain).resId)

        val paused = StatusPresenter.present(
            SyncStatus(false, "已停止", state = SyncState.PAUSED),
            isEnabled = false,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.OFFLINE, paused.tone)
        assertEquals(R.string.settings_status_paused, (paused.title as StatusPresenter.Text.Plain).resId)
        assertFalse(paused.needsKeyFix)
    }

    @Test
    fun `403 鉴权失败必须显示为危险态并给出修改密钥入口`() {
        val pres = StatusPresenter.present(
            SyncStatus(
                connected = false,
                label = "重连中（8s）· 局域网 · 访问密钥错误（403）",
                state = SyncState.RECONNECTING,
                errorCode = SyncErrorCode.AUTH_403,
                retryInSec = 8L,
                channel = SyncChannel.LAN
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.DANGER, pres.tone)
        assertTrue(pres.needsKeyFix)
        assertEquals(R.string.status_title_auth_failed, (pres.title as StatusPresenter.Text.Plain).resId)
        assertEquals(R.string.status_pill_auth_failed, (pres.pill as StatusPresenter.Text.Plain).resId)
    }

    @Test
    fun `重连态带上倒计时秒数`() {
        val pres = StatusPresenter.present(
            SyncStatus(
                connected = false,
                label = "重连中（16s）· 局域网 · 连接中断",
                state = SyncState.RECONNECTING,
                errorCode = SyncErrorCode.NETWORK,
                retryInSec = 16L,
                channel = SyncChannel.LAN
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.WARN, pres.tone)
        val pill = pres.pill as StatusPresenter.Text.Arg1
        assertEquals(R.string.status_pill_reconnecting, pill.resId)
        assertEquals("16", pill.arg1)
        assertFalse(pres.needsKeyFix)
    }

    @Test
    fun `已连接按通道与 RTT 给出不同文案`() {
        val lan = StatusPresenter.present(
            SyncStatus(
                connected = true,
                label = "已连接（局域网） · 2台在线 · 12ms",
                peers = 2,
                rttMs = 12L,
                state = SyncState.CONNECTED,
                channel = SyncChannel.LAN
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.ONLINE, lan.tone)
        val lanTitle = lan.title as StatusPresenter.Text.Arg2
        assertEquals(R.string.status_title_connected_rtt, lanTitle.resId)
        assertEquals("2", lanTitle.arg1)
        assertEquals("12", lanTitle.arg2)
        assertEquals(R.string.status_detail_connected_lan, (lan.detail as StatusPresenter.Text.Plain).resId)

        val localHost = StatusPresenter.present(
            SyncStatus(
                connected = true,
                label = "本机主机 · 3台在线",
                peers = 3,
                state = SyncState.CONNECTED,
                channel = SyncChannel.LOCAL_HOST
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(R.string.status_pill_local_host, (localHost.pill as StatusPresenter.Text.Plain).resId)
        assertEquals(R.string.status_title_local_host, (localHost.title as StatusPresenter.Text.Arg1).resId)
        assertEquals(
            R.string.status_detail_connected_local_host,
            (localHost.detail as StatusPresenter.Text.Plain).resId
        )
    }

    @Test
    fun `旧版进程缺结构化字段时按 label 回落且不误报鉴权失败`() {
        val searching = StatusPresenter.present(
            SyncStatus(false, "正在局域网寻找 Mac…"),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.WARN, searching.tone)
        assertEquals(R.string.status_pill_searching, (searching.pill as StatusPresenter.Text.Plain).resId)
        assertFalse(searching.needsKeyFix)

        val legacyAuth = StatusPresenter.present(
            SyncStatus(false, "重连中（4s）· 局域网 · 访问密钥错误（403）"),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.DANGER, legacyAuth.tone)
        assertTrue(legacyAuth.needsKeyFix)

        val legacyConnected = StatusPresenter.present(
            SyncStatus(true, "已连接（局域网） · 1台在线", peers = 1, rttMs = null),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.ONLINE, legacyConnected.tone)
        assertEquals(R.string.status_pill_connected, (legacyConnected.pill as StatusPresenter.Text.Plain).resId)
    }

    @Test
    fun `未知状态回落为连接中而不是假装已连接`() {
        val pres = StatusPresenter.present(
            SyncStatus(false, "同步服务恢复中…"),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.WARN, pres.tone)
        assertEquals(R.string.status_pill_connecting, (pres.pill as StatusPresenter.Text.Plain).resId)
    }

    @Test
    fun `搜索与切换线路在无鉴权错误时展示独立引导态`() {
        val searching = StatusPresenter.present(
            SyncStatus(
                connected = false,
                label = "正在局域网寻找 Mac…",
                state = SyncState.SEARCHING,
                errorCode = SyncErrorCode.NONE,
                channel = SyncChannel.LAN
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.WARN, searching.tone)
        assertFalse(searching.needsKeyFix)
        assertEquals(R.string.status_title_searching, (searching.title as StatusPresenter.Text.Plain).resId)

        val switching = StatusPresenter.present(
            SyncStatus(
                connected = false,
                label = "正在切换自部署兜底…",
                state = SyncState.SWITCHING,
                errorCode = SyncErrorCode.NONE,
                channel = SyncChannel.FALLBACK_SELF_HOSTED
            ),
            isEnabled = true,
            isConfigured = true
        )
        assertEquals(StatusPresenter.Tone.WARN, switching.tone)
        assertFalse(switching.needsKeyFix)
        assertEquals(R.string.status_title_switching, (switching.title as StatusPresenter.Text.Plain).resId)
    }
}
