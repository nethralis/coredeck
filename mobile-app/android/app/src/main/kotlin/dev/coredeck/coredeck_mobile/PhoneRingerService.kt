package dev.coredeck.coredeck_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Plays a loud alarm using AudioAttributes.USAGE_ALARM (bypasses Silent & Vibrate modes),
 * temporarily boosts STREAM_ALARM volume, vibrates, posts a high-priority full-screen Stop
 * notification, and launches PhoneRingerActivity so the user can find a misplaced phone.
 */
class PhoneRingerService : Service() {
    companion object {
        private const val CHANNEL_ID = "qove_ring_phone_alarm"
        private const val NOTIF_ID = 5240
        const val EXTRA_FROM_HOST = "from_host"
        private const val ACTION_START = "dev.coredeck.coredeck_mobile.RING_START"
        private const val ACTION_STOP = "dev.coredeck.coredeck_mobile.RING_STOP"

        @Volatile
        var isRinging: Boolean = false
            private set

        @Volatile
        var currentHostName: String = "PC"
            private set

        fun start(context: Context, fromHost: String = "PC") {
            val intent = Intent(context, PhoneRingerService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_FROM_HOST, fromHost)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            isRinging = false
            try {
                context.stopService(Intent(context, PhoneRingerService::class.java))
            } catch (_: Throwable) {}
            PhoneRingerActivity.finishIfActive()
        }
    }

    private var mediaPlayer: MediaPlayer? = null
    private var vibrator: Vibrator? = null
    private var originalAlarmVolume: Int? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val autoStopRunnable = Runnable { stopSelf() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }

        val host = intent?.getStringExtra(EXTRA_FROM_HOST)?.takeIf { it.isNotBlank() } ?: "PC"
        currentHostName = host
        isRinging = true

        startAlarmForegroundNotification(host)
        startAlarmAudioAndVibration()
        launchFullScreenRingerActivity(host)

        mainHandler.removeCallbacks(autoStopRunnable)
        mainHandler.postDelayed(autoStopRunnable, 90_000L) // 90s safety auto-stop
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isRinging = false
        mainHandler.removeCallbacks(autoStopRunnable)
        stopAlarmAudioAndVibration()
        PhoneRingerActivity.finishIfActive()
        super.onDestroy()
    }

    private fun startAlarmForegroundNotification(host: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "Ring My Phone Alarm",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Find-my-phone alarm triggered from Qove PC."
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            nm?.createNotificationChannel(ch)
        }

        val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }

        val fullScreenIntent = Intent(this, PhoneRingerActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra(EXTRA_FROM_HOST, host)
        }
        val fullScreenPi = PendingIntent.getActivity(this, NOTIF_ID, fullScreenIntent, piFlags)

        val stopIntent = Intent(this, ClipboardActionReceiver::class.java).apply {
            action = ClipboardActionReceiver.ACTION_STOP_RING
        }
        val stopPi = PendingIntent.getBroadcast(this, NOTIF_ID + 1, stopIntent, piFlags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val notif = builder
            .setSmallIcon(applicationInfo.icon)
            .setContentTitle("Qove Ring Phone")
            .setContentText("Ringing from $host · Tap Stop to silence")
            .setCategory(Notification.CATEGORY_ALARM)
            .setOngoing(true)
            .setContentIntent(fullScreenPi)
            .setFullScreenIntent(fullScreenPi, true)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_pause,
                    "Stop Alarm",
                    stopPi,
                ).build(),
            )
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun launchFullScreenRingerActivity(host: String) {
        try {
            val intent = Intent(this, PhoneRingerActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(EXTRA_FROM_HOST, host)
            }
            startActivity(intent)
        } catch (_: Throwable) {}
    }

    private fun startAlarmAudioAndVibration() {
        stopAlarmAudioAndVibration()

        // Boost STREAM_ALARM so alarm is clearly audible even if phone is in Silent/Vibrate mode
        try {
            val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            if (am != null) {
                val cur = am.getStreamVolume(AudioManager.STREAM_ALARM)
                val max = am.getStreamMaxVolume(AudioManager.STREAM_ALARM)
                originalAlarmVolume = cur
                val target = (max * 0.85f).toInt().coerceAtLeast(1)
                if (cur < target) {
                    am.setStreamVolume(AudioManager.STREAM_ALARM, target, 0)
                }
            }
        } catch (_: Throwable) {}

        try {
            val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
                ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)

            if (alarmUri != null) {
                val mp = MediaPlayer().apply {
                    setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_ALARM)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                            .build(),
                    )
                    setDataSource(applicationContext, alarmUri)
                    isLooping = true
                    prepare()
                    start()
                }
                mediaPlayer = mp
            }
        } catch (_: Throwable) {}

        try {
            val vib = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                (getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            }
            vibrator = vib
            val pattern = longArrayOf(0, 500, 300, 500, 600)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                vib?.vibrate(VibrationEffect.createWaveform(pattern, 0))
            } else {
                @Suppress("DEPRECATION")
                vib?.vibrate(pattern, 0)
            }
        } catch (_: Throwable) {}
    }

    private fun stopAlarmAudioAndVibration() {
        val mp = mediaPlayer
        mediaPlayer = null
        if (mp != null) {
            try { if (mp.isPlaying) mp.stop() } catch (_: Throwable) {}
            try { mp.release() } catch (_: Throwable) {}
        }

        val vib = vibrator
        vibrator = null
        try { vib?.cancel() } catch (_: Throwable) {}

        val origVol = originalAlarmVolume
        originalAlarmVolume = null
        if (origVol != null) {
            try {
                val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                am?.setStreamVolume(AudioManager.STREAM_ALARM, origVol, 0)
            } catch (_: Throwable) {}
        }
    }
}
