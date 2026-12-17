package com.ibetter.clone.ibetter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class QingsongBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        runCatching { QingsongBackgroundStore.schedule(context, boot = true) }
    }
}
