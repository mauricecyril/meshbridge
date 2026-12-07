package org.meshbridge.meshbridge_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * A foreground service whose only job is to keep the app's process alive
 * (with a visible notification) while the bridge runs. All bridging happens
 * in Dart; this service holds no Bluetooth objects itself.
 *
 * Type "connectedDevice" is the Android 14+ foreground-service type for apps
 * that stay connected to external hardware such as BLE radios.
 */
class BridgeService : Service() {
    companion object {
        private const val CHANNEL_ID = "bridge"
        private const val NOTIFICATION_ID = 1
        private const val EXTRA_TEXT = "text"
        private const val ACTION_STOP = "org.meshbridge.STOP"

        @Volatile
        private var running = false

        val isRunning: Boolean get() = running

        fun start(ctx: Context, text: String) {
            val i = Intent(ctx, BridgeService::class.java).putExtra(EXTRA_TEXT, text)
            ContextCompat.startForegroundService(ctx, i)
        }

        /** Refreshes the notification text; does nothing if not running. */
        fun update(ctx: Context, text: String) {
            if (!running) return
            val nm = ctx.getSystemService(NotificationManager::class.java)
            nm.notify(NOTIFICATION_ID, build(ctx, text))
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, BridgeService::class.java))
        }

        private fun build(ctx: Context, text: String): Notification {
            val open = PendingIntent.getActivity(
                ctx, 0,
                Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val stop = PendingIntent.getService(
                ctx, 1,
                Intent(ctx, BridgeService::class.java).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            return NotificationCompat.Builder(ctx, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("MeshBridge is relaying")
                .setContentText(text)
                .setContentIntent(open)
                .addAction(0, "Stop", stop)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .build()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            (application as? MeshBridgeApp)?.requestStop()
            stopSelf()
            return START_NOT_STICKY
        }
        createChannel()
        val notification = build(this, intent?.getStringExtra(EXTRA_TEXT) ?: "Starting…")
        val type = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, type)
        running = true
        // If Android kills the process, it recreates the service; the Dart side
        // then resumes the bridge because it remembers that it was running.
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    private fun createChannel() {
        val nm = getSystemService(NotificationManager::class.java)
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            val ch = NotificationChannel(CHANNEL_ID, "Bridge status", NotificationManager.IMPORTANCE_LOW)
            ch.description = "Shown while MeshBridge relays messages"
            ch.setShowBadge(false)
            nm.createNotificationChannel(ch)
        }
    }
}
