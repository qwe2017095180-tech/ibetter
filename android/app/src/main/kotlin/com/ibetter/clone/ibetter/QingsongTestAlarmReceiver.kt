package com.ibetter.clone.ibetter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log

class QingsongTestAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        runCatching {
            QingsongBackgroundStore.postAgendaNotification(
                context = context.applicationContext,
                title = "轻松打卡 · 锁屏后台提醒测试成功",
                body = "说明本机在后台/锁屏状态下可以准时弹出提醒！",
                noticeId = "test:lockscreen",
                idBase = 74000000,
            )
        }.onFailure { Log.w("QingsongTestAlarm", "Failed to post test alarm", it) }
    }
}
