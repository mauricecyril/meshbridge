package org.meshbridge.meshbridge_mobile

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Shows the UI of the engine cached by [MeshBridgeApp]. Activity-only
 * features (permission prompts, opening system settings) are served on a
 * separate channel that is released in [cleanUpFlutterEngine], so the
 * long-lived engine never holds a reference to a destroyed activity.
 */
class MainActivity : FlutterActivity() {
    private var activityChannel: MethodChannel? = null

    override fun getCachedEngineId(): String = MeshBridgeApp.ENGINE_ID

    // The engine outlives the activity on purpose (see MeshBridgeApp).
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "org.meshbridge/activity")
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestNotificationPermission" -> {
                    if (Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                    ) {
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001)
                    }
                    result.success(null)
                }
                "openBatterySettings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                    } catch (e: ActivityNotFoundException) {
                        startActivity(Intent(Settings.ACTION_SETTINGS))
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        activityChannel = ch
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        activityChannel?.setMethodCallHandler(null)
        activityChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
