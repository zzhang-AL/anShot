package com.anshot.sync

import android.content.Intent
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * 下拉控制中心快捷磁贴：在任意应用下拉点一下立刻推送手机当前剪贴板到 Mac。
 */
class QuickSendTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = if (SyncPrefs(this@QuickSendTileService).isEnabled) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(this, ClipboardCaptureActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
            .putExtra("force", true)
        @Suppress("DEPRECATION")
        startActivityAndCollapse(intent)
    }
}
