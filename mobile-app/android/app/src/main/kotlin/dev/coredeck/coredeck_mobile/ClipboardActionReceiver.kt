package dev.coredeck.coredeck_mobile

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.widget.Toast
import java.io.File

class ClipboardActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_COPY_IMAGE = "dev.coredeck.coredeck_mobile.ACTION_COPY_IMAGE"
        const val ACTION_SAVE_IMAGE = "dev.coredeck.coredeck_mobile.ACTION_SAVE_IMAGE"
        const val ACTION_STOP_RING = "dev.coredeck.coredeck_mobile.ACTION_STOP_RING"
        const val EXTRA_FILE_PATH = "file_path"
        const val EXTRA_FILE_NAME = "file_name"
        const val EXTRA_NOTIF_ID = "notif_id"
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        when (action) {
            ACTION_COPY_IMAGE -> {
                val path = intent.getStringExtra(EXTRA_FILE_PATH) ?: return
                val file = File(path)
                if (!file.exists()) {
                    Toast.makeText(context, "Image file is no longer available.", Toast.LENGTH_SHORT).show()
                    return
                }
                val ok = QovePcBridgeClient.copyImageFileToAndroidClipboard(context, file)
                Toast.makeText(
                    context,
                    if (ok) "Image copied to phone clipboard." else "Failed to copy image to clipboard.",
                    Toast.LENGTH_SHORT,
                ).show()
            }

            ACTION_SAVE_IMAGE -> {
                val path = intent.getStringExtra(EXTRA_FILE_PATH) ?: return
                val fileName = intent.getStringExtra(EXTRA_FILE_NAME) ?: "Qove_Clip_${System.currentTimeMillis()}.jpg"
                val file = File(path)
                if (!file.exists()) {
                    Toast.makeText(context, "Image file is no longer available.", Toast.LENGTH_SHORT).show()
                    return
                }
                try {
                    val saved = QovePcBridgeClient.saveImageBytesToGallery(context, file.readBytes(), fileName)
                    Toast.makeText(context, "Saved to gallery ($saved).", Toast.LENGTH_SHORT).show()
                    val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, -1)
                    if (notifId > 0) {
                        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                        nm?.cancel(notifId)
                    }
                } catch (_: Throwable) {
                    Toast.makeText(context, "Failed to save image to gallery.", Toast.LENGTH_SHORT).show()
                }
            }

            ACTION_STOP_RING -> {
                PhoneRingerService.stop(context)
            }
        }
    }
}
