package com.ibetter.clone.ibetter

import android.content.Context
import android.content.Intent
import com.google.zxing.BarcodeFormat
import com.google.zxing.client.android.Intents
import com.journeyapps.barcodescanner.CaptureActivity

// CaptureManager requests CAMERA on resume. Volume up/down controls the torch.
class QrScanActivity : CaptureActivity() {
    companion object {
        fun intentFor(context: Context): Intent =
            Intent(context, QrScanActivity::class.java).apply {
                action = Intents.Scan.ACTION
                putExtra(Intents.Scan.FORMATS, BarcodeFormat.QR_CODE.name)
                putExtra(Intents.Scan.BEEP_ENABLED, false)
                putExtra(Intents.Scan.PROMPT_MESSAGE, "对准电脑上的配对二维码 · 音量键开关手电筒")
                putExtra(Intents.Scan.SHOW_MISSING_CAMERA_PERMISSION_DIALOG, true)
                putExtra(
                    Intents.Scan.MISSING_CAMERA_PERMISSION_DIALOG_MESSAGE,
                    "请在系统设置中允许相机权限，或返回使用粘贴口令配对。"
                )
            }

        fun resultText(data: Intent?): String? = data?.getStringExtra(Intents.Scan.RESULT)
    }
}
