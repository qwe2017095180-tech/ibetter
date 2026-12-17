package com.ibetter.clone.ibetter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.AtomicFile
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

internal object QingsongBackgroundStore {
    private const val CHANNEL = "qingsong_agenda_reminders"
    fun prefs(context: Context) = context.getSharedPreferences("qingsong_bg_prefs", Context.MODE_PRIVATE)
    private fun cache(context: Context) = AtomicFile(File(context.filesDir, "qingsong_bg_notices.json"))

    private fun ids(context: Context): List<String> {
        val data = JSONArray(prefs(context).getString("notifiedPushIds", "[]") ?: "[]")
        return List(data.length()) { data.getString(it) }
    }

    @Synchronized
    fun configure(context: Context, args: Map<*, *>) {
        val prefs = prefs(context)
        val secret = args["relaySecret"] as? String ?: ""
        val url = (args["relayUrl"] as? String ?: "").trimEnd('/')
        val changed = secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")
        val editor = prefs.edit()
        if (changed) {
            cache(context).delete()
            editor.clear()
            context.stopService(Intent(context, QingsongPushForegroundService::class.java))
        }
        val seen = (args["notifiedPushIds"] as? List<*>)?.filterIsInstance<String>().orEmpty() +
            if (changed) emptyList() else ids(context)
        if (changed || !prefs.contains("lastEventId")) {
            editor.putString("lastEventId", args["lastEventId"] as? String ?: "")
        }
        editor.putString("relaySecret", secret).putString("relayUrl", url)
            .putBoolean("backgroundSyncEnabled", args["backgroundSyncEnabled"] == true)
            .putBoolean("realtimeEnabled", args["realtimeEnabled"] == true)
            .putBoolean("pushAlertEnabled", args["pushAlertEnabled"] == true)
            .putString("notifiedPushIds", JSONArray(seen.distinct().takeLast(100)).toString()).apply()
        schedule(context)
    }

    fun schedule(context: Context, boot: Boolean = false) {
        val prefs = prefs(context)
        val paired = !prefs.getString("relaySecret", "").isNullOrBlank()
        val realtime = paired && prefs.getBoolean("realtimeEnabled", false)
        val service = Intent(context, QingsongPushForegroundService::class.java)
        // Android 15+ prohibits starting dataSync from BOOT_COMPLETED.
        val started = realtime && !(boot && Build.VERSION.SDK_INT >= 35) && runCatching {
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(service) != null
            else context.startService(service) != null
        }.getOrDefault(false)
        if (!realtime) runCatching { context.stopService(service) }
        QingsongSyncJobService.schedule(context, paired &&
            (prefs.getBoolean("backgroundSyncEnabled", false) || (realtime && !started)))
    }

    @Synchronized
    fun read(context: Context): String {
        val snapshot = runCatching { JSONObject(cache(context).readFully().toString(Charsets.UTF_8)) }
            .getOrElse { JSONObject() }
        return snapshot.put("notifiedPushIds", JSONArray(ids(context))).toString()
    }

    @Synchronized
    fun claim(context: Context, id: String, secret: String): Boolean {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || id.isBlank()) return false
        val seen = ids(context)
        if (id in seen) return false
        prefs.edit().putString("notifiedPushIds", JSONArray((seen + id).takeLast(100)).toString()).apply()
        return true
    }

    @Synchronized
    fun handleDecryptedEnvelope(context: Context, json: JSONObject, eventId: String, secret: String, url: String) {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")) return
        if (json.optString("type") != "push_snapshot") return
        val notices = json.optJSONArray("notices") ?: return
        val ts = json.optLong("serverTime", json.optLong("ts"))
        if (ts <= prefs.getLong("updatedAt", 0L)) return
        val known = mutableSetOf<String>()
        for (i in 0 until notices.length()) {
            val id = notices.optJSONObject(i)?.optString("id") ?: return
            if (id.isBlank()) return
            known.add(id)
        }
        val data = JSONObject().put("updatedAt", ts).put("notices", notices)
            .put("lastEventId", eventId).toString().toByteArray()
        val file = cache(context)
        val stream = file.startWrite()
        try {
            stream.write(data)
            file.finishWrite(stream)
        } catch (e: Exception) {
            file.failWrite(stream)
            throw e
        }
        prefs.edit().putLong("updatedAt", ts).putStringSet("knownNoticeIds", known)
            .putString("lastEventId", eventId).apply()
        val push = json.optJSONObject("push")
        if (push != null && prefs.getBoolean("pushAlertEnabled", true) &&
            claim(context, push.optString("id"), secret)) {
            runCatching {
                postAgendaNotification(context, push.optString("title", "轻松日程"), push.optString("body"),
                    if (push.isNull("noticeId")) push.optString("id") else push.optString("noticeId"))
            }
        }
        runCatching { CheckInWidgetProvider.refresh(context) }
    }

    @Suppress("DEPRECATION")
    fun postAgendaNotification(context: Context, title: String, body: String, noticeId: String) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "日程与截止提醒", NotificationManager.IMPORTANCE_HIGH))
            Notification.Builder(context, CHANNEL)
        } else Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
        val id = 72000000 + (noticeId.hashCode() and Int.MAX_VALUE) % 1000000
        val intent = Intent(context, MainActivity::class.java)
            .putExtra("open_tab", "qingsong").putExtra("noticeId", noticeId)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pending = PendingIntent.getActivity(context, id, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        manager.notify(id, builder.setSmallIcon(R.mipmap.ic_launcher).setContentTitle(title)
            .setContentText(body).setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(pending).setAutoCancel(true).build())
    }
}
