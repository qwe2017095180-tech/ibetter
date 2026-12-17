package com.ibetter.clone.ibetter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import kotlin.concurrent.thread

class QingsongPushForegroundService : Service() {
    private val channel = "qingsong_realtime_status"
    @Volatile private var stopping = false
    private var worker: Thread? = null
    private val mailbox by lazy { QingsongMailbox(applicationContext) }

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    private fun foreground() {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(NotificationChannel(channel, "日程实时同步", NotificationManager.IMPORTANCE_LOW).apply {
                setSound(null, null)
                enableVibration(false)
            })
            Notification.Builder(this, channel)
        } else Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        val status = builder.setSmallIcon(R.mipmap.ic_launcher).setOngoing(true)
            .setContentTitle("轻松日程").setContentText("正在接收电脑的加密推送").build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(77902, status, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else startForeground(77902, status)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val prefs = QingsongBackgroundStore.prefs(this)
        if (!prefs.getBoolean("realtimeEnabled", false) || prefs.getString("relaySecret", "").isNullOrBlank()) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (worker != null) return START_STICKY
        if (runCatching { foreground() }.isFailure) {
            stopSelf()
            QingsongSyncJobService.schedule(this, true)
            return START_NOT_STICKY
        }
        worker = thread(name = "QingsongSSE", isDaemon = true) {
            var delay = 3000L
            while (!stopping && !Thread.currentThread().isInterrupted && prefs.getBoolean("realtimeEnabled", false)) {
                val start = android.os.SystemClock.elapsedRealtime()
                runCatching { mailbox.read(true) }
                if (stopping) break
                if (android.os.SystemClock.elapsedRealtime() - start > 60000L) delay = 3000L
                try {
                    Thread.sleep(delay)
                } catch (_: InterruptedException) {
                    break
                }
                delay = minOf(delay * 2, 60000L)
            }
        }
        return START_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
        QingsongSyncJobService.schedule(this, true)
    }

    override fun onDestroy() {
        stopping = true
        worker?.interrupt()
        mailbox.stop()
        super.onDestroy()
    }
}
