package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast

// Android Share Target (ACTION_SEND for image MIME types) — "Qove (Copy ke Clipboard PC)".
// Sends the shared image/screenshot straight to Windows Clipboard without hijacking the screen.
class ShareToPcClipboardActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val uri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent?.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent?.getParcelableExtra(Intent.EXTRA_STREAM)
        }

        if (uri == null) {
            Toast.makeText(this, "Tidak ada gambar yang dibagikan.", Toast.LENGTH_SHORT).show()
            finish()
            return
        }

        val appCtx = applicationContext
        Thread({
            try {
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                if (bytes == null || bytes.isEmpty()) {
                    postToast(appCtx, "Gagal membaca gambar.")
                    return@Thread
                }
                val (ok, err) = QovePcBridgeClient.pushImageToPc(appCtx, bytes)
                postToast(
                    appCtx,
                    if (ok) "Gambar disalin ke Clipboard PC! (Siap Ctrl+V)" else "Gagal kirim ke PC: $err",
                )
            } catch (_: Throwable) {
                postToast(appCtx, "Gagal mengirim gambar ke Clipboard PC.")
            }
        }, "Qove-ShareImageToPc").start()

        finish()
    }

    private fun postToast(context: android.content.Context, msg: String) {
        Handler(Looper.getMainLooper()).post {
            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
        }
    }
}
