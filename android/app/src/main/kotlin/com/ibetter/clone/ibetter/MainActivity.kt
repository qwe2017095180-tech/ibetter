package com.ibetter.clone.ibetter

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    companion object {
        private const val UPDATER_CHANNEL = "com.ibetter.clone.ibetter/updater"
        private const val NATIVE_BRIDGE_CHANNEL = "com.ibetter.clone.ibetter/native_bridge"
        private const val SCAN_QR_REQUEST_CODE = 10043
        private const val PICK_IMAGE_REQUEST_CODE = 10042
    }

    private var pendingScanResult: MethodChannel.Result? = null
    private var pendingImageResult: MethodChannel.Result? = null
    private var pendingImageSlot: String = "avatar"
    private var soundPlayer: SoundEffectsPlayer? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        soundPlayer = SoundEffectsPlayer(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getAppVersion" -> {
                        try {
                            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                packageManager.getPackageInfo(
                                    packageName,
                                    android.content.pm.PackageManager.PackageInfoFlags.of(0)
                                )
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getPackageInfo(packageName, 0)
                            }
                            val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                                pkgInfo.longVersionCode
                            } else {
                                @Suppress("DEPRECATION")
                                pkgInfo.versionCode.toLong()
                            }
                            result.success(
                                mapOf(
                                    "versionName" to (pkgInfo.versionName ?: "1.0.0"),
                                    "versionCode" to versionCode.toInt()
                                )
                            )
                        } catch (e: Exception) {
                            result.error("VERSION_ERROR", e.message, null)
                        }
                    }

                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "Missing APK path", null)
                            return@setMethodCallHandler
                        }
                        val file = File(path)
                        if (!file.exists()) {
                            result.error("FILE_NOT_FOUND", "APK file not found: $path", null)
                            return@setMethodCallHandler
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !packageManager.canRequestPackageInstalls()
                        ) {
                            val settingsIntent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(settingsIntent)
                            result.success("permission_required")
                            return@setMethodCallHandler
                        }
                        try {
                            val uri = FileProvider.getUriForFile(
                                this,
                                "$packageName.fileprovider",
                                file
                            )
                            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            startActivity(installIntent)
                            result.success("launched")
                        } catch (e: Exception) {
                            result.error("INSTALL_ERROR", e.message, null)
                        }
                    }

                    "openUrl" -> {
                        val url = call.argument<String>("url")?.trim()
                        if (url.isNullOrEmpty() ||
                            (!url.startsWith("https://") && !url.startsWith("http://"))
                        ) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    }

                    "isOnWifi" -> {
                        val isWifi = try {
                            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                            if (cm == null) {
                                false
                            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                val network = cm.activeNetwork
                                val caps = if (network != null) cm.getNetworkCapabilities(network) else null
                                caps != null &&
                                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                            } else {
                                @Suppress("DEPRECATION")
                                val info = cm.activeNetworkInfo
                                @Suppress("DEPRECATION")
                                info != null &&
                                    info.isConnected &&
                                    info.type == ConnectivityManager.TYPE_WIFI
                            }
                        } catch (_: Exception) {
                            false
                        }
                        result.success(isWifi)
                    }

                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NATIVE_BRIDGE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scanQrCode" -> {
                        if (pendingScanResult != null) {
                            result.success(null)
                        } else {
                            pendingScanResult = result
                            try {
                                @Suppress("DEPRECATION")
                                startActivityForResult(QrScanActivity.intentFor(this), SCAN_QR_REQUEST_CODE)
                            } catch (_: Exception) {
                                pendingScanResult = null
                                result.success(null)
                            }
                        }
                    }
                    "configureQingsongBackground" -> {
                        runCatching { QingsongBackgroundStore.configure(this, call.arguments as Map<*, *>) }
                            .onFailure { Log.w("QingsongBridge", "configureQingsongBackground failed", it) }
                        result.success(null)
                    }
                    "syncNativeDeadlineState" -> {
                        runCatching { QingsongBackgroundStore.syncDartDeadlines(this, call.arguments as Map<*, *>) }
                            .onFailure { Log.w("QingsongBridge", "syncNativeDeadlineState failed", it) }
                        result.success(null)
                    }
                    "triggerQingsongBackgroundPoll" -> {
                        kotlin.concurrent.thread {
                            runCatching { QingsongMailbox(applicationContext).read(false) }
                            runOnUiThread { result.success(null) }
                        }
                    }
                    "readBackgroundNoticesCache" -> {
                        kotlin.concurrent.thread {
                            val data = runCatching { QingsongBackgroundStore.read(applicationContext) }.getOrNull()
                            runOnUiThread { result.success(data) }
                        }
                    }
                    "claimQingsongPush" -> result.success(runCatching {
                        QingsongBackgroundStore.claim(this, call.argument<String>("id").orEmpty(),
                            call.argument<String>("relaySecret").orEmpty())
                    }.getOrDefault(false))
                    "refreshQingsongWidget" -> {
                        runCatching { CheckInWidgetProvider.refresh(this) }
                        result.success(null)
                    }
                    "consumeQingsongTab" -> {
                        val open = intent?.getStringExtra("open_tab") == "qingsong" ||
                            intent?.getStringExtra("payload")?.startsWith("qingsong:") == true
                        if (open) {
                            intent?.removeExtra("open_tab")
                            intent?.removeExtra("payload")
                        }
                        result.success(open)
                    }
                    "getNotificationHealth" -> result.success(runCatching { notificationHealth() }.getOrNull())
                    "openNotificationSettings" -> result.success(openNotificationSettings(call.argument("channelId")))
                    "openExactAlarmSettings" -> result.success(
                        (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            launchSettings(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, appUri))) ||
                            openApplicationDetails(),
                    )
                    "openAutoStartSettings" -> result.success(openAutoStartSettings())
                    "scheduleNativeTestAlarm" -> result.success(runCatching {
                        scheduleTestAlarm(call.argument<Int>("delaySeconds") ?: 15)
                    }.getOrElse { mapOf("ok" to false, "exact" to false, "triggerAt" to 0L) })
                    "isIgnoringBatteryOptimizations" -> result.success(ignoringBatteryOptimizations())
                    "openBatteryOptimizationSettings" -> result.success(runCatching {
                        if (Build.VERSION.SDK_INT >= 23) {
                            val direct = runCatching {
                                startActivity(
                                    Intent(
                                        Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                        Uri.parse("package:$packageName"),
                                    ),
                                )
                                true
                            }.getOrDefault(false)
                            if (direct) true
                            else {
                                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                                true
                            }
                        } else false
                    }.getOrDefault(false))
                    "pickImage" -> {
                        val slot = call.argument<String>("slot") ?: "avatar"
                        if (pendingImageResult != null) {
                            pendingImageResult?.success(null)
                            pendingImageResult = null
                        }
                        pendingImageResult = result
                        pendingImageSlot = slot.replace(Regex("[^a-zA-Z0-9_-]"), "_")

                        val candidates = buildList {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                add(
                                    Intent(android.provider.MediaStore.ACTION_PICK_IMAGES).apply {
                                        type = "image/*"
                                    },
                                )
                            }
                            add(
                                Intent(
                                    Intent.ACTION_PICK,
                                    android.provider.MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                                ).apply {
                                    type = "image/*"
                                },
                            )
                            add(
                                Intent(Intent.ACTION_GET_CONTENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = "image/*"
                                },
                            )
                            add(
                                Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = "image/*"
                                },
                            )
                        }

                        var launched = false
                        @Suppress("DEPRECATION")
                        for (candidate in candidates) {
                            try {
                                startActivityForResult(candidate, PICK_IMAGE_REQUEST_CODE)
                                launched = true
                                break
                            } catch (_: Exception) {
                            }
                        }
                        if (!launched) {
                            pendingImageResult = null
                            result.error("PICKER_UNAVAILABLE", "No image picker activity found", null)
                        }
                    }

                    "playSound" -> {
                        val type = call.argument<String>("type") ?: "checkin"
                        soundPlayer?.play(type)
                        result.success(null)
                    }

                    "updateHomeWidget" -> {
                        val title = call.argument<String>("title") ?: "轻松打卡"
                        val lines = call.argument<List<String>>("lines") ?: emptyList()
                        val doneCount = call.argument<Int>("doneCount") ?: 0
                        val totalCount = call.argument<Int>("totalCount") ?: 0
                        CheckInWidgetProvider.saveAndUpdate(
                            context = this,
                            title = title,
                            lines = lines,
                            doneCount = doneCount,
                            totalCount = totalCount,
                        )
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private val appUri: Uri get() = Uri.parse("package:$packageName")

    private fun ignoringBatteryOptimizations(): Boolean = runCatching {
        Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
            (getSystemService(POWER_SERVICE) as PowerManager).isIgnoringBatteryOptimizations(packageName)
    }.getOrDefault(false)

    private fun notificationHealth(): Map<String, Any> {
        val prefs = QingsongBackgroundStore.prefs(this)
        val result = mutableMapOf<String, Any>(
            "notificationsEnabled" to NotificationManagerCompat.from(this).areNotificationsEnabled(),
            "agendaChannelEnabled" to true,
            "agendaChannelHighPriority" to true,
            "habitChannelEnabled" to true,
            "habitChannelHighPriority" to true,
            "exactAlarmAllowed" to QingsongBackgroundStore.canScheduleExactAlarms(this),
            "ignoringBatteryOptimizations" to ignoringBatteryOptimizations(),
            "realtimeServiceRunning" to QingsongPushForegroundService.isRunning,
            "realtimeServiceStale" to QingsongPushForegroundService.isStale(),
            "lastBackgroundPollAt" to prefs.getLong("lastBackgroundPollAt", 0L),
            "lastBackgroundSuccessAt" to prefs.getLong("lastBackgroundSuccessAt", 0L),
            "lastBackgroundError" to prefs.getString("lastBackgroundError", "").orEmpty(),
            "manufacturer" to Build.MANUFACTURER,
            "sdkInt" to Build.VERSION.SDK_INT,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            for ((key, id) in listOf("agenda" to QingsongBackgroundStore.CHANNEL, "habit" to "habit_reminders")) {
                val channel = manager.getNotificationChannel(id) ?: continue
                result["${key}ChannelEnabled"] = channel.importance != NotificationManager.IMPORTANCE_NONE
                result["${key}ChannelHighPriority"] = channel.importance >= NotificationManager.IMPORTANCE_HIGH
                result["${key}ChannelSilent"] = channel.sound == null
            }
        }
        return result
    }

    private fun launchSettings(intent: Intent): Boolean = runCatching {
        startActivity(intent)
        true
    }.getOrDefault(false)

    private fun openApplicationDetails() =
        launchSettings(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, appUri))

    private fun openNotificationSettings(channelId: String?): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!channelId.isNullOrBlank() && launchSettings(
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, channelId),
                )
            ) return true
            if (launchSettings(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
            ) return true
        }
        return openApplicationDetails()
    }

    private fun openAutoStartSettings(): Boolean {
        // These activities vary by firmware and some are private. Try only the
        // matching vendor and fall back on both missing and denied activities.
        val pages = when (Build.MANUFACTURER.lowercase()) {
            "xiaomi", "redmi", "poco" -> listOf(
                "com.miui.securitycenter" to "com.miui.permcenter.autostart.AutoStartManagementActivity",
            )
            "huawei", "honor" -> listOf(
                "com.huawei.systemmanager" to "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                "com.huawei.systemmanager" to "com.huawei.systemmanager.optimize.process.ProtectActivity",
                "com.hihonor.systemmanager" to "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
            )
            "oppo", "realme", "oneplus" -> listOf(
                "com.oplus.safecenter" to "com.oplus.safecenter.startupapp.StartupAppListActivity",
                "com.coloros.safecenter" to "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                "com.oppo.safe" to "com.oppo.safe.permission.startup.StartupAppListActivity",
            )
            "vivo", "iqoo" -> listOf(
                "com.vivo.permissionmanager" to "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
                "com.iqoo.secure" to "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager",
            )
            "samsung" -> listOf(
                "com.samsung.android.lool" to "com.samsung.android.sm.ui.battery.BatteryActivity",
            )
            else -> emptyList()
        }
        return pages.any { (pkg, activity) ->
            launchSettings(Intent().setComponent(ComponentName(pkg, activity)))
        } || openApplicationDetails()
    }

    private fun scheduleTestAlarm(delaySeconds: Int): Map<String, Any> {
        val triggerAt = System.currentTimeMillis() + delaySeconds.coerceIn(1, 86400) * 1000L
        val pending = PendingIntent.getBroadcast(
            this, 77906, Intent(this, QingsongTestAlarmReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val scheduled = QingsongBackgroundStore.scheduleAlarmClockOrFallback(this, triggerAt, pending)
        return mapOf(
            "ok" to (scheduled != QingsongBackgroundStore.AlarmResult.FAILED),
            "exact" to (scheduled == QingsongBackgroundStore.AlarmResult.EXACT),
            "triggerAt" to triggerAt,
        )
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }

    override fun onDestroy() {
        soundPlayer?.release()
        soundPlayer = null
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: android.content.Intent?,
    ) {
        if (requestCode == SCAN_QR_REQUEST_CODE) {
            val callback = pendingScanResult
            pendingScanResult = null
            callback?.success(if (resultCode == RESULT_OK) QrScanActivity.resultText(data) else null)
            return
        }
        if (requestCode == PICK_IMAGE_REQUEST_CODE) {
            val callback = pendingImageResult
            pendingImageResult = null
            if (callback != null) {
                if (resultCode == android.app.Activity.RESULT_OK && data?.data != null) {
                    val copied = copyPickedImageToFiles(data.data!!, pendingImageSlot)
                    callback.success(copied)
                } else {
                    callback.success(null)
                }
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun copyPickedImageToFiles(uri: android.net.Uri, slot: String): String? {
        return try {
            val mime = contentResolver.getType(uri)?.lowercase() ?: ""
            val ext = when {
                mime.contains("png") -> "png"
                mime.contains("webp") -> "webp"
                else -> "jpg"
            }
            val outDir = File(filesDir, "profile_media").apply { mkdirs() }
            val stamp = System.currentTimeMillis()
            val outFile = File(outDir, "${slot}_$stamp.$ext")
            contentResolver.openInputStream(uri)?.use { input ->
                java.io.FileOutputStream(outFile).use { output ->
                    input.copyTo(output)
                }
            } ?: return null
            outDir.listFiles()?.forEach { f ->
                if (f.name.startsWith("${slot}_") && f.name != outFile.name) {
                    f.delete()
                }
            }
            outFile.absolutePath
        } catch (_: Exception) {
            null
        }
    }
}
