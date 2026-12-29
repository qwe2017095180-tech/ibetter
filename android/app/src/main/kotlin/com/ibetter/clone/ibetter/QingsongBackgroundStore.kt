package com.ibetter.clone.ibetter

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.AtomicFile
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.Calendar

internal object QingsongBackgroundStore {
    private const val TAG = "QingsongBg"
    const val CHANNEL = "qingsong_agenda_reminders"
    private const val POLL_ALARM_REQUEST_CODE = 77903
    private const val RECOVERY_ALARM_REQUEST_CODE = 77905
    private const val POLL_INTERVAL_MS = 15 * 60 * 1000L
    private const val DEADLINE_ID_BASE = 73000000
    private const val TOMBSTONE_MAX_AGE_MS = 30L * 86400L * 1000L
    private const val TOMBSTONE_MAX_COUNT = 200
    private val DEADLINE_REGEX = Regex("""^(\d{4})-(\d{2})-(\d{2})(?: (\d{2}):(\d{2}))?$""")

    fun prefs(context: Context) = context.getSharedPreferences("qingsong_bg_prefs", Context.MODE_PRIVATE)
    private fun cache(context: Context) = AtomicFile(File(context.filesDir, "qingsong_bg_notices.json"))

    @Synchronized
    fun recordBackgroundCheck(context: Context, secret: String, url: String, error: String? = null) {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")) return
        val now = System.currentTimeMillis()
        val editor = prefs.edit().putLong("lastBackgroundPollAt", now)
        // null denotes an attempt, empty a successful HTTP response or SSE frame.
        if (error != null) {
            editor.putString("lastBackgroundError", error)
            if (error.isEmpty()) editor.putLong("lastBackgroundSuccessAt", now)
        }
        editor.apply()
    }

    private fun ids(context: Context): List<String> = runCatching {
        val data = JSONArray(prefs(context).getString("notifiedPushIds", "[]") ?: "[]")
        List(data.length()) { data.getString(it) }
    }.getOrElse { emptyList() }

    private fun deadlineMinutes(context: Context): List<Int> = runCatching {
        val raw = prefs(context).getString("deadlineReminderMinutes", null)
            ?: return listOf(1440, 120, 30)
        val data = JSONArray(raw)
        List(data.length()) { data.optInt(it, -1) }.filter { it in 1..10080 }.distinct()
    }.getOrElse { listOf(1440, 120, 30) }

    private fun dartScheduledDeadlines(context: Context): JSONObject = runCatching {
        JSONObject(prefs(context).getString("dartScheduledDeadlines", "{}") ?: "{}")
    }.getOrElse { JSONObject() }

