# CaptureActivity is launched by explicit intent. The decorated view is inflated from XML.
-keep class com.ibetter.clone.ibetter.QrScanActivity { *; }
-keep class com.journeyapps.barcodescanner.** extends android.view.View { public <init>(...); }
-keepclassmembers enum com.google.zxing.BarcodeFormat { *; }
