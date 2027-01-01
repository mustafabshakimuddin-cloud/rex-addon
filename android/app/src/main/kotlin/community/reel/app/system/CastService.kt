package community.reel.app.system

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
import community.reel.app.MainActivity
import community.reel.app.R
import community.reel.app.ReelApplication
import community.reel.app.ui.tr
import community.reel.core.Platform
import community.reel.core.cast.CastCenter
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * Keeps the phone in touch with the TV while something plays there and Reel is in the background,
 * so the next episode and a fresh link are there when the TV asks. Its notification pauses, plays
 * and stops the TV.
 */
class CastService : Service() {
    private var watch: Job? = null
    private var shown: String? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val cast = (application as ReelApplication).stores.cast ?: run { stopSelf(); return START_NOT_STICKY }
        show(cast)
        when (intent?.action) {
            TOGGLE -> cast.togglePlay()
            STOP -> cast.stop()
        }
        watch?.cancel()
        watch = Platform.scope.launch {
            cast.changes.collect {
                if (!cast.isPlaying && cast.sending == null) {
                    ServiceCompat.stopForeground(this@CastService, ServiceCompat.STOP_FOREGROUND_REMOVE)
                    isRunning = false
                    stopSelf()
                } else show(cast)
            }
        }
        return START_NOT_STICKY
    }

    private fun show(cast: CastCenter) {
        val title = cast.current?.target?.displayTitle ?: "Reel"
        val paused = cast.state.status == "paused"
        val place = "Playing on %s".tr(cast.tv?.name ?: "TV")
        val key = "$title|$paused|$place"
        if (key == shown) return
        val first = shown == null
        shown = key
        fun action(name: String) = PendingIntent.getService(this, name.hashCode(), Intent(this, CastService::class.java).setAction(name),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val notification = NotificationCompat.Builder(this, Notifier.CASTING)
            .setSmallIcon(R.drawable.ic_notification).setContentTitle(title).setContentText(place).setContentIntent(open)
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true).setShowWhen(false)
            .addAction(0, (if (paused) "Play" else "Pause").tr(), action(TOGGLE))
            .addAction(0, "Stop".tr(), action(STOP))
            .build()
        val type = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE else 0
        if (first) runCatching { ServiceCompat.startForeground(this, ID, notification, type) }
        else runCatching { getSystemService(android.app.NotificationManager::class.java).notify(ID, notification) }
    }

    override fun onDestroy() {
        watch?.cancel()
        isRunning = false
        super.onDestroy()
    }

    companion object {
        private const val ID = 4803
        private const val TOGGLE = "community.reel.cast.TOGGLE"
        private const val STOP = "community.reel.cast.STOP"
        private var isRunning = false

        /** Called while Reel is on screen, which is when Android lets a service like this start. */
        fun start(context: Context) {
            if (isRunning) return
            isRunning = runCatching { ContextCompat.startForegroundService(context, Intent(context, CastService::class.java)) }.isSuccess
        }
    }
}