    private fun pendingIntentFlags(base: Int): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) base or PendingIntent.FLAG_IMMUTABLE else base

    enum class AlarmResult { EXACT, INEXACT, FAILED }

    fun canScheduleExactAlarms(context: Context): Boolean {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return false
        return Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            runCatching { alarms.canScheduleExactAlarms() }.getOrDefault(false)
    }

    fun scheduleAlarmClockOrFallback(
        context: Context,
        triggerAtMs: Long,
        pendingIntent: PendingIntent,
    ): AlarmResult = scheduleAlarm(context, triggerAtMs, pendingIntent, userVisible = true)

    private fun scheduleExactOrInexactAlarm(
        context: Context,
        triggerAtMs: Long,
        pendingIntent: PendingIntent,
    ): AlarmResult = scheduleAlarm(context, triggerAtMs, pendingIntent, userVisible = false)

    private fun scheduleAlarm(
        context: Context,
        triggerAtMs: Long,
        pendingIntent: PendingIntent,
        userVisible: Boolean,
    ): AlarmResult {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
            ?: return AlarmResult.FAILED
        if (canScheduleExactAlarms(context)) {
            if (userVisible) {
                val scheduled = runCatching {
                    val showApp = PendingIntent.getActivity(
                        context,
                        77904,
                        Intent(context, MainActivity::class.java)
                            .putExtra("open_tab", "qingsong")
                            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                        pendingIntentFlags(PendingIntent.FLAG_UPDATE_CURRENT),
                    )
                    alarmManager.setAlarmClock(
                        AlarmManager.AlarmClockInfo(triggerAtMs, showApp), pendingIntent,
                    )
                }.onFailure { Log.w(TAG, "Alarm clock rejected, trying exact alarm", it) }
                if (scheduled.isSuccess) return AlarmResult.EXACT
            }
            val ok = runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    alarmManager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pendingIntent)
                } else {
                    alarmManager.setExact(AlarmManager.RTC_WAKEUP, triggerAtMs, pendingIntent)
                }
            }.onFailure { Log.w(TAG, "Exact alarm failed, falling back to inexact", it) }.isSuccess
            if (ok) return AlarmResult.EXACT
        }
        val scheduled = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pendingIntent)
            } else {
                alarmManager.set(AlarmManager.RTC_WAKEUP, triggerAtMs, pendingIntent)
            }
        }.onFailure { Log.w(TAG, "Inexact alarm scheduling failed", it) }
        return if (scheduled.isSuccess) AlarmResult.INEXACT else AlarmResult.FAILED
    }

    internal fun scheduleNextPollAlarm(context: Context, delayMs: Long = POLL_INTERVAL_MS) {
        val intent = Intent(context, QingsongPollAlarmReceiver::class.java)
        val pending = PendingIntent.getBroadcast(
            context,
            // Do not let onDestroy's regular watchdog overwrite a short recovery alarm.
            if (delayMs < POLL_INTERVAL_MS) RECOVERY_ALARM_REQUEST_CODE else POLL_ALARM_REQUEST_CODE,
            intent,
            pendingIntentFlags(PendingIntent.FLAG_UPDATE_CURRENT),
        )
        scheduleExactOrInexactAlarm(context, System.currentTimeMillis() + delayMs, pending)
    }

    internal fun cancelPollAlarm(context: Context) {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val intent = Intent(context, QingsongPollAlarmReceiver::class.java)
        for (code in listOf(POLL_ALARM_REQUEST_CODE, RECOVERY_ALARM_REQUEST_CODE)) {
            val pending = PendingIntent.getBroadcast(
                context, code, intent, pendingIntentFlags(PendingIntent.FLAG_NO_CREATE),
            ) ?: continue
            alarmManager.cancel(pending)
            pending.cancel()
        }
    }

    @Synchronized
    fun configure(context: Context, args: Map<*, *>) {
        val prefs = prefs(context)
        val secret = (args["relaySecret"] as? String ?: "").trim()
        val url = (args["relayUrl"] as? String ?: "").trimEnd('/')
        val changed = secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")
        val editor = prefs.edit()
        if (changed) {
            cancelNativeDeadlineAlarms(context)
            cancelPollAlarm(context)
            cache(context).delete()
            editor.clear()
        }
        val seen = (args["notifiedPushIds"] as? List<*>)?.filterIsInstance<String>().orEmpty() +
            if (changed) emptyList() else ids(context)
        val incomingSnapshotAt = (args["lastSnapshotAt"] as? Number)?.toLong() ?: 0L
        val storedUpdatedAt = if (changed) 0L else prefs.getLong("updatedAt", 0L)
        val incomingEventId = (args["lastEventId"] as? String)?.trim().orEmpty()
        val storedEventId = if (changed) "" else prefs.getString("lastEventId", "").orEmpty()
        if (changed ||
            (incomingEventId.isNotEmpty() && (storedEventId.isBlank() || incomingSnapshotAt >= storedUpdatedAt))
        ) {
            editor.putString("lastEventId", incomingEventId)
        }
        if (changed || incomingSnapshotAt > storedUpdatedAt) {
            editor.putLong("updatedAt", incomingSnapshotAt)
        }
        if (args.containsKey("deadlineReminderEnabled")) {
            val enabled = args["deadlineReminderEnabled"] == true
            editor.putBoolean("deadlineReminderEnabled", enabled)
            if (!enabled) cancelNativeDeadlineAlarms(context)
        }
        val incomingMinutes = (args["deadlineReminderMinutes"] as? List<*>)
            ?.mapNotNull { (it as? Number)?.toInt() }
            ?.filter { it in 1..10080 }
            ?.distinct()
            ?.sorted()
        if (incomingMinutes != null) {
            editor.putString("deadlineReminderMinutes", JSONArray(incomingMinutes).toString())
        }
        editor.putString("relaySecret", secret).putString("relayUrl", url)
            .putBoolean("backgroundSyncEnabled", args["backgroundSyncEnabled"] == true)
            .putBoolean("realtimeEnabled", args["realtimeEnabled"] == true)
            .putBoolean("pushAlertEnabled", args["pushAlertEnabled"] == true)
            .putString("notifiedPushIds", JSONArray(seen.distinct().takeLast(100)).toString()).apply()
        schedule(context, reconnect = changed || QingsongPushForegroundService.isStale())
    }

    @Synchronized
    fun syncDartDeadlines(context: Context, args: Map<*, *>) {
        cancelNativeDeadlineAlarms(context)
        val prefs = prefs(context)
        val editor = prefs.edit()
        if (args.containsKey("deadlineReminderEnabled")) {
            editor.putBoolean("deadlineReminderEnabled", args["deadlineReminderEnabled"] == true)
        }
        val incomingMinutes = (args["deadlineReminderMinutes"] as? List<*>)
            ?.mapNotNull { (it as? Number)?.toInt() }
            ?.filter { it in 1..10080 }
            ?.distinct()
            ?.sorted()
        if (incomingMinutes != null) {
            editor.putString("deadlineReminderMinutes", JSONArray(incomingMinutes).toString())
        }
        val map = args["dartScheduledDeadlines"] as? Map<*, *>
        val obj = JSONObject()
        if (map != null) {
            for ((k, v) in map) {
                val id = k as? String ?: continue
                val deadline = v as? String ?: continue
                if (id.isNotBlank() && deadline.isNotBlank()) obj.put(id, deadline)
            }
        }
        val overrides = (args["locallyOverriddenIds"] as? List<*>)?.filterIsInstance<String>().orEmpty()
        editor.putString("dartScheduledDeadlines", obj.toString())
            .putStringSet("locallyOverriddenIds", overrides.toSet())
            .apply()
    }

    fun schedule(
        context: Context,
        boot: Boolean = false,
        reconnect: Boolean = false,
        skipForeground: Boolean = false,
    ) {
        val prefs = prefs(context)
        val paired = !prefs.getString("relaySecret", "").isNullOrBlank()
        val realtime = paired && prefs.getBoolean("realtimeEnabled", false)
        val service = Intent(context, QingsongPushForegroundService::class.java).apply {
            if (reconnect) action = QingsongPushForegroundService.ACTION_RECONNECT
        }
        // Android 15+ prohibits starting dataSync from BOOT_COMPLETED.
        if (!realtime) {
            runCatching { context.stopService(service) }
        } else if (!skipForeground && !(boot && Build.VERSION.SDK_INT >= 35) &&
            (!QingsongPushForegroundService.isRunning || reconnect)
        ) {
            runCatching {
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(service)
                else context.startService(service)
            }.onFailure { Log.w(TAG, "Failed to start foreground push service", it) }
        }
        // A running service can have a silent TCP connection. Keep the watchdog
        // armed even when the user only opted into real-time delivery.
        val periodicEnabled = paired && (prefs.getBoolean("backgroundSyncEnabled", false) || realtime)
        QingsongSyncJobService.schedule(context, periodicEnabled)
        if (periodicEnabled) {
            scheduleNextPollAlarm(context)
        } else {
            cancelPollAlarm(context)
        }
        if (boot && paired) {
            rearmNativeDeadlineAlarmsFromCache(context)
        }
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
    fun advanceEventCursor(context: Context, eventId: String, secret: String, url: String) {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")) return
        if (eventId.isBlank()) return
        prefs.edit().putString("lastEventId", eventId).apply()
    }

    @Synchronized
    fun clearEventCursor(context: Context, secret: String, url: String) {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")) return
        prefs.edit().remove("lastEventId").apply()
    }

    private fun mergeBgTombstones(
        existing: JSONArray?,
        incoming: JSONArray?,
        nowMs: Long,
    ): LinkedHashMap<String, Long> {
        val cutoff = nowMs - TOMBSTONE_MAX_AGE_MS
        val map = mutableMapOf<String, Long>()
        fun collect(arr: JSONArray?) {
            if (arr == null) return
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = if (obj.isNull("id")) "" else obj.optString("id").trim()
                val deletedAt = obj.optLong("deletedAt", -1L)
                if (id.isEmpty() || deletedAt < 0L || deletedAt < cutoff) continue
                val prev = map[id]
                if (prev == null || deletedAt > prev) map[id] = deletedAt
            }
        }
        collect(existing)
        collect(incoming)
        val sorted = map.entries
            .sortedWith(compareByDescending<Map.Entry<String, Long>> { it.value }.thenBy { it.key })
            .take(TOMBSTONE_MAX_COUNT)
        val out = LinkedHashMap<String, Long>(sorted.size)
        for ((k, v) in sorted) out[k] = v
        return out
    }

    private fun noticeTimestamp(n: JSONObject): Long {
        val updated = n.optLong("updatedAt", 0L)
        if (updated > 0L) return updated
        val created = n.optLong("createdAt", 0L)
        return if (created > 0L) created else 0L
    }

    private fun noticeStatusPriority(n: JSONObject): Int = when (n.optString("status", "new")) {
        "done" -> 4
        "skip" -> 3
        "todo" -> 2
        "new" -> 1
        else -> 0
    }

    private fun shouldReplaceNotice(existing: JSONObject, candidate: JSONObject): Boolean {
        val tsDiff = noticeTimestamp(candidate).compareTo(noticeTimestamp(existing))
        if (tsDiff != 0) return tsDiff > 0
        val statusDiff = noticeStatusPriority(candidate).compareTo(noticeStatusPriority(existing))
        if (statusDiff != 0) return statusDiff > 0
        val detailDiff = candidate.optString("detail", "").length
            .compareTo(existing.optString("detail", "").length)
        if (detailDiff != 0) return detailDiff > 0
        return candidate.optString("title", "").compareTo(existing.optString("title", "")) > 0
    }

    private fun writeCacheAtomically(context: Context, payload: JSONObject) {
        val data = payload.toString().toByteArray(Charsets.UTF_8)
        val file = cache(context)
        val stream = file.startWrite()
        try {
            stream.write(data)
            file.finishWrite(stream)
        } catch (e: Exception) {
            file.failWrite(stream)
            throw e
        }
    }

    @Synchronized
    fun handleDecryptedEnvelope(
        context: Context,
        json: JSONObject,
        eventId: String,
        secret: String,
        url: String,
    ) {
        val prefs = prefs(context)
        if (secret != prefs.getString("relaySecret", "") || url != prefs.getString("relayUrl", "")) return
        val type = json.optString("type")
        val syncMode = if (json.isNull("syncMode")) "" else json.optString("syncMode").trim()
        val originDeviceId = if (json.isNull("originDeviceId")) "" else json.optString("originDeviceId").trim()
        val isMergeMode = syncMode == "merge" || originDeviceId.isNotEmpty()
        if (type != "push_snapshot" && !(type == "sync_response" && isMergeMode && json.optBoolean("ok", true))) {
            return
        }
        val notices = json.optJSONArray("notices") ?: return
        val ts = json.optLong("serverTime", json.optLong("ts"))
        val storedUpdatedAt = prefs.getLong("updatedAt", 0L)
        if (isMergeMode) {
            var valid = true
            for (i in 0 until notices.length()) {
                val id = notices.optJSONObject(i)?.optString("id")
                if (id.isNullOrBlank()) {
                    valid = false
                    break
                }
            }
            if (valid) {
                val existingObj = runCatching {
                    JSONObject(cache(context).readFully().toString(Charsets.UTF_8))
                }.getOrNull()
                val nowMs = maxOf(System.currentTimeMillis(), ts, storedUpdatedAt)
                val mergedTombstones = mergeBgTombstones(
                    existing = existingObj?.optJSONArray("tombstones"),
                    incoming = json.optJSONArray("tombstones"),
                    nowMs = nowMs,
                )
                val mergedById = LinkedHashMap<String, JSONObject>()
                fun absorb(arr: JSONArray?) {
                    if (arr == null) return
                    for (i in 0 until arr.length()) {
                        val n = arr.optJSONObject(i) ?: continue
                        val id = if (n.isNull("id")) "" else n.optString("id").trim()
                        if (id.isEmpty()) continue
                        val deletedAt = mergedTombstones[id]
                        if (deletedAt != null && deletedAt >= noticeTimestamp(n)) continue
                        val prev = mergedById[id]
                        if (prev == null || shouldReplaceNotice(prev, n)) {
                            mergedById[id] = n
                        }
                    }
                }
                absorb(existingObj?.optJSONArray("notices"))
                absorb(notices)

                val mergedNotices = JSONArray()
                for (n in mergedById.values) mergedNotices.put(n)
                val tombstoneArray = JSONArray()
                for ((id, deletedAt) in mergedTombstones) {
                    tombstoneArray.put(JSONObject().put("id", id).put("deletedAt", deletedAt))
                }
                val nextUpdatedAt = maxOf(storedUpdatedAt, ts)
                val payload = JSONObject()
                    .put("updatedAt", nextUpdatedAt)
                    .put("notices", mergedNotices)
                    .put("tombstones", tombstoneArray)
                    .put("syncMode", "merge")
                    .put("lastEventId", eventId)
                if (originDeviceId.isNotEmpty()) {
                    payload.put("originDeviceId", originDeviceId)
                }
                val originDeviceName = if (json.isNull("originDeviceName")) "" else json.optString("originDeviceName").trim()
                if (originDeviceName.isNotEmpty()) {
                    payload.put("originDeviceName", originDeviceName)
                }
                writeCacheAtomically(context, payload)
                val editor = prefs.edit()
                    .putLong("updatedAt", nextUpdatedAt)
                    .putStringSet("knownNoticeIds", mergedById.keys.toSet())
                if (eventId.isNotBlank()) {
                    editor.putString("lastEventId", eventId)
                }
                editor.apply()
                runCatching { scheduleNativeDeadlineAlarms(context, mergedNotices) }
                    .onFailure { Log.w(TAG, "Failed to schedule native deadline alarms", it) }
                runCatching { CheckInWidgetProvider.refresh(context) }
            }
        } else if (ts > storedUpdatedAt) {
            val known = mutableSetOf<String>()
            var valid = true
            for (i in 0 until notices.length()) {
                val id = notices.optJSONObject(i)?.optString("id")
                if (id.isNullOrBlank()) {
                    valid = false
                    break
                }
                known.add(id)
            }
            if (valid) {
                val payload = JSONObject().put("updatedAt", ts).put("notices", notices)
                    .put("lastEventId", eventId)
                writeCacheAtomically(context, payload)
                prefs.edit().putLong("updatedAt", ts).putStringSet("knownNoticeIds", known)
                    .putString("lastEventId", eventId).apply()
                runCatching { scheduleNativeDeadlineAlarms(context, notices) }
                    .onFailure { Log.w(TAG, "Failed to schedule native deadline alarms", it) }
                runCatching { CheckInWidgetProvider.refresh(context) }
            }
        }
        val push = json.optJSONObject("push")
        val pushId = if (push == null || push.isNull("id")) "" else push.optString("id").trim()
        if (push != null && pushId.isNotEmpty() && prefs.getBoolean("pushAlertEnabled", true) &&
            claim(context, pushId, secret)
        ) {
            val title = if (push.isNull("title")) "轻松日程"
            else push.optString("title").takeIf { it.isNotBlank() } ?: "轻松日程"
            val body = if (push.isNull("body")) "" else push.optString("body")
            val noticeId = if (push.isNull("noticeId")) pushId
            else push.optString("noticeId").takeIf { it.isNotBlank() } ?: pushId
            runCatching {
                postAgendaNotification(
                    context = context,
                    title = title,
                    body = body,
                    noticeId = noticeId,
                    notificationKey = pushId,
                )
            }.onFailure { Log.w(TAG, "Failed to post background push notification", it) }
        }
    }

    @Synchronized
    fun cancelNativeDeadlineAlarms(context: Context) {
        val prefs = prefs(context)
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as? AlarmManager
        val stored = runCatching {
            JSONArray(prefs.getString("nativeDeadlineAlarmIds", "[]") ?: "[]")
        }.getOrElse { JSONArray() }
        if (alarmManager != null) {
            for (i in 0 until stored.length()) {
                val reqCode = stored.optInt(i, -1)
                if (reqCode < DEADLINE_ID_BASE) continue
                val pending = PendingIntent.getBroadcast(
                    context,
                    reqCode,
                    Intent(context, QingsongDeadlineAlarmReceiver::class.java),
                    pendingIntentFlags(PendingIntent.FLAG_NO_CREATE),
                )
                if (pending != null) {
                    alarmManager.cancel(pending)
                    pending.cancel()
                }
            }
        }
        prefs.edit().putString("nativeDeadlineAlarmIds", "[]").apply()
    }

    @Synchronized
    fun rearmNativeDeadlineAlarmsFromCache(context: Context) {
        // Dart cancels native alarms after importing a snapshot. An old mailbox
        // file should not recreate them on boot or when the clock changes.
        if (prefs(context).getString("nativeDeadlineAlarmIds", "[]") == "[]") return
        val notices = runCatching {
            JSONObject(cache(context).readFully().toString(Charsets.UTF_8)).optJSONArray("notices")
        }.getOrNull() ?: return
        runCatching { scheduleNativeDeadlineAlarms(context, notices) }
            .onFailure { Log.w(TAG, "Failed to rearm native deadline alarms", it) }
    }

    private data class NativeDeadlineAlarm(
        val triggerAtMs: Long,
        val noticeId: String,
        val title: String,
        val deadline: String,
        val minutes: Int,
    )

    private fun parseDeadlineMillis(deadline: String): Long? {
        val match = DEADLINE_REGEX.matchEntire(deadline.trim()) ?: return null
        val year = match.groupValues[1].toIntOrNull() ?: return null
        val month = match.groupValues[2].toIntOrNull() ?: return null
        val day = match.groupValues[3].toIntOrNull() ?: return null
        val hasTime = match.groupValues[4].isNotEmpty()
        val hour = if (hasTime) (match.groupValues[4].toIntOrNull() ?: return null) else 23
        val minute = if (hasTime) (match.groupValues[5].toIntOrNull() ?: return null) else 59
        val second = if (hasTime) 0 else 59
        if (month !in 1..12 || day !in 1..31 || hour !in 0..23 || minute !in 0..59) return null
        return runCatching {
            Calendar.getInstance().apply {
                isLenient = false
                set(Calendar.YEAR, year)
                set(Calendar.MONTH, month - 1)
                set(Calendar.DAY_OF_MONTH, day)
                set(Calendar.HOUR_OF_DAY, hour)
                set(Calendar.MINUTE, minute)
                set(Calendar.SECOND, second)
                set(Calendar.MILLISECOND, 0)
            }.timeInMillis
        }.getOrNull()
    }

    @Synchronized
    private fun scheduleNativeDeadlineAlarms(context: Context, notices: JSONArray) {
        cancelNativeDeadlineAlarms(context)
        val prefs = prefs(context)
        if (!prefs.getBoolean("deadlineReminderEnabled", true)) return
        val minutesList = deadlineMinutes(context)
        if (minutesList.isEmpty()) return
        val dartCovered = dartScheduledDeadlines(context)
        val overridden = prefs.getStringSet("locallyOverriddenIds", emptySet()).orEmpty()
        val now = System.currentTimeMillis()
        val candidates = mutableListOf<NativeDeadlineAlarm>()
        for (i in 0 until notices.length()) {
            val n = notices.optJSONObject(i) ?: continue
            val status = n.optString("status", "new")
            if (status == "done" || status == "skip") continue
            val id = if (n.isNull("id")) "" else n.optString("id").trim()
            val title = if (n.isNull("title")) "" else n.optString("title").trim()
            val deadline = if (n.isNull("deadline")) "" else n.optString("deadline").trim()
            if (id.isEmpty() || title.isEmpty() || deadline.isEmpty()) continue
            if (id in overridden || dartCovered.optString(id) == deadline) continue
            val dueMs = parseDeadlineMillis(deadline) ?: continue
            for (mins in minutesList) {
                val triggerAt = dueMs - mins * 60_000L
                if (triggerAt > now) {
                    candidates.add(NativeDeadlineAlarm(triggerAt, id, title, deadline, mins))
                }
            }
        }
        if (candidates.isEmpty()) return
        candidates.sortWith(compareBy<NativeDeadlineAlarm> { it.triggerAtMs }.thenBy { it.noticeId })
        val used = mutableSetOf<Int>()
        val scheduledIds = JSONArray()
        for (item in candidates.take(40)) {
            var reqCode = DEADLINE_ID_BASE +
                (("${item.noticeId}:${item.minutes}".hashCode()) and Int.MAX_VALUE) % 1000000
            while (!used.add(reqCode)) {
                reqCode = if (reqCode == DEADLINE_ID_BASE + 999999) DEADLINE_ID_BASE else reqCode + 1
            }
            val intent = Intent(context, QingsongDeadlineAlarmReceiver::class.java)
                .putExtra("noticeId", item.noticeId)
                .putExtra("title", item.title)
                .putExtra("deadline", item.deadline)
                .putExtra("notificationId", reqCode)
            val pending = PendingIntent.getBroadcast(
                context,
                reqCode,
                intent,
                pendingIntentFlags(PendingIntent.FLAG_UPDATE_CURRENT),
            )
            if (scheduleAlarmClockOrFallback(context, item.triggerAtMs, pending) != AlarmResult.FAILED) {
                scheduledIds.put(reqCode)
            }
        }
        prefs.edit().putString("nativeDeadlineAlarmIds", scheduledIds.toString()).apply()
    }

    @Synchronized
    fun isNoticeActiveInCache(context: Context, noticeId: String, deadline: String): Boolean {
        val prefs = prefs(context)
        if (noticeId in prefs.getStringSet("locallyOverriddenIds", emptySet()).orEmpty() ||
            dartScheduledDeadlines(context).optString(noticeId) == deadline
        ) return false
        val notices = runCatching {
            JSONObject(cache(context).readFully().toString(Charsets.UTF_8)).optJSONArray("notices")
        }.getOrNull() ?: return false
        for (i in 0 until notices.length()) {
            val n = notices.optJSONObject(i) ?: continue
            if (n.optString("id") == noticeId) {
                val status = n.optString("status", "new")
                return status != "done" && status != "skip" && n.optString("deadline").trim() == deadline
            }
        }
        return false
    }

    @Suppress("DEPRECATION")
    fun postAgendaNotification(
        context: Context,
        title: String,
        body: String,
        noticeId: String,
        notificationKey: String = noticeId,
        idBase: Int = 72000000,
    ) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "日程与截止提醒", NotificationManager.IMPORTANCE_HIGH).apply {
                    enableVibration(true)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                },
            )
            Notification.Builder(context, CHANNEL)
        } else {
            Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
        }
        val id = idBase + (notificationKey.hashCode() and Int.MAX_VALUE) % 1000000
        val intent = Intent(context, MainActivity::class.java)
            .putExtra("open_tab", "qingsong")
            .putExtra("noticeId", noticeId)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pending = PendingIntent.getActivity(
            context,
            id,
            intent,
            pendingIntentFlags(PendingIntent.FLAG_UPDATE_CURRENT),
        )
        manager.notify(
            id,
            builder.setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(title)
                .setContentText(body)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setCategory(Notification.CATEGORY_REMINDER)
                .setDefaults(Notification.DEFAULT_ALL)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setContentIntent(pending)
                .setAutoCancel(true)
                .build(),
        )
    }
}
