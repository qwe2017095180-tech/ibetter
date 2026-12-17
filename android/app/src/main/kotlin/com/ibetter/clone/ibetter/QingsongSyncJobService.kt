package com.ibetter.clone.ibetter

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import kotlin.concurrent.thread

internal class QingsongMailbox(private val context: Context) {
    @Volatile private var connection: HttpURLConnection? = null
    @Volatile private var stopped = false

    fun stop() {
        stopped = true
        connection?.let { request -> thread { runCatching { request.disconnect() } } }
    }

    fun read(live: Boolean) {
        val prefs = QingsongBackgroundStore.prefs(context)
        val secret = prefs.getString("relaySecret", null)?.takeIf { it.isNotBlank() } ?: return
        val url = prefs.getString("relayUrl", null) ?: return
        val material = QingsongRelayCrypto.deriveRelayMaterial(secret)
        val since = Uri.encode(prefs.getString("lastEventId", null)?.takeIf { it.isNotBlank() } ?: "12h")
        val path = if (live) "sse?since=$since" else "json?poll=1&since=$since"
        val request = URL("$url/${material.pc2phoneTopic}/$path").openConnection() as HttpURLConnection
        request.connectTimeout = 10000
        request.readTimeout = if (live) 90000 else 15000
        request.useCaches = false
        connection = request
        try {
            if (stopped || request.responseCode !in 200..299) return
            val chunks = QingsongRelayCrypto.ChunkAssembler()
            request.inputStream.bufferedReader().use { reader ->
                while (!stopped && !Thread.currentThread().isInterrupted) {
                    val line = reader.readLine() ?: break
                    val text = line.removePrefix("data:").trimStart()
                    if (!text.startsWith("{")) continue
                    val event = runCatching { JSONObject(text) }.getOrNull() ?: continue
                    if (event.optString("event") != "message") continue
                    val blob = chunks.add(event.optString("message")) ?: continue
                    val json = QingsongRelayCrypto.decryptFrameBlob(blob, material) ?: continue
                    if (!stopped) QingsongBackgroundStore.handleDecryptedEnvelope(
                        context, json, event.optString("id"), secret, url)
                }
            }
        } finally {
            request.disconnect()
            connection = null
        }
    }
}

class QingsongSyncJobService : JobService() {
    private var active: QingsongMailbox? = null

    override fun onStartJob(params: JobParameters): Boolean {
        val mailbox = QingsongMailbox(applicationContext)
        active = mailbox
        thread(name = "QingsongPoll") {
            try {
                runCatching { mailbox.read(false) }
            } finally {
                android.os.Handler(mainLooper).post {
                    if (active === mailbox) {
                        active = null
                        jobFinished(params, false)
                    }
                }
            }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        active?.stop()
        active = null
        return false
    }

    companion object {
        const val JOB_ID = 77901

        fun schedule(context: Context, enabled: Boolean) {
            runCatching {
                val scheduler = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                if (!enabled) {
                    scheduler.cancel(JOB_ID)
                } else if (scheduler.allPendingJobs.none { it.id == JOB_ID }) {
                    scheduler.schedule(JobInfo.Builder(JOB_ID, ComponentName(context, QingsongSyncJobService::class.java))
                        .setPeriodic(15 * 60 * 1000L).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                        .setPersisted(true).build())
                }
            }
        }
    }
}
