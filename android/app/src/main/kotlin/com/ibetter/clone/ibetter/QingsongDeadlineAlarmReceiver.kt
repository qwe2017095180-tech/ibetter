package com.ibetter.clone.ibetter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

class QingsongDeadlineAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val appContext = context.applicationContext
        val prefs = QingsongBackgroundStore.prefs(appContext)
        if (!prefs.getBoolean("deadlineReminderEnabled", true)) return
        val noticeId = intent?.getStringExtra("noticeId")?.trim().orEmpty()
        val title = intent?.getStringExtra("title")?.trim().orEmpty()
        val deadline = intent?.getStringExtra("deadline")?.trim().orEmpty()
        val notificationId = intent?.getIntExtra("notificationId", 0) ?: 0
        if (noticeId.isEmpty() || title.isEmpty()) return
        if (!QingsongBackgroundStore.isNoticeActiveInCache(appContext, noticeId, deadline)) return
        runCatching {
            QingsongBackgroundStore.postAgendaNotification(
                context = appContext,
                title = title,
                body = if (deadline.isNotEmpty()) "截止时间 $deadline" else "日程即将截止",
                noticeId = noticeId,
                notificationKey = "$noticeId:$deadline:$notificationId",
                idBase = 73000000,
            )
        }.onFailure { Log.w("QingsongDeadlineAlarm", "Failed to post deadline alarm", it) }
    }
}
