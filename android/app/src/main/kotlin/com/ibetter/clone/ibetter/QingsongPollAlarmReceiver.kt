package com.ibetter.clone.ibetter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.PowerManager
import android.util.Log
import kotlin.concurrent.thread

class QingsongPollAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val appContext = context.applicationContext
        val prefs = QingsongBackgroundStore.prefs(appContext)
        val paired = !prefs.getString("relaySecret", "").isNullOrBlank()
        val enabled = paired && (
            prefs.getBoolean("backgroundSyncEnabled", false) ||
                prefs.getBoolean("realtimeEnabled", false)
            )
        if (!enabled) {
            QingsongBackgroundStore.cancelPollAlarm(appContext)
            return
        }
        if (QingsongPushForegroundService.isRunning) {
            QingsongBackgroundStore.cancelPollAlarm(appContext)
            return
        }
        QingsongBackgroundStore.scheduleNextPollAlarm(appContext)
        val pendingResult = goAsync()
        val pm = appContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val wakeLock = runCatching {
            pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ibetter:QingsongPollAlarm")?.apply {
                setReferenceCounted(false)
                acquire(12_000L)
            }
        }.getOrNull()
        thread(name = "QingsongAlarmPoll", isDaemon = true) {
            try {
                runCatching {
                    QingsongMailbox(appContext).read(
                        live = false,
                        connectTimeoutMs = 5000,
                        readTimeoutMs = 6000,
                    )
                }.onFailure { Log.w("QingsongPollAlarm", "Background alarm poll failed", it) }
            } finally {
                runCatching {
                    if (wakeLock?.isHeld == true) wakeLock.release()
                }
                pendingResult.finish()
            }
        }
    }
}
