package dev.coredeck.coredeck_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.Settings
import android.util.Base64
import androidx.core.content.FileProvider
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Shared native HTTP + HMAC-SHA256 bridge, FileProvider clipboard helper,
 * and sync preference store for background Android components
 * (Share target, ACTION_PROCESS_TEXT, Screenshot ContentObserver, OTP listener, Ring Phone).
 */
object QovePcBridgeClient {
    private const val PREFS_NAME = "qove_native_bridge_prefs"
    private const val KEY_BASE_URL = "active_base_url"
    private const val KEY_CLIENT_ID = "client_id"
    private const val KEY_CLIENT_SECRET = "client_secret"
    private const val KEY_AUTO_SYNC_SCREENSHOT = "auto_sync_screenshot_hp"
    private const val KEY_AUTO_COPY_OTP = "auto_copy_otp_pc"
    private const val KEY_SHIZUKU_BG_CLIP = "shizuku_bg_clipboard"
    private const val KEY_IMAGE_SYNC_PC_TO_HP = "image_sync_pc_to_hp"

    private const val CLIP_IMAGE_CHANNEL_ID = "qove_clipboard_image"
    private const val CLIP_IMAGE_NOTIF_ID = 5210
    private const val OTP_NOTIF_CHANNEL_ID = "qove_otp_sync"
    private const val OTP_NOTIF_ID = 5220

    private val secureRandom = SecureRandom()

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun saveBridgeConfig(context: Context, baseUrl: String?, clientId: String?, clientSecret: String?) {
        val editor = prefs(context).edit()
        if (baseUrl.isNullOrBlank() || clientId.isNullOrBlank() || clientSecret.isNullOrBlank()) {
            editor.remove(KEY_BASE_URL)
            editor.remove(KEY_CLIENT_ID)
            editor.remove(KEY_CLIENT_SECRET)
        } else {
            editor.putString(KEY_BASE_URL, baseUrl.trim().trimEnd('/'))
            editor.putString(KEY_CLIENT_ID, clientId.trim())
            editor.putString(KEY_CLIENT_SECRET, clientSecret.trim())
        }
        editor.apply()
    }

    fun isAutoSyncScreenshotEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_AUTO_SYNC_SCREENSHOT, false)

    fun setAutoSyncScreenshotEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_AUTO_SYNC_SCREENSHOT, enabled).apply()
    }

    fun isAutoCopyOtpEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_AUTO_COPY_OTP, false)

    fun setAutoCopyOtpEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_AUTO_COPY_OTP, enabled).apply()
    }

    fun isShizukuBgClipEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_SHIZUKU_BG_CLIP, false)

    fun setShizukuBgClipEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_SHIZUKU_BG_CLIP, enabled).apply()
    }

    fun isImageSyncPcToHpEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_IMAGE_SYNC_PC_TO_HP, true)

    fun setImageSyncPcToHpEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_IMAGE_SYNC_PC_TO_HP, enabled).apply()
    }

    fun isNotificationListenerEnabled(context: Context): Boolean {
        return try {
            val flat = Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners",
            ) ?: return false
            flat.contains("${context.packageName}/")
        } catch (_: Throwable) {
            false
        }
    }

    fun checkShizukuStatus(context: Context): Map<String, Any?> {
        return try {
            val pkg = "moe.shizuku.privileged.api"
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.packageManager.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                context.packageManager.getPackageInfo(pkg, 0)
            }
            mapOf(
                "installed" to true,
                "versionName" to (info.versionName ?: "installed"),
            )
        } catch (_: Throwable) {
            mapOf(
                "installed" to false,
                "versionName" to null,
            )
        }
    }

    fun pushTextToPc(context: Context, text: String): Pair<Boolean, String> {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return Pair(false, "Text is empty.")

        val p = prefs(context)
        val baseUrl = p.getString(KEY_BASE_URL, null)
        val clientId = p.getString(KEY_CLIENT_ID, null)
        val clientSecret = p.getString(KEY_CLIENT_SECRET, null)
        if (baseUrl.isNullOrBlank() || clientId.isNullOrBlank() || clientSecret.isNullOrBlank()) {
            return Pair(false, "PC not connected. Open Qove first.")
        }

        val payload = JSONObject().put("text", trimmed).toString().toByteArray(Charsets.UTF_8)
        return signedPost(
            baseUrl = baseUrl,
            pathAndQuery = "/api/v1/clipdrop/clipboard",
            clientId = clientId,
            clientSecretBase64 = clientSecret,
            bodyBytes = payload,
            contentType = "application/json",
            timeoutMs = 6000,
        )
    }

    fun pushImageToPc(
        context: Context,
        rawBytes: ByteArray,
        fileName: String? = null,
        saveToDrop: Boolean = false,
    ): Pair<Boolean, String> {
        if (rawBytes.isEmpty()) return Pair(false, "Image is empty.")

        val p = prefs(context)
        val baseUrl = p.getString(KEY_BASE_URL, null)
        val clientId = p.getString(KEY_CLIENT_ID, null)
        val clientSecret = p.getString(KEY_CLIENT_SECRET, null)
        if (baseUrl.isNullOrBlank() || clientId.isNullOrBlank() || clientSecret.isNullOrBlank()) {
            return Pair(false, "PC not connected. Open Qove first.")
        }

        // Keep payload snappy & safely under 20MB limit
        val finalBytes = if (rawBytes.size > 12 * 1024 * 1024) {
            compressImageBytes(rawBytes, maxDim = 2560, quality = 88) ?: rawBytes
        } else {
            rawBytes
        }

        val path = buildString {
            append("/api/v1/clipdrop/clipboard/image")
            if (saveToDrop) {
                append("?saveToDrop=true")
                if (!fileName.isNullOrBlank()) {
                    append("&filename=")
                    append(java.net.URLEncoder.encode(fileName, "UTF-8"))
                }
            }
        }

        return signedPost(
            baseUrl = baseUrl,
            pathAndQuery = path,
            clientId = clientId,
            clientSecretBase64 = clientSecret,
            bodyBytes = finalBytes,
            contentType = "application/octet-stream",
            timeoutMs = 15000,
        )
    }

    private fun compressImageBytes(raw: ByteArray, maxDim: Int, quality: Int): ByteArray? {
        return try {
            val bmp = BitmapFactory.decodeByteArray(raw, 0, raw.size) ?: return null
            val scale = minOf(1.0f, maxDim.toFloat() / maxOf(bmp.width, bmp.height).toFloat())
            val outBmp = if (scale < 0.99f) {
                Bitmap.createScaledBitmap(
                    bmp,
                    (bmp.width * scale).toInt().coerceAtLeast(1),
                    (bmp.height * scale).toInt().coerceAtLeast(1),
                    true,
                ).also { bmp.recycle() }
            } else {
                bmp
            }
            val baos = ByteArrayOutputStream()
            outBmp.compress(Bitmap.CompressFormat.JPEG, quality, baos)
            outBmp.recycle()
            baos.toByteArray()
        } catch (_: Throwable) {
            null
        }
    }

    private fun signedPost(
        baseUrl: String,
        pathAndQuery: String,
        clientId: String,
        clientSecretBase64: String,
        bodyBytes: ByteArray,
        contentType: String,
        timeoutMs: Int,
    ): Pair<Boolean, String> {
        var conn: HttpURLConnection? = null
        return try {
            val ts = System.currentTimeMillis() / 1000L
            val nonce = generateNonceHex()
            val bodyHash = sha256Hex(bodyBytes)
            val canonical = "POST\n$pathAndQuery\n$ts\n$nonce\n$bodyHash"
            val secretBytes = Base64.decode(clientSecretBase64, Base64.DEFAULT)
            val sig = hmacSha256Hex(secretBytes, canonical.toByteArray(Charsets.UTF_8))

            val url = URL("$baseUrl$pathAndQuery")
            conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 4500
                readTimeout = timeoutMs
                doOutput = true
                setRequestProperty("Content-Type", contentType)
                setRequestProperty("X-CoreDeck-Client", clientId)
                setRequestProperty("X-CoreDeck-Timestamp", ts.toString())
                setRequestProperty("X-CoreDeck-Nonce", nonce)
                setRequestProperty("X-CoreDeck-Signature", sig)
                setFixedLengthStreamingMode(bodyBytes.size)
            }
            conn.outputStream.use { it.write(bodyBytes) }
            val code = conn.responseCode
            if (code in 200..299) {
                Pair(true, "OK")
            } else {
                Pair(false, "PC rejected request (HTTP $code).")
            }
        } catch (t: Throwable) {
            Pair(false, "PC is offline or unreachable.")
        } finally {
            try { conn?.disconnect() } catch (_: Throwable) {}
        }
    }

    private fun generateNonceHex(): String {
        val bytes = ByteArray(16)
        secureRandom.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        val digest = md.digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun hmacSha256Hex(secret: ByteArray, data: ByteArray): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        val digest = mac.doFinal(data)
        return digest.joinToString("") { "%02x".format(it) }
    }

    fun writeClipboardCacheFile(context: Context, bytes: ByteArray, fileName: String): File {
        val dir = File(context.cacheDir, "clipboard_images")
        if (!dir.exists()) dir.mkdirs()
        // Prune old cached clipboard images (keep latest 10)
        dir.listFiles()?.sortedByDescending { it.lastModified() }?.drop(10)?.forEach {
            try { it.delete() } catch (_: Throwable) {}
        }
        val safeName = fileName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
            .ifBlank { "qove_clip_${System.currentTimeMillis()}.jpg" }
        val file = File(dir, safeName)
        FileOutputStream(file).use { it.write(bytes) }
        return file
    }

    fun copyImageFileToAndroidClipboard(context: Context, file: File): Boolean {
        return try {
            val authority = "${context.packageName}.fileprovider"
            val uri = FileProvider.getUriForFile(context, authority, file)
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                ?: return false
            val clip = ClipData.newUri(context.contentResolver, "Qove Image", uri)
            cm.setPrimaryClip(clip)
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun copyImageBytesToAndroidClipboard(context: Context, bytes: ByteArray, fileName: String): Boolean {
        return try {
            val file = writeClipboardCacheFile(context, bytes, fileName)
            copyImageFileToAndroidClipboard(context, file)
        } catch (_: Throwable) {
            false
        }
    }

    fun saveImageBytesToGallery(context: Context, bytes: ByteArray, fileName: String): String {
        val cleanName = if (fileName.endsWith(".jpg", ignoreCase = true) ||
            fileName.endsWith(".jpeg", ignoreCase = true) ||
            fileName.endsWith(".png", ignoreCase = true)
        ) fileName else "$fileName.jpg"
        val mime = if (cleanName.endsWith(".png", ignoreCase = true)) "image/png" else "image/jpeg"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, cleanName)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/CoreDeck")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = context.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert returned null")

            context.contentResolver.openOutputStream(uri)?.use { out ->
                out.write(bytes)
                out.flush()
            } ?: throw IllegalStateException("Could not open MediaStore OutputStream")

            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            context.contentResolver.update(uri, values, null, null)
            return "Pictures/CoreDeck/$cleanName"
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "CoreDeck",
            )
            if (!dir.exists()) dir.mkdirs()
            val outFile = File(dir, cleanName)
            FileOutputStream(outFile).use { it.write(bytes) }
            return outFile.absolutePath
        }
    }

    fun showClipboardImageNotification(context: Context, bytes: ByteArray, fileName: String): Boolean {
        return try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    CLIP_IMAGE_CHANNEL_ID,
                    "Qove Clipboard Images",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "Notifications when images or screenshots are copied from PC."
                }
                nm.createNotificationChannel(ch)
            }

            val cachedFile = writeClipboardCacheFile(context, bytes, fileName)
            val previewBmp = decodeNotificationPreview(bytes)

            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }

            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val openPi = PendingIntent.getActivity(context, CLIP_IMAGE_NOTIF_ID, openIntent, piFlags)

            val copyIntent = Intent(context, ClipboardActionReceiver::class.java).apply {
                action = ClipboardActionReceiver.ACTION_COPY_IMAGE
                putExtra(ClipboardActionReceiver.EXTRA_FILE_PATH, cachedFile.absolutePath)
                putExtra(ClipboardActionReceiver.EXTRA_NOTIF_ID, CLIP_IMAGE_NOTIF_ID)
            }
            val copyPi = PendingIntent.getBroadcast(context, CLIP_IMAGE_NOTIF_ID + 1, copyIntent, piFlags)

            val saveIntent = Intent(context, ClipboardActionReceiver::class.java).apply {
                action = ClipboardActionReceiver.ACTION_SAVE_IMAGE
                putExtra(ClipboardActionReceiver.EXTRA_FILE_PATH, cachedFile.absolutePath)
                putExtra(ClipboardActionReceiver.EXTRA_FILE_NAME, fileName)
                putExtra(ClipboardActionReceiver.EXTRA_NOTIF_ID, CLIP_IMAGE_NOTIF_ID)
            }
            val savePi = PendingIntent.getBroadcast(context, CLIP_IMAGE_NOTIF_ID + 2, saveIntent, piFlags)

            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CLIP_IMAGE_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }

            builder
                .setSmallIcon(context.applicationInfo.icon)
                .setContentTitle("Image from PC Ready")
                .setContentText(fileName)
                .setAutoCancel(true)
                .setContentIntent(openPi)
                .addAction(
                    Notification.Action.Builder(
                        android.R.drawable.ic_menu_set_as,
                        "Copy to Phone Clipboard",
                        copyPi,
                    ).build(),
                )
                .addAction(
                    Notification.Action.Builder(
                        android.R.drawable.ic_menu_save,
                        "Save",
                        savePi,
                    ).build(),
                )

            if (previewBmp != null) {
                builder.setLargeIcon(previewBmp)
                builder.setStyle(
                    Notification.BigPictureStyle()
                        .bigPicture(previewBmp)
                        .setSummaryText("Tap Copy to Phone Clipboard to paste immediately"),
                )
            }

            nm.notify(CLIP_IMAGE_NOTIF_ID, builder.build())
            true
        } catch (_: Throwable) {
            false
        }
    }

    fun showOtpSyncedNotification(context: Context, otp: String) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    OTP_NOTIF_CHANNEL_ID,
                    "Qove Auto-Copy OTP",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    description = "Confirmation when an OTP code is automatically copied to PC."
                }
                nm.createNotificationChannel(ch)
            }
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, OTP_NOTIF_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            nm.notify(
                OTP_NOTIF_ID,
                builder
                    .setSmallIcon(context.applicationInfo.icon)
                    .setContentTitle("OTP Copied to PC")
                    .setContentText("Code $otp is ready to paste (Ctrl+V) on your PC.")
                    .setAutoCancel(true)
                    .build(),
            )
        } catch (_: Throwable) {}
    }

    private fun decodeNotificationPreview(bytes: ByteArray): Bitmap? {
        return try {
            val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
            var sample = 1
            while (opts.outWidth / sample > 1024 || opts.outHeight / sample > 1024) {
                sample *= 2
            }
            val decOpts = BitmapFactory.Options().apply { inSampleSize = sample }
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decOpts)
        } catch (_: Throwable) {
            null
        }
    }
}
