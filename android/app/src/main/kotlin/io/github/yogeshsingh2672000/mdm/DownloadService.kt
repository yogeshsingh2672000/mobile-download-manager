package io.github.yogeshsingh2672000.mdm

import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * A foreground service that keeps MDM alive while downloads run, even with
 * the screen off or the app closed. It only shows the progress notification;
 * the downloading itself happens in Flutter.
 */
class DownloadService : Service() {
    companion object {
        private const val NOTIFICATION_ID = 1

        @Volatile private var running = false
        @Volatile private var title = "MDM"
        @Volatile private var text = ""
        @Volatile private var progress: Int? = null

        fun update(context: Context, title: String, text: String, progress: Int?) {
            this.title = title
            this.text = text
            this.progress = progress
            if (running) {
                context.getSystemService(NotificationManager::class.java)
                    .notify(NOTIFICATION_ID, Notifications.active(context, title, text, progress))
                return
            }
            val intent = Intent(context, DownloadService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                // Android refuses to start it from the background; downloads still
                // run while MDM is open.
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, DownloadService::class.java))
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = Notifications.active(this, title, text, progress)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        running = true
        if (wakeLock == null) {
            // Keep the processor awake with the screen off, for at most 6 hours.
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mdm:downloads")
                .apply {
                    setReferenceCounted(false)
                    acquire(6 * 60 * 60 * 1000L)
                }
        }
        return START_NOT_STICKY
    }

    /** Android 15+ limits this kind of service to 6 hours a day. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }
}
