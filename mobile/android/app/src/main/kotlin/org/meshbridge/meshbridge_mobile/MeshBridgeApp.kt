package org.meshbridge.meshbridge_mobile

import android.app.Application
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * Creates one Flutter engine per process and caches it.
 *
 * The Dart bridge runs in this engine, not in the activity. When the user
 * swipes the app away, the activity is destroyed but the engine (and the
 * bridge) keep running for as long as BridgeService keeps the process in the
 * foreground. Opening the app again re-attaches the UI to the same engine.
 */
class MeshBridgeApp : Application() {
    companion object {
        const val ENGINE_ID = "meshbridge"
        const val CHANNEL = "org.meshbridge/keepalive"

        /** Lets the service forward a notification "Stop" tap to Dart. */
        @Volatile
        var channel: MethodChannel? = null
            private set
    }

    override fun onCreate() {
        super.onCreate()
        val engine = FlutterEngine(this)
        val ch = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    try {
                        BridgeService.start(this, call.argument<String>("text") ?: "")
                        result.success(null)
                    } catch (e: RuntimeException) {
                        // Android 12+ refuses to start a foreground service while
                        // the app is in the background (e.g. resuming after a
                        // restart); the user then has to open the app once.
                        if (BridgeService.isRunning) result.success(null)
                        else result.error("start_failed", e.message, null)
                    }
                }
                "update" -> {
                    BridgeService.update(this, call.argument<String>("text") ?: "")
                    result.success(null)
                }
                "stop" -> {
                    BridgeService.stop(this)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        channel = ch
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    }

    /** Called by BridgeService (main thread) when the user taps Stop. */
    fun requestStop() {
        Handler(Looper.getMainLooper()).post { channel?.invokeMethod("stopRequested", null) }
    }
}
