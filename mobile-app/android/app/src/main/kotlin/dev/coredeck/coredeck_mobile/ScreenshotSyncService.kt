package dev.coredeck.coredeck_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.provider.MediaStore
import android.widget.Toast

/**
 * Foreground Service watching MediaStore for newly taken Android screenshots
 * via ContentObserver and automatically pushing them to Windows Clipboard.
 */
class ScreenshotSyncService : Service() {
    companion object {
        private const val CHANNEL_ID = "qove_screenshot_sync"
        private const val NOTIF_ID = 5230
        private const val ACTION_STOP = "dev.coredeck.coredeck_mobile.STOP_SCREENSHOT_SYNC"

        @Volatile
        var isRunning: Boolean = false
            private set

        fun start(context: Context) {
            val intent = Intent(context, ScreenshotSyncService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, ScreenshotSyncService::class.java))
            } catch (_: Throwable) {}
        }
    }

    private var observerThread: HandlerThread? = null
    private var observerHandler: Handler? = null
    private var contentObserver: ContentObserver? = null
    private val processedIds = LinkedHashSet<Long>()
    private val processedLock = Any()

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        startForegroundNotification()
        registerMediaObserver()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            QovePcBridgeClient.setAutoSyncScreenshotEnabled(this, false)
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        val obs = contentObserver
        contentObserver = null
        if (obs != null) {
            try {
                contentResolver.unregisterContentObserver(obs)
            } catch (_: Throwable) {}
        }
        observerThread?.quitSafely()
        observerThread = null
        observerHandler = null
        super.onDestroy()
    }

    private fun startForegroundNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "Phone Screenshot Auto-Sync",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Automatically sends new phone screenshots to the PC clipboard."
            }
            nm?.createNotificationChannel(ch)
        }

        val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }

        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPi = PendingIntent.getActivity(this, NOTIF_ID, openIntent, piFlags)

        val stopIntent = Intent(this, ScreenshotSyncService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPi = PendingIntent.getService(this, NOTIF_ID + 1, stopIntent, piFlags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val notif = builder
            .setSmallIcon(applicationInfo.icon)
            .setContentTitle("Qove Auto-Sync Screenshot")
            .setContentText("Active · New screenshots auto-sync to PC clipboard")
            .setOngoing(true)
            .setContentIntent(openPi)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "Turn Off",
                    stopPi,
                ).build(),
            )
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun registerMediaObserver() {
        val thread = HandlerThread("Qove-ScreenshotObserver").apply { start() }
        val handler = Handler(thread.looper)
        observerThread = thread
        observerHandler = handler

        val observer = object : ContentObserver(handler) {
            override fun onChange(selfChange: Boolean, uri: Uri?) {
                super.onChange(selfChange, uri)
                if (!QovePcBridgeClient.isAutoSyncScreenshotEnabled(applicationContext)) return
                handler.postDelayed({ inspectLatestScreenshot(attempt = 0) }, 350)
            }
        }
        contentObserver = observer
        contentResolver.registerContentObserver(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            true,
            observer,
        )
    }

    private fun inspectLatestScreenshot(attempt: Int) {
        val projection = mutableListOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATE_ADDED,
            MediaStore.Images.Media.SIZE,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            projection.add(MediaStore.Images.Media.RELATIVE_PATH)
            projection.add(MediaStore.Images.Media.IS_PENDING)
        } else {
            @Suppress("DEPRECATION")
            projection.add(MediaStore.Images.Media.DATA)
        }

        val nowSec = System.currentTimeMillis() / 1000L
        val selection = "${MediaStore.Images.Media.DATE_ADDED} >= ?"
        val selectionArgs = arrayOf((nowSec - 20L).toString())
        val sortOrder = "${MediaStore.Images.Media.DATE_ADDED} DESC"

        try {
            contentResolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                projection.toTypedArray(),
                selection,
                selectionArgs,
                sortOrder,
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return

                val idIdx = cursor.getColumnIndexOrThrow(MediaStore.Images.Media._ID)
                val nameIdx = cursor.getColumnIndexOrThrow(MediaStore.Images.Media.DISPLAY_NAME)
                val sizeIdx = cursor.getColumnIndexOrThrow(MediaStore.Images.Media.SIZE)

                val id = cursor.getLong(idIdx)
                val name = cursor.getString(nameIdx) ?: ""
                val size = cursor.getLong(sizeIdx)

                val relPath = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val idx = cursor.getColumnIndex(MediaStore.Images.Media.RELATIVE_PATH)
                    if (idx >= 0) cursor.getString(idx) ?: "" else ""
                } else {
                    @Suppress("DEPRECATION")
                    val idx = cursor.getColumnIndex(MediaStore.Images.Media.DATA)
                    if (idx >= 0) cursor.getString(idx) ?: "" else ""
                }

                val isPending = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val idx = cursor.getColumnIndex(MediaStore.Images.Media.IS_PENDING)
                    idx >= 0 && cursor.getInt(idx) == 1
                } else {
                    false
                }

                val isScreenshot = relPath.contains("screenshot", ignoreCase = true) ||
                    name.startsWith("screenshot", ignoreCase = true) ||
                    name.contains("screenshot", ignoreCase = true)

                if (!isScreenshot) return

                if (isPending || size <= 0L) {
                    if (attempt < 4) {
                        observerHandler?.postDelayed({ inspectLatestScreenshot(attempt + 1) }, 450)
                    }
                    return
                }

                val shouldProcess = synchronized(processedLock) {
                    if (processedIds.contains(id)) {
                        false
                    } else {
                        processedIds.add(id)
                        if (processedIds.size > 60) {
                            processedIds.remove(processedIds.first())
                        }
                        true
                    }
                }
                if (!shouldProcess) return

                val contentUri = Uri.withAppendedPath(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    id.toString(),
                )
                val bytes = contentResolver.openInputStream(contentUri)?.use { it.readBytes() }
                if (bytes != null && bytes.isNotEmpty()) {
                    val (ok, _) = QovePcBridgeClient.pushImageToPc(
                        context = applicationContext,
                        rawBytes = bytes,
                        fileName = name.ifBlank { "Screenshot_HP.jpg" },
                        saveToDrop = false,
                    )
                    if (ok) {
                        Handler(Looper.getMainLooper()).post {
                            Toast.makeText(
                                applicationContext,
                                "Screenshot copied to PC clipboard.",
                                Toast.LENGTH_SHORT,
                            ).show()
                        }
                    }
                }
            }
        } catch (_: Throwable) {}
    }
}
