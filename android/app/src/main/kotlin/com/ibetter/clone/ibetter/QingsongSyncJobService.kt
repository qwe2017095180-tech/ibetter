package com.ibetter.clone.ibetter

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.util.Log
import org.json.JSONObject
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import kotlin.concurrent.thread

internal class QingsongMailbox(
    private val context: Context,
    private val onActivity: () -> Unit = {},
) {
    @Volatile private var connection: HttpURLConnection? = null
    @Volatile private var stopped = false

    fun stop() {
        stopped = true
        connection?.let { request -> thread { runCatching { request.disconnect() } } }
    }

    fun read(
        live: Boolean,
        connectTimeoutMs: Int = 10000,
        readTimeoutMs: Int = if (live) 90000 else 15000,
    ): Boolean {
        val prefs = QingsongBackgroundStore.prefs(context)
        val secret = prefs.getString("relaySecret", null)?.takeIf { it.isNotBlank() } ?: return true
        val url = prefs.getString("relayUrl", null)?.takeIf { it.isNotBlank() } ?: return true
        QingsongBackgroundStore.recordBackgroundCheck(context, secret, url)
        try {
            val material = QingsongRelayCrypto.deriveRelayMaterial(secret)
            val cursor = prefs.getString("lastEventId", null)?.trim().orEmpty()
            var status = readOnce(live, material, secret, url, cursor.ifEmpty { "12h" }, connectTimeoutMs, readTimeoutMs)
            if (status == 400 && cursor.isNotEmpty() && !stopped) {
                QingsongBackgroundStore.clearEventCursor(context, secret, url)
                status = readOnce(live, material, secret, url, "12h", connectTimeoutMs, readTimeoutMs)
            }
            if (!stopped && status !in 200..299) {
                val error = if (status == 429) "HTTP 429，服务器限流" else "HTTP $status"
                QingsongBackgroundStore.recordBackgroundCheck(context, secret, url, error)
            }
            // Show rate limiting in diagnostics, without requesting a tight JobScheduler retry.
            return status in 200..299 || status == 429
        } catch (e: Exception) {
            if (!stopped) {
                // Exception messages can contain the private mailbox URL.
                val reason = when (e) {
                    is SocketTimeoutException -> "网络连接或读取超时"
                    is UnknownHostException -> "无网络或无法解析服务器地址"
                    is ConnectException -> "无法连接服务器"
                    else -> "后台检查失败（${e.javaClass.simpleName}）"
                }
                QingsongBackgroundStore.recordBackgroundCheck(context, secret, url, reason)
            }
            throw e
        }
    }

    private fun readOnce(
        live: Boolean,
        material: QingsongRelayCrypto.Material,
        secret: String,
        url: String,
        sinceValue: String,
        connectTimeoutMs: Int,
        readTimeoutMs: Int,
    ): Int {
        val since = Uri.encode(sinceValue)
        val path = if (live) "sse?since=$since" else "json?poll=1&since=$since"
        val request = URL("$url/${material.pc2phoneTopic}/$path").openConnection() as HttpURLConnection
        request.connectTimeout = connectTimeoutMs
        request.readTimeout = readTimeoutMs
        request.useCaches = false
        request.setRequestProperty("Accept-Encoding", "identity")
        request.setRequestProperty("Cache-Control", "no-cache")
        if (live) request.setRequestProperty("Accept", "text/event-stream")
        connection = request
        try {
            if (stopped) return 200
            val code = request.responseCode
            if (stopped || code !in 200..299) return code
            QingsongBackgroundStore.recordBackgroundCheck(context, secret, url, "")
            val chunks = QingsongRelayCrypto.ChunkAssembler()
            request.inputStream.bufferedReader(Charsets.UTF_8).use { reader ->
                while (!stopped && !Thread.currentThread().isInterrupted) {
                    val line = reader.readLine() ?: break
                    if (stopped) break
                    if (line.isBlank()) continue
                    onActivity()
                    if (live) QingsongBackgroundStore.recordBackgroundCheck(context, secret, url, "")
                    val text = line.removePrefix("data:").trimStart()
                    if (!text.startsWith("{")) continue
                    val event = runCatching { JSONObject(text) }.getOrNull() ?: continue
                    if (event.optString("event") != "message") continue
                    val eventId = event.optString("id")
                    val blob = chunks.add(event.optString("message"))
                    if (blob != null) {
                        val json = QingsongRelayCrypto.decryptFrameBlob(blob, material)
                        if (json != null && !stopped) {
                            QingsongBackgroundStore.handleDecryptedEnvelope(
                                context, json, eventId, secret, url,
                            )
                        }
                    }
                    if (!stopped && !chunks.hasPending && eventId.isNotBlank()) {
                        QingsongBackgroundStore.advanceEventCursor(context, eventId, secret, url)
                    }
                }
            }
            return code
        } finally {
            runCatching { request.disconnect() }
            connection = null
        }
    }
}

class QingsongSyncJobService : JobService() {
    private var active: QingsongMailbox? = null

    override fun onStartJob(params: JobParameters): Boolean {
        if (QingsongPushForegroundService.isRunning && !QingsongPushForegroundService.isStale()) {
            return false
        }
        val mailbox = QingsongMailbox(applicationContext)
        active = mailbox
        thread(name = "QingsongPoll") {
            var retry = false
            try {
                val ok = runCatching { mailbox.read(false) }
                    .onFailure { Log.w(TAG, "Periodic mailbox poll failed", it) }
                    .getOrDefault(false)
                retry = !ok
            } finally {
                android.os.Handler(mainLooper).post {
                    if (active === mailbox) {
                        active = null
                        jobFinished(params, retry)
                    }
                }
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        active?.stop()
        active = null
        return true
    }

    companion object {
        private const val TAG = "QingsongJob"
        const val JOB_ID = 77901

        fun schedule(context: Context, enabled: Boolean) {
            runCatching {
                val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                if (!enabled) {
                    scheduler.cancel(JOB_ID)
                } else if (scheduler.allPendingJobs.none { it.id == JOB_ID }) {
                    scheduler.schedule(
                        JobInfo.Builder(JOB_ID, ComponentName(context, QingsongSyncJobService::class.java))
                            .setPeriodic(15 * 60 * 1000L)
                            .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                            .setPersisted(true)
                            .build(),
                    )
                }
            }.onFailure { Log.w(TAG, "Failed to update JobScheduler", it) }
        }
    }
}
