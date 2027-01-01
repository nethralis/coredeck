package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast

/**
 * Android Text Selection Action (`ACTION_PROCESS_TEXT`) — "→ Qove PC".
 * Highlight text in any app -> tap "→ Qove PC" -> pushes straight to Windows Clipboard.
 */
class ProcessTextToPcActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val selectedText = intent?.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString()?.trim()
            ?: intent?.getStringExtra(Intent.EXTRA_TEXT)?.trim()

        if (selectedText.isNullOrEmpty()) {
            Toast.makeText(this, "Tidak ada teks terpilih.", Toast.LENGTH_SHORT).show()
            finish()
            return
        }

        val appCtx = applicationContext
        Thread({
            val (ok, err) = QovePcBridgeClient.pushTextToPc(appCtx, selectedText)
            Handler(Looper.getMainLooper()).post {
                Toast.makeText(
                    appCtx,
                    if (ok) "Teks disalin ke Clipboard PC!" else "Gagal kirim ke PC: $err",
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }, "Qove-ProcessTextToPc").start()

        finish()
    }
}
