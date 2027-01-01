package dev.coredeck.coredeck_mobile

import android.app.Notification
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * Listens for incoming SMS/chat notifications when opt-in Auto-Copy OTP is enabled,
 * extracts 4-8 digit OTP codes using strict keyword/context matching to avoid false positives,
 * and pushes them straight to Windows Clipboard.
 */
class QoveNotificationListenerService : NotificationListenerService() {
    companion object {
        private val OTP_KEYWORD_REGEX = Regex(
            """\b(otp|kode|code|verifikasi|verification|passcode|pin|auth|login|masuk|rahasia|jangan\s+bagikan|do\s+not\s+share|berlaku|valid\s+for|security\s+code|one[- ]?time|2fa|mfa|token|konfirmasi|confirm)\b""",
            RegexOption.IGNORE_CASE,
        )

        // Matches 4-8 digit codes (optionally split once with a hyphen like 123-456)
        private val CANDIDATE_CODE_REGEX = Regex("""(?<![\d.,:/+#-])(\d{3}-\d{3}|\d{4,8})(?![\d.,:/])""")
        private val CURRENCY_PREFIX_REGEX = Regex("""(rp\.?|idr|usd|\$|€|£)\s*$""", RegexOption.IGNORE_CASE)
        private val ORDER_PREFIX_REGEX = Regex("""(order|pesanan|invoice|trx|id|no\.?|#)\s*$""", RegexOption.IGNORE_CASE)
        private val PHONE_PREFIX_REGEX = Regex("""(\+62|08|628)\d*$""")

        @Volatile
        private var lastOtpCode: String = ""
        @Volatile
        private var lastOtpAtMs: Long = 0L

        fun extractOtp(text: String): String? {
            if (text.isBlank()) return null
            if (!OTP_KEYWORD_REGEX.containsMatchIn(text)) return null

            val matches = CANDIDATE_CODE_REGEX.findAll(text).toList()
            if (matches.isEmpty()) return null

            for (m in matches) {
                val raw = m.groupValues[1]
                val digits = raw.replace("-", "")
                if (digits.length !in 4..8) continue

                // Exclude calendar years 1990..2099
                val asInt = digits.toIntOrNull()
                if (digits.length == 4 && asInt != null && asInt in 1990..2099) continue

                // Check prefix context (up to 16 chars before match)
                val prefixStart = (m.range.first - 16).coerceAtLeast(0)
                val prefix = text.substring(prefixStart, m.range.first)
                if (CURRENCY_PREFIX_REGEX.containsMatchIn(prefix)) continue
                if (ORDER_PREFIX_REGEX.containsMatchIn(prefix)) continue
                if (PHONE_PREFIX_REGEX.containsMatchIn(prefix)) continue

                return digits
            }
            return null
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        if (!QovePcBridgeClient.isAutoCopyOtpEnabled(applicationContext)) return
        if (sbn.packageName == packageName) return
        if (sbn.isOngoing) return

        val extras = sbn.notification?.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString().orEmpty()
        val subText = extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString().orEmpty()

        val combined = listOf(title, bigText.ifBlank { text }, subText)
            .filter { it.isNotBlank() }
            .joinToString("\n")

        val otp = extractOtp(combined) ?: return
        val now = System.currentTimeMillis()
        if (otp == lastOtpCode && (now - lastOtpAtMs) < 30_000L) {
            return
        }
        lastOtpCode = otp
        lastOtpAtMs = now

        val appCtx = applicationContext
        Thread({
            val (ok, _) = QovePcBridgeClient.pushTextToPc(appCtx, otp)
            if (ok) {
                QovePcBridgeClient.showOtpSyncedNotification(appCtx, otp)
            }
        }, "Qove-PushOtpToPc").start()
    }
}
