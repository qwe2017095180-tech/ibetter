package com.ibetter.clone.ibetter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.IBinder
import android.util.Log
import kotlin.concurrent.thread

class QingsongPushForegroundService : Service() {
    companion object {
        private const val TAG = "QingsongRealtime"
        const val ACTION_RECONNECT = "com.ibetter.clone.ibetter.ACTION_QINGSONG_RECONNECT"
        @Volatile var isRunning = false
    }

    private val channel = "qingsong_realtime_status"
    @Volatile private var stopping = false
    @Volatile private var reconnectRequested = false
    @Volatile private var currentMailbox: QingsongMailbox? = null
    private var worker: Thread? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var lastNetwork: Network? = null
    @Volatile private var hadNetworkLoss = false
    @Volatile private var networkRegisteredAt = 0L

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    private fun foreground() {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            manager.createNotificationChannel(
                NotificationChannel(channel, "日程实时同步", NotificationManager.IMPORTANCE_LOW).apply {
                    setSound(null, null)
                    enableVibration(false)
                },
            )
            Notification.Builder(this, channel)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val status = builder.setSmallIcon(R.mipmap.ic_launcher).setOngoing(true)
            .setContentTitle("轻松日程").setContentText("正在接收电脑的加密推送").build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(77902, status, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(77902, status)
        }
    }

    private fun registerNetworkMonitor() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N || networkCallback != null) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        hadNetworkLoss = false
        networkRegisteredAt = android.os.SystemClock.elapsedRealtime()
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val prev = lastNetwork
                lastNetwork = network
                val elapsed = android.os.SystemClock.elapsedRealtime() - networkRegisteredAt
                if ((hadNetworkLoss || prev != null || elapsed >= 1500L) && prev != network) {
                    hadNetworkLoss = false
                    requestReconnect()
                }
            }

            override fun onLost(network: Network) {
                if (lastNetwork == network) {
                    lastNetwork = null
                    hadNetworkLoss = true
                    currentMailbox?.stop()
                }
            }
        }
        runCatching {
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        }.onFailure { Log.w(TAG, "Failed to register network callback", it) }
    }

    private fun unregisterNetworkMonitor() {
        val cb = networkCallback ?: return
        networkCallback = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            runCatching { cm?.unregisterNetworkCallback(cb) }
        }
    }

    private fun requestReconnect() {
        reconnectRequested = true
        currentMailbox?.stop()
        worker?.interrupt()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (runCatching { foreground() }.onFailure { Log.w(TAG, "startForeground failed", it) }.isFailure) {
            isRunning = false
            stopSelf()
            QingsongBackgroundStore.schedule(applicationContext, skipForeground = true)
            return START_NOT_STICKY
        }
        val prefs = QingsongBackgroundStore.prefs(this)
        if (!prefs.getBoolean("realtimeEnabled", false) || prefs.getString("relaySecret", "").isNullOrBlank()) {
            isRunning = false
            stopSelf()
            return START_NOT_STICKY
        }
        if (worker?.isAlive == true) {
            isRunning = true
            if (intent?.action == ACTION_RECONNECT) {
                requestReconnect()
            }
            return START_STICKY
        }
        stopping = false
        reconnectRequested = false
        isRunning = true
        QingsongBackgroundStore.cancelPollAlarm(applicationContext)
        registerNetworkMonitor()
        worker = thread(name = "QingsongSSE", isDaemon = true) {
            var delay = 3000L
            try {
                while (!stopping && prefs.getBoolean("realtimeEnabled", false)) {
                    reconnectRequested = false
                    val mailbox = QingsongMailbox(applicationContext)
                    currentMailbox = mailbox
                    val start = android.os.SystemClock.elapsedRealtime()
                    runCatching { mailbox.read(true) }
                        .onFailure { Log.w(TAG, "Realtime SSE disconnected", it) }
                    currentMailbox = null
                    if (stopping) break
                    if (reconnectRequested || android.os.SystemClock.elapsedRealtime() - start > 60000L) {
                        delay = 3000L
                    }
                    if (reconnectRequested) {
                        Thread.interrupted()
                        continue
                    }
                    try {
                        Thread.sleep(delay)
                    } catch (_: InterruptedException) {
                        if (stopping) break
                        delay = 3000L
                        continue
                    }
                    delay = minOf(delay * 2, 60000L)
                }
            } finally {
                currentMailbox = null
                isRunning = false
                worker = null
                if (!stopping) {
                    stopSelf()
                }
            }
        }
        return START_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopping = true
        isRunning = false
        currentMailbox?.stop()
        worker?.interrupt()
        stopSelf()
        QingsongBackgroundStore.schedule(applicationContext, skipForeground = true)
    }

    override fun onDestroy() {
        stopping = true
        isRunning = false
        unregisterNetworkMonitor()
        currentMailbox?.stop()
        worker?.interrupt()
        val prefs = QingsongBackgroundStore.prefs(applicationContext)
        if (!prefs.getString("relaySecret", "").isNullOrBlank() &&
            (prefs.getBoolean("backgroundSyncEnabled", false) || prefs.getBoolean("realtimeEnabled", false))
        ) {
            QingsongBackgroundStore.schedule(applicationContext, skipForeground = true)
        }
        super.onDestroy()
    }
}
