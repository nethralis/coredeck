package dev.coredeck.coredeck_mobile

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.hardware.input.InputManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.media.PlaybackParams
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.MediaStore
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.Surface
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BasicMessageChannel
import io.flutter.plugin.common.BinaryCodec
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.io.FileOutputStream
import java.lang.ref.WeakReference
import java.nio.ByteBuffer

class MainActivity : FlutterActivity() {
    companion object {
        private const val MEDIA_CHANNEL = "dev.coredeck/native_media"
        private const val H264_FRAME_CHANNEL = "dev.coredeck/h264_frame"
        private const val AUDIO_PCM_CHANNEL = "dev.coredeck/audio_pcm"
        private const val NARA_AUDIO_PCM_CHANNEL = "dev.coredeck/nara_audio_pcm"
        private const val MIC_PCM_CHANNEL = "dev.coredeck/mic_pcm"
        private const val REQ_RECORD_AUDIO = 4401
        private const val REQ_POST_NOTIFICATIONS = 4402
        private const val REQ_MEDIA_IMAGES = 4403
        private const val WATCH_DONE_CHANNEL_ID = "coredeck_watch_done"

        private val mainUiHandler = Handler(Looper.getMainLooper())

        @Volatile
        private var activeMediaChannelRef: WeakReference<MethodChannel>? = null

        fun requestVideoOriginalDownload(
            url: String,
            filePath: String,
            title: String,
        ): Boolean {
            val ch = activeMediaChannelRef?.get() ?: return false
            mainUiHandler.post {
                try {
                    ch.invokeMethod(
                        "videoPlayerDownloadOriginal",
                        mapOf(
                            "url" to url,
                            "filePath" to filePath,
                            "title" to title,
                        ),
                    )
                } catch (_: Throwable) {}
            }
            return true
        }

        fun requestOpenDownloadsTab(): Boolean {
            val ch = activeMediaChannelRef?.get() ?: return false
            mainUiHandler.post {
                try {
                    ch.invokeMethod("openDownloadsTab", null)
                } catch (_: Throwable) {}
            }
            return true
        }
    }

    @Volatile
    private var activeDecoder: H264SurfaceDecoder? = null
    @Volatile
    private var nativeDisplayWs: NativeDisplayWsClient? = null
    private val nativePreDecoderLock = Any()
    private val nativePreDecoderFrames = ArrayDeque<ByteArray>(6)
    @Volatile
    private var nativeFirstFrameNotified: Boolean = false
    private val musicAudioPlayer = PcmAudioPlayer(useTransientAudioFocus = false)
    private val naraAudioPlayer = PcmAudioPlayer(useTransientAudioFocus = true)
    @Volatile
    private var ttsFocusRequest: AudioFocusRequest? = null
    private val ttsFocusListener = AudioManager.OnAudioFocusChangeListener { }
    @Volatile
    private var phoneMicStreamer: PhoneMicStreamer? = null
    @Volatile
    private var offlineWakeWord: OfflineWakeWordDetector? = null
    private var micPcmChannel: BasicMessageChannel<ByteBuffer>? = null
    @Volatile
    private var ttsMediaPlayer: MediaPlayer? = null
    @Volatile
    private var waMediaRecorder: MediaRecorder? = null
    @Volatile
    private var waPttFile: File? = null
    @Volatile
    private var waPttMimeType: String = "audio/ogg; codecs=opus"
    @Volatile
    private var waPttStartMs: Long = 0L
    @Volatile
    private var waMediaPlayer: MediaPlayer? = null
    @Volatile
    private var waVnFile: File? = null
    @Volatile
    private var pendingSharedText: String? = null
    @Volatile
    private var wifiLowLatencyLock: WifiManager.WifiLock? = null
    private var mediaChannel: MethodChannel? = null
    private var inputManager: InputManager? = null
    private var gamepadRumbleBridge: GamepadRumbleBridge? = null
    private var gamepadInputHandler: GamepadInputHandler? = null
    private var gyroAimController: GyroAimController? = null

    private val inputDeviceListener = object : InputManager.InputDeviceListener {
        override fun onInputDeviceAdded(deviceId: Int) {}
        override fun onInputDeviceChanged(deviceId: Int) {}
        override fun onInputDeviceRemoved(deviceId: Int) {
            gamepadInputHandler?.onDeviceRemoved(deviceId)
            gamepadRumbleBridge?.stop()
        }
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        naraAudioPlayer.attachAudioManager(getSystemService(Context.AUDIO_SERVICE) as? AudioManager)

        val gyro = GyroAimController(
            context = this,
            displayRotationProvider = { readDisplayRotation() },
            onGyroDelta = { dx, dy ->
                nativeDisplayWs?.sendGyroDelta(dx, dy)
            },
        )
        gyroAimController = gyro

        val gpHandler = GamepadInputHandler(
            onPacketReady = { packet ->
                nativeDisplayWs?.sendGamepadState(packet)
            },
            onLeftTriggerHeldChanged = { held ->
                gyro.setLeftTriggerHeld(held)
            },
        )
        gamepadInputHandler = gpHandler

        gamepadRumbleBridge = GamepadRumbleBridge(
            context = this,
            activeDeviceIdProvider = { gpHandler.getActiveDeviceId() },
        )

        inputManager = (getSystemService(Context.INPUT_SERVICE) as? InputManager)?.also { im ->
            try {
                im.registerInputDeviceListener(inputDeviceListener, null)
            } catch (_: Throwable) {}
        }

        captureSharedTextIntent(intent)
    }

    private fun readDisplayRotation(): Int {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display?.rotation ?: Surface.ROTATION_90
            } else {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay?.rotation ?: Surface.ROTATION_90
            }
        } catch (_: Throwable) {
            Surface.ROTATION_90
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val gp = gamepadInputHandler
        if (gp != null && gp.handleKeyEvent(event)) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        val gp = gamepadInputHandler
        if (gp != null && gp.handleGenericMotionEvent(event)) {
            return true
        }
        return super.dispatchGenericMotionEvent(event)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureSharedTextIntent(intent)
    }

    private fun captureSharedTextIntent(intent: Intent?) {
        if (intent == null) return
        if (intent.action == Intent.ACTION_SEND && intent.type?.startsWith("text/") == true) {
            val shared = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
            if (!shared.isNullOrEmpty()) {
                pendingSharedText = shared
                val ch = mediaChannel
                if (ch != null) {
                    runOnUiThread {
                        ch.invokeMethod("sharedTextReceived", shared)
                    }
                }
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val channel = MethodChannel(messenger, MEDIA_CHANNEL)
        mediaChannel = channel
        activeMediaChannelRef = WeakReference(channel)
        micPcmChannel = BasicMessageChannel(messenger, MIC_PCM_CHANNEL, BinaryCodec.INSTANCE)

        // Zero-copy raw binary channel on a background TaskQueue: H.264 frames bypass the Android Main UI thread!
        val bgTaskQueue = messenger.makeBackgroundTaskQueue()
        val h264FrameChannel = BasicMessageChannel(
            messenger,
            H264_FRAME_CHANNEL,
            BinaryCodec.INSTANCE,
            bgTaskQueue,
        )
        h264FrameChannel.setMessageHandler { message, reply ->
            val decoder = activeDecoder
            if (message != null && decoder != null) {
                val len = message.remaining()
                if (len > 0) {
                    val bytes = ByteArray(len)
                    message.get(bytes)
                    decoder.recordRxBytes(len)
                    decoder.enqueueFrame(bytes)
                }
            }
            reply.reply(null)
        }

        // Zero-copy raw PCM16 binary channel for 48kHz stereo Laptop -> HP audio routing
        val audioTaskQueue = messenger.makeBackgroundTaskQueue()
        val audioPcmChannel = BasicMessageChannel(
            messenger,
            AUDIO_PCM_CHANNEL,
            BinaryCodec.INSTANCE,
            audioTaskQueue,
        )
        audioPcmChannel.setMessageHandler { message, reply ->
            if (message != null) {
                val len = message.remaining()
                if (len > 0) {
                    val bytes = ByteArray(len)
                    message.get(bytes)
                    musicAudioPlayer.enqueuePcm(bytes)
                }
            }
            reply.reply(null)
        }

        // Dedicated isolated PCM16 binary channel for 24kHz mono Nara Live voice (ZERO conflict with laptop audio!)
        val naraAudioTaskQueue = messenger.makeBackgroundTaskQueue()
        val naraAudioPcmChannel = BasicMessageChannel(
            messenger,
            NARA_AUDIO_PCM_CHANNEL,
            BinaryCodec.INSTANCE,
            naraAudioTaskQueue,
        )
        naraAudioPcmChannel.setMessageHandler { message, reply ->
            if (message != null) {
                val len = message.remaining()
                if (len > 0) {
                    val bytes = ByteArray(len)
                    message.get(bytes)
                    naraAudioPlayer.enqueuePcm(bytes)
                }
            }
            reply.reply(null)
        }

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "h264Create" -> {
                    val width = (call.argument<Int>("width") ?: 1280).coerceIn(320, 3840)
                    val height = (call.argument<Int>("height") ?: 720).coerceIn(240, 2160)
                    val targetFps = (call.argument<Int>("fps") ?: 60).coerceIn(15, 120)

                    activeDecoder?.dispose()
                    activeDecoder = null

                    val producer = flutterEngine.renderer.createSurfaceProducer(
                        TextureRegistry.SurfaceLifecycle.manual,
                    )
                    val decoder = H264SurfaceDecoder(
                        surfaceProducer = producer,
                        width = width,
                        height = height,
                        initialTargetFps = targetFps,
                        onError = {
                            runOnUiThread {
                                channel.invokeMethod("h264Error", "decode_failed")
                            }
                        },
                        onStats = { stats ->
                            runOnUiThread {
                                channel.invokeMethod("h264Stats", stats)
                            }
                        },
                        onRequestIdr = {
                            runOnUiThread {
                                channel.invokeMethod("h264RequestIdr", null)
                            }
                        },
                    )
                    if (decoder.start()) {
                        activeDecoder = decoder
                        // Drain any pre-buffered native WS H.264 frames directly into MediaCodec
                        val buffered = synchronized(nativePreDecoderLock) {
                            val list = ArrayList(nativePreDecoderFrames)
                            nativePreDecoderFrames.clear()
                            list
                        }
                        for (frame in buffered) {
                            decoder.recordRxBytes(frame.size)
                            decoder.enqueueFrame(frame)
                        }
                        result.success(decoder.textureId)
                    } else {
                        result.error("CODEC_INIT_FAILED", "MediaCodec H.264 init failed", null)
                    }
                }

                "displayStreamStart" -> {
                    val url = call.argument<String>("url")?.trim() ?: ""
                    @Suppress("UNCHECKED_CAST")
                    val rawHeaders = call.argument<Map<String, Any?>>("headers") ?: emptyMap()
                    if (url.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    val headerMap = HashMap<String, String>(rawHeaders.size)
                    for ((k, v) in rawHeaders) {
                        if (v != null) headerMap[k] = v.toString()
                    }
                    nativeDisplayWs?.stop(notify = false)
                    nativeDisplayWs = null
                    synchronized(nativePreDecoderLock) {
                        nativePreDecoderFrames.clear()
                    }
                    nativeFirstFrameNotified = false

                    val client = NativeDisplayWsClient(
                        wsUrl = url,
                        headers = headerMap,
                        onH264Frame = { bytes ->
                            val dec = activeDecoder
                            if (dec != null) {
                                dec.recordRxBytes(bytes.size)
                                dec.enqueueFrame(bytes)
                                if (!nativeFirstFrameNotified) {
                                    nativeFirstFrameNotified = true
                                    runOnUiThread {
                                        channel.invokeMethod("displayStreamFirstFrame", null)
                                    }
                                }
                            } else {
                                synchronized(nativePreDecoderLock) {
                                    if (nativePreDecoderFrames.size >= 4) {
                                        nativePreDecoderFrames.removeFirst()
                                    }
                                    nativePreDecoderFrames.addLast(bytes)
                                }
                            }
                        },
                        onJpegFrame = { bytes ->
                            runOnUiThread {
                                channel.invokeMethod("displayStreamJpeg", bytes)
                            }
                        },
                        onTextFrame = { text ->
                            runOnUiThread {
                                channel.invokeMethod("displayStreamText", text)
                            }
                        },
                        onClosed = { reason ->
                            gamepadRumbleBridge?.stop()
                            gyroAimController?.setLeftTriggerHeld(false)
                            runOnUiThread {
                                channel.invokeMethod("displayStreamClosed", reason)
                            }
                        },
                        onRumble = { large, small, flags ->
                            gamepadRumbleBridge?.handleRumblePacket(large, small, flags)
                        },
                    )
                    Thread({
                        val ok = client.connect()
                        if (ok) {
                            nativeDisplayWs = client
                        }
                        runOnUiThread {
                            result.success(ok)
                        }
                    }, "CoreDeck-NativeWsConnect").start()
                }

                "displayStreamSendText" -> {
                    val text = call.argument<String>("text") ?: ""
                    val wsClient = nativeDisplayWs
                    val ok = wsClient != null && text.isNotEmpty() && wsClient.sendText(text)
                    result.success(ok)
                }

                "displayStreamSendGamepad" -> {
                    val packet = call.argument<ByteArray>("packet")
                    val wsClient = nativeDisplayWs
                    val ok = wsClient != null && packet != null && packet.size == 13 && wsClient.sendGamepadState(packet)
                    result.success(ok)
                }

                "displayStreamSendBinary" -> {
                    val packet = call.argument<ByteArray>("packet")
                    val wsClient = nativeDisplayWs
                    val ok = wsClient != null && packet != null && packet.isNotEmpty() && wsClient.sendRawBinary(packet)
                    result.success(ok)
                }

                "hasPhysicalGamepad" -> {
                    result.success(hasConnectedPhysicalGamepad())
                }

                "h264SetTargetFps" -> {
                    val fps = (call.argument<Int>("fps") ?: 60).coerceIn(15, 120)
                    activeDecoder?.updateTargetFps(fps)
                    result.success(true)
                }

                "displayStreamStop" -> {
                    gamepadRumbleBridge?.stop()
                    gyroAimController?.setLeftTriggerHeld(false)
                    nativeDisplayWs?.stop(notify = false)
                    nativeDisplayWs = null
                    synchronized(nativePreDecoderLock) {
                        nativePreDecoderFrames.clear()
                    }
                    nativeFirstFrameNotified = false
                    result.success(true)
                }

                "setGamepadCaptureEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    gamepadInputHandler?.setCaptureEnabled(enabled)
                    gyroAimController?.setCaptureActive(enabled)
                    if (!enabled) {
                        gamepadRumbleBridge?.stop()
                    }
                    result.success(true)
                }

                "setRumbleEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") != false
                    gamepadRumbleBridge?.setEnabled(enabled)
                    result.success(true)
                }

                "setGyroAimConfig" -> {
                    val mode = call.argument<String>("mode") ?: "off"
                    val sensitivity = (call.argument<Double>("sensitivity") ?: 1.0).toFloat()
                    val invertX = call.argument<Boolean>("invertX") == true
                    val invertY = call.argument<Boolean>("invertY") == true
                    val deadzone = (call.argument<Double>("deadzone") ?: 0.02).toFloat()
                    gyroAimController?.setConfig(mode, sensitivity, invertX, invertY, deadzone)
                    result.success(true)
                }

                "isOpusAudioSupported" -> {
                    result.success(OpusAudioDecoder.isSupported())
                }

                "h264Decode" -> {
                    // Legacy MethodChannel fallback path
                    val bytes = call.argument<ByteArray>("bytes")
                    val decoder = activeDecoder
                    if (bytes == null || decoder == null) {
                        result.success(false)
                    } else {
                        decoder.enqueueFrame(bytes)
                        result.success(true)
                    }
                }

                "h264Dispose" -> {
                    activeDecoder?.dispose()
                    activeDecoder = null
                    result.success(true)
                }

                "setWifiLowLatencyLock" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    val ok = setWifiLowLatencyLockEnabled(enabled)
                    result.success(ok)
                }

                "setKeepScreenOn" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    runOnUiThread {
                        if (enabled) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(true)
                    }
                }

                "getThermalStatus" -> {
                    result.success(readThermalStatusLabel())
                }

                "saveToGallery" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName") ?: "CoreDeck_${System.currentTimeMillis()}.jpg"
                    if (bytes == null || bytes.isEmpty()) {
                        result.error("EMPTY_BYTES", "Image bytes empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val savedPath = saveJpegToGallery(bytes, fileName)
                        result.success(savedPath)
                    } catch (e: Exception) {
                        result.error("SAVE_FAILED", e.message ?: "Failed saving image", null)
                    }
                }

                "openUrl" -> {
                    val url = call.argument<String>("url")?.trim() ?: ""
                    val lower = url.lowercase()
                    if (!lower.startsWith("http://") && !lower.startsWith("https://")) {
                        result.error("INVALID_URL", "Only http/https URLs are supported", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_URL_FAILED", e.message ?: "Failed to open link", null)
                    }
                }

                "launchApp" -> {
                    val packageName = call.argument<String>("packageName")?.trim() ?: ""
                    if (packageName.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
                        if (launchIntent != null) {
                            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(launchIntent)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }

                "setScreenOrientation" -> {
                    val mode = call.argument<String>("mode")?.trim()?.lowercase() ?: "unspecified"
                    runOnUiThread {
                        requestedOrientation = when (mode) {
                            "sensor_landscape" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                            "portrait" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                            else -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                        }
                        result.success(true)
                    }
                }

                "audioStart" -> {
                    val sampleRate = call.argument<Int>("sampleRate") ?: 48000
                    val channels = call.argument<Int>("channels") ?: 2
                    val encoding = call.argument<String>("encoding") ?: "pcm16"
                    val transport = call.argument<String>("transport") ?: "lan"
                    val ok = musicAudioPlayer.start(
                        sampleRate = sampleRate,
                        channels = channels,
                        speechMode = false,
                        encoding = encoding,
                        transport = transport,
                    )
                    result.success(ok)
                }

                "audioStop" -> {
                    musicAudioPlayer.stop()
                    result.success(true)
                }

                "audioFlush" -> {
                    musicAudioPlayer.flush()
                    result.success(true)
                }

                "audioSetDuck" -> {
                    val gain = (call.argument<Double>("gain") ?: 1.0).toFloat().coerceIn(0.0f, 1.0f)
                    val rampMs = (call.argument<Int>("rampMs") ?: 120).coerceIn(0, 600)
                    musicAudioPlayer.setVolume(gain, rampMs)
                    result.success(true)
                }

                "naraAudioStart" -> {
                    val sampleRate = call.argument<Int>("sampleRate") ?: 24000
                    val channels = call.argument<Int>("channels") ?: 1
                    naraAudioPlayer.attachAudioManager(
                        getSystemService(Context.AUDIO_SERVICE) as? AudioManager,
                    )
                    val ok = naraAudioPlayer.start(sampleRate, channels, speechMode = true)
                    result.success(ok)
                }

                "naraAudioStop" -> {
                    naraAudioPlayer.stop()
                    result.success(true)
                }

                "naraAudioFlush" -> {
                    naraAudioPlayer.flush()
                    result.success(true)
                }

                "playTtsAudio" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    try {
                        stopTtsMediaPlayer()
                        requestTtsTransientFocus()
                        val tmpFile = File(cacheDir, "nara_neural_tts.mp3")
                        FileOutputStream(tmpFile).use { it.write(bytes) }

                        val mp = MediaPlayer().apply {
                            setAudioAttributes(
                                AudioAttributes.Builder()
                                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                                    .build()
                            )
                            setDataSource(tmpFile.absolutePath)
                            setOnCompletionListener { player ->
                                try { player.release() } catch (_: Exception) {}
                                if (ttsMediaPlayer === player) {
                                    ttsMediaPlayer = null
                                    abandonTtsTransientFocus()
                                }
                                runOnUiThread {
                                    channel.invokeMethod("naraTtsDone", true)
                                }
                            }
                            setOnErrorListener { player, _, _ ->
                                try { player.release() } catch (_: Exception) {}
                                if (ttsMediaPlayer === player) {
                                    ttsMediaPlayer = null
                                    abandonTtsTransientFocus()
                                }
                                runOnUiThread {
                                    channel.invokeMethod("naraTtsDone", false)
                                }
                                true
                            }
                            prepare()
                            start()
                        }
                        ttsMediaPlayer = mp
                        result.success(true)
                    } catch (_: Exception) {
                        stopTtsMediaPlayer()
                        result.success(false)
                    }
                }

                "stopTtsAudio" -> {
                    stopTtsMediaPlayer()
                    result.success(true)
                }

                "getPendingSharedText" -> {
                    val value = pendingSharedText
                    pendingSharedText = null
                    result.success(value)
                }

                "openVideoStream" -> {
                    val url = call.argument<String>("url")?.trim() ?: ""
                    val title = call.argument<String>("title")?.trim() ?: "PC Video"
                    val filePath = call.argument<String>("filePath")?.trim() ?: ""
                    val originalUrl = call.argument<String>("originalUrl")?.trim() ?: ""
                    val hlsBaseUrl = call.argument<String>("hlsBaseUrl")?.trim() ?: ""
                    val subtitleUrl = call.argument<String>("subtitleUrl")?.trim() ?: ""
                    val defaultQuality = call.argument<String>("defaultQuality")?.trim() ?: ""
                    val currentIndex = call.argument<Int>("currentIndex") ?: 0
                    val thumbBytes = call.argument<ByteArray>("thumbnailBytes")
                    @Suppress("UNCHECKED_CAST")
                    val rawPlaylist = call.argument<List<Map<String, Any?>>>("playlist")
                    val playlistJson = if (!rawPlaylist.isNullOrEmpty()) {
                        val arr = org.json.JSONArray()
                        for (item in rawPlaylist) {
                            val obj = org.json.JSONObject()
                            obj.put("title", (item["title"] as? String)?.trim().orEmpty())
                            obj.put("filePath", (item["filePath"] as? String)?.trim().orEmpty())
                            obj.put("url", (item["url"] as? String)?.trim().orEmpty())
                            obj.put("originalUrl", (item["originalUrl"] as? String)?.trim().orEmpty())
                            obj.put("hlsBaseUrl", (item["hlsBaseUrl"] as? String)?.trim().orEmpty())
                            obj.put("subtitleUrl", (item["subtitleUrl"] as? String)?.trim().orEmpty())
                            obj.put("defaultQuality", (item["defaultQuality"] as? String)?.trim().orEmpty())
                            arr.put(obj)
                        }
                        arr.toString()
                    } else {
                        ""
                    }
                    try {
                        VideoStreamActivity.pendingThumbnailBytes = thumbBytes
                        val intent = Intent(this, VideoStreamActivity::class.java).apply {
                            putExtra(VideoStreamActivity.EXTRA_URL, url)
                            putExtra(VideoStreamActivity.EXTRA_TITLE, title)
                            putExtra(VideoStreamActivity.EXTRA_FILE_PATH, filePath)
                            putExtra(VideoStreamActivity.EXTRA_ORIGINAL_URL, originalUrl)
                            putExtra(VideoStreamActivity.EXTRA_HLS_BASE_URL, hlsBaseUrl)
                            putExtra(VideoStreamActivity.EXTRA_SUBTITLE_URL, subtitleUrl)
                            putExtra(VideoStreamActivity.EXTRA_DEFAULT_QUALITY, defaultQuality)
                            putExtra(VideoStreamActivity.EXTRA_CURRENT_INDEX, currentIndex)
                            if (playlistJson.length <= 250_000) {
                                VideoStreamActivity.pendingPlaylistJson = null
                                putExtra(VideoStreamActivity.EXTRA_PLAYLIST_JSON, playlistJson)
                            } else {
                                VideoStreamActivity.pendingPlaylistJson = playlistJson
                            }
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Exception) {
                        VideoStreamActivity.pendingThumbnailBytes = null
                        VideoStreamActivity.pendingPlaylistJson = null
                        result.success(false)
                    }
                }

                "attachVideoStreamUrl" -> {
                    val url = call.argument<String>("url")?.trim() ?: ""
                    val originalUrl = call.argument<String>("originalUrl")?.trim()
                    val hlsBaseUrl = call.argument<String>("hlsBaseUrl")?.trim()
                    val subtitleUrl = call.argument<String>("subtitleUrl")?.trim()
                    val defaultQuality = call.argument<String>("defaultQuality")?.trim()
                    VideoStreamActivity.attachStreamUrlIfActive(
                        url = url,
                        originalUrl = originalUrl,
                        hlsBaseUrl = hlsBaseUrl,
                        subtitleUrl = subtitleUrl,
                        defaultQuality = defaultQuality,
                    )
                    result.success(true)
                }

                "micStreamStart" -> {
                    if (!hasRecordAudioPermission()) {
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(Manifest.permission.RECORD_AUDIO),
                            REQ_RECORD_AUDIO,
                        )
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    // Pause wake-word detector so AudioRecord is never contested
                    val wasWakeRunning = offlineWakeWord?.isRunning() == true
                    offlineWakeWord?.stop()
                    phoneMicStreamer?.stop()
                    if (wasWakeRunning) {
                        try { Thread.sleep(45) } catch (_: Exception) {}
                    }
                    val sampleRate = call.argument<Int>("sampleRate") ?: PhoneMicStreamer.SAMPLE_RATE
                    val streamer = PhoneMicStreamer(
                        onPcmChunk = { chunk ->
                            runOnUiThread {
                                channel.invokeMethod("micPcm", chunk)
                            }
                        },
                        onLevel = { lvl ->
                            runOnUiThread {
                                channel.invokeMethod("micLevel", lvl.toDouble())
                            }
                        },
                        onVoiceMetrics = { rms, zcr ->
                            runOnUiThread {
                                channel.invokeMethod(
                                    "micVoiceMetrics",
                                    mapOf("rms" to rms.toDouble(), "zcr" to zcr.toDouble()),
                                )
                            }
                        },
                    )
                    val ok = streamer.start(sampleRate)
                    if (ok) {
                        phoneMicStreamer = streamer
                    }
                    result.success(ok)
                }

                "micStreamStop" -> {
                    phoneMicStreamer?.stop()
                    phoneMicStreamer = null
                    result.success(true)
                }

                "micGetSampleRate" -> {
                    result.success(phoneMicStreamer?.activeSampleRate() ?: PhoneMicStreamer.SAMPLE_RATE)
                }

                "micGetPreRoll" -> {
                    val bytes = phoneMicStreamer?.drainPreRoll() ?: ByteArray(0)
                    result.success(bytes)
                }

                "wakeWordStart" -> {
                    if (!hasRecordAudioPermission()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    offlineWakeWord?.stop()
                    val detector = OfflineWakeWordDetector(
                        onDetected = {
                            runOnUiThread {
                                channel.invokeMethod("offlineWakeWordDetected", true)
                            }
                        },
                    )
                    val activeMic = phoneMicStreamer
                    val ok = if (activeMic != null && activeMic.isRunning()) {
                        // Share the EXACT same 16kHz PCM stream (zero AudioRecord conflict!)
                        detector.startSharedStream().also { started ->
                            if (started) activeMic.setSecondaryPcmTap { chunk -> detector.feedPcm16(chunk) }
                        }
                    } else {
                        detector.start()
                    }
                    if (ok) {
                        offlineWakeWord = detector
                    }
                    result.success(ok)
                }

                "wakeWordStop" -> {
                    phoneMicStreamer?.setSecondaryPcmTap(null)
                    offlineWakeWord?.stop()
                    offlineWakeWord = null
                    result.success(true)
                }

                "requestNotificationPermission" -> {
                    result.success(ensureNotificationPermission())
                }

                "showLocalNotification" -> {
                    val title = call.argument<String>("title")?.trim() ?: "CoreDeck"
                    val body = call.argument<String>("body")?.trim() ?: "PC process completed."
                    val notifId = call.argument<Int>("id") ?: 5182
                    val shown = showWatchDoneNotification(title, body, notifId)
                    result.success(shown)
                }

                "waPttStart" -> {
                    result.success(startWaPttRecording())
                }

                "waPttStop" -> {
                    result.success(stopWaPttRecording())
                }

                "waPttCancel" -> {
                    cleanupWaPttRecorder()
                    result.success(true)
                }

                "waVnPlay" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val mimeType = call.argument<String>("mimeType") ?: "audio/ogg"
                    val speed = (call.argument<Double>("speed") ?: 1.0).toFloat().coerceIn(0.5f, 2.5f)
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(mapOf("ok" to false, "error" to "empty_audio"))
                    } else {
                        result.success(playWaVoiceNote(bytes, mimeType, speed))
                    }
                }

                "waVnSetSpeed" -> {
                    val speed = (call.argument<Double>("speed") ?: 1.0).toFloat().coerceIn(0.5f, 2.5f)
                    result.success(setWaVoiceNoteSpeed(speed))
                }

                "waVnStop" -> {
                    stopWaVoiceNotePlayer()
                    result.success(true)
                }

                "updateNativeBridgeConfig" -> {
                    val baseUrl = call.argument<String>("baseUrl")
                    val clientId = call.argument<String>("clientId")
                    val clientSecret = call.argument<String>("clientSecret")
                    QovePcBridgeClient.saveBridgeConfig(this, baseUrl, clientId, clientSecret)
                    result.success(true)
                }

                "copyImageToClipboard" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName") ?: "Qove_Clip_${System.currentTimeMillis()}.jpg"
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(false)
                    } else {
                        result.success(QovePcBridgeClient.copyImageBytesToAndroidClipboard(this, bytes, fileName))
                    }
                }

                "showClipboardImageNotification" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName") ?: "PC_Clipboard.jpg"
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(false)
                    } else {
                        ensureNotificationPermission()
                        result.success(QovePcBridgeClient.showClipboardImageNotification(this, bytes, fileName))
                    }
                }

                "getSyncUtilsNativeStatus" -> {
                    val shizuku = QovePcBridgeClient.checkShizukuStatus(this)
                    result.success(
                        mapOf(
                            "autoSyncScreenshot" to QovePcBridgeClient.isAutoSyncScreenshotEnabled(this),
                            "screenshotServiceRunning" to ScreenshotSyncService.isRunning,
                            "autoCopyOtp" to QovePcBridgeClient.isAutoCopyOtpEnabled(this),
                            "notificationListenerEnabled" to QovePcBridgeClient.isNotificationListenerEnabled(this),
                            "shizukuInstalled" to (shizuku["installed"] == true),
                            "shizukuVersion" to shizuku["versionName"],
                            "shizukuBgClip" to QovePcBridgeClient.isShizukuBgClipEnabled(this),
                            "imageSyncPcToHp" to QovePcBridgeClient.isImageSyncPcToHpEnabled(this),
                            "hasMediaImagesPermission" to hasMediaImagesPermission(),
                        ),
                    )
                }

                "setImageSyncPcToHpEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") != false
                    QovePcBridgeClient.setImageSyncPcToHpEnabled(this, enabled)
                    result.success(true)
                }

                "setAutoSyncScreenshotEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    if (!enabled) {
                        QovePcBridgeClient.setAutoSyncScreenshotEnabled(this, false)
                        ScreenshotSyncService.stop(this)
                        result.success(mapOf("ok" to true, "permissionRequired" to false))
                    } else if (!hasMediaImagesPermission()) {
                        requestMediaImagesPermission()
                        result.success(mapOf("ok" to false, "permissionRequired" to true))
                    } else {
                        ensureNotificationPermission()
                        QovePcBridgeClient.setAutoSyncScreenshotEnabled(this, true)
                        ScreenshotSyncService.start(this)
                        result.success(mapOf("ok" to true, "permissionRequired" to false))
                    }
                }

                "setAutoCopyOtpEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    QovePcBridgeClient.setAutoCopyOtpEnabled(this, enabled)
                    result.success(
                        mapOf(
                            "ok" to true,
                            "notificationListenerEnabled" to QovePcBridgeClient.isNotificationListenerEnabled(this),
                        ),
                    )
                }

                "openNotificationListenerSettings" -> {
                    try {
                        val intent = Intent(android.provider.Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }

                "setShizukuBgClipEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    QovePcBridgeClient.setShizukuBgClipEnabled(this, enabled)
                    result.success(true)
                }

                "startRingPhone" -> {
                    val fromHost = call.argument<String>("fromHost") ?: "PC"
                    ensureNotificationPermission()
                    PhoneRingerService.start(this, fromHost)
                    result.success(true)
                }

                "stopRingPhone" -> {
                    PhoneRingerService.stop(this)
                    result.success(true)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun saveJpegToGallery(bytes: ByteArray, fileName: String): String {
        val cleanName = if (fileName.endsWith(".jpg", ignoreCase = true) ||
            fileName.endsWith(".jpeg", ignoreCase = true)
        ) fileName else "$fileName.jpg"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, cleanName)
                put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg")
                put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/CoreDeck")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert returned null")

            contentResolver.openOutputStream(uri)?.use { out ->
                out.write(bytes)
                out.flush()
            } ?: throw IllegalStateException("Could not open MediaStore OutputStream")

            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
            return "Pictures/CoreDeck/$cleanName"
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
                "CoreDeck"
            )
            if (!dir.exists()) dir.mkdirs()
            val outFile = File(dir, cleanName)
            FileOutputStream(outFile).use { it.write(bytes) }
            return outFile.absolutePath
        }
    }

    private fun requestTtsTransientFocus() {
        val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                    .setAudioAttributes(attrs)
                    .setAcceptsDelayedFocusGain(false)
                    .setWillPauseWhenDucked(false)
                    .setOnAudioFocusChangeListener(ttsFocusListener)
                    .build()
                ttsFocusRequest = req
                am.requestAudioFocus(req)
            } else {
                @Suppress("DEPRECATION")
                am.requestAudioFocus(
                    ttsFocusListener,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                )
            }
        } catch (_: Exception) {}
    }

    private fun abandonTtsTransientFocus() {
        val am = getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        val req = ttsFocusRequest
        ttsFocusRequest = null
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (req != null) am.abandonAudioFocusRequest(req)
            } else {
                @Suppress("DEPRECATION")
                am.abandonAudioFocus(ttsFocusListener)
            }
        } catch (_: Exception) {}
    }

    private fun stopTtsMediaPlayer() {
        val mp = ttsMediaPlayer
        ttsMediaPlayer = null
        if (mp != null) {
            try { if (mp.isPlaying) mp.stop() } catch (_: Exception) {}
            try { mp.release() } catch (_: Exception) {}
        }
        abandonTtsTransientFocus()
    }

    private fun hasRecordAudioPermission(): Boolean {
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun hasMediaImagesPermission(): Boolean {
        val perm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_IMAGES
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
        return ContextCompat.checkSelfPermission(this, perm) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestMediaImagesPermission() {
        val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.POST_NOTIFICATIONS)
        } else {
            arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        ActivityCompat.requestPermissions(this, perms, REQ_MEDIA_IMAGES)
    }

    private fun ensureNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQ_POST_NOTIFICATIONS,
            )
        }
        return granted
    }

    private fun showWatchDoneNotification(title: String, body: String, notifId: Int): Boolean {
        return try {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !ensureNotificationPermission()) {
                return false
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    WATCH_DONE_CHANNEL_ID,
                    "CoreDeck Process Watcher",
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "Notifications when a PC process or build finishes."
                }
                nm.createNotificationChannel(channel)
            }
            val launchIntent = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pendingIntent = PendingIntent.getActivity(this, notifId, launchIntent, piFlags)
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, WATCH_DONE_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this)
            }
            val notification = builder
                .setSmallIcon(applicationInfo.icon)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setAutoCancel(true)
                .setContentIntent(pendingIntent)
                .build()
            nm.notify(notifId, notification)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun onPause() {
        // Strictly foreground-only offline wake word & gamepad/gyro: emit neutral & stop immediately
        if (gamepadInputHandler?.isEnabled() == true) {
            gamepadInputHandler?.resetAndEmitNeutral(forceEmit = true)
        }
        gamepadRumbleBridge?.stop()
        gyroAimController?.setCaptureActive(false)
        offlineWakeWord?.stop()
        super.onPause()
    }

    private fun hasConnectedPhysicalGamepad(): Boolean {
        return try {
            val ids = InputDevice.getDeviceIds()
            for (id in ids) {
                val dev = InputDevice.getDevice(id) ?: continue
                if (dev.isVirtual) continue
                val sources = dev.sources
                val isGamepad = (sources and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
                val isJoystick = (sources and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK
                if (isGamepad || isJoystick) {
                    return true
                }
            }
            false
        } catch (_: Throwable) {
            false
        }
    }

    private fun readThermalStatusLabel(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return "unsupported"
        return try {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return "unknown"
            when (pm.currentThermalStatus) {
                PowerManager.THERMAL_STATUS_NONE -> "none"
                PowerManager.THERMAL_STATUS_LIGHT -> "light"
                PowerManager.THERMAL_STATUS_MODERATE -> "moderate"
                PowerManager.THERMAL_STATUS_SEVERE -> "severe"
                PowerManager.THERMAL_STATUS_CRITICAL -> "critical"
                PowerManager.THERMAL_STATUS_EMERGENCY -> "emergency"
                PowerManager.THERMAL_STATUS_SHUTDOWN -> "shutdown"
                else -> "unknown"
            }
        } catch (_: Throwable) {
            "unknown"
        }
    }

    private fun setWifiLowLatencyLockEnabled(enabled: Boolean): Boolean {
        return try {
            if (!enabled) {
                val existing = wifiLowLatencyLock
                wifiLowLatencyLock = null
                if (existing != null && existing.isHeld) {
                    existing.release()
                }
                return true
            }
            val existing = wifiLowLatencyLock
            if (existing != null && existing.isHeld) {
                return true
            }
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                ?: return false
            val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            val lock = wm.createWifiLock(lockMode, "CoreDeck:MonitorLowLatency").apply {
                setReferenceCounted(false)
                acquire()
            }
            wifiLowLatencyLock = lock
            lock.isHeld
        } catch (_: Throwable) {
            false
        }
    }

    override fun onDestroy() {
        if (activeMediaChannelRef?.get() === mediaChannel) {
            activeMediaChannelRef = null
        }
        try {
            inputManager?.unregisterInputDeviceListener(inputDeviceListener)
        } catch (_: Throwable) {}
        inputManager = null
        gamepadInputHandler?.setCaptureEnabled(false)
        gamepadRumbleBridge?.stop()
        gyroAimController?.stop()
        nativeDisplayWs?.stop(notify = false)
        nativeDisplayWs = null
        try {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } catch (_: Exception) {}
        setWifiLowLatencyLockEnabled(false)
        offlineWakeWord?.stop()
        offlineWakeWord = null
        phoneMicStreamer?.stop()
        phoneMicStreamer = null
        stopTtsMediaPlayer()
        cleanupWaPttRecorder()
        stopWaVoiceNotePlayer()
        musicAudioPlayer.stop()
        naraAudioPlayer.stop()
        activeDecoder?.dispose()
        activeDecoder = null
        super.onDestroy()
    }

    private fun startWaPttRecording(): Map<String, Any?> {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.RECORD_AUDIO), REQ_RECORD_AUDIO)
            return mapOf("ok" to false, "error" to "mic_permission_required")
        }
        cleanupWaPttRecorder()
        return try {
            val useOggOpus = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
            val ext = if (useOggOpus) "ogg" else "m4a"
            val mime = if (useOggOpus) "audio/ogg; codecs=opus" else "audio/mp4"
            val outFile = File(cacheDir, "wa_ptt_${System.currentTimeMillis()}.$ext")

            @Suppress("DEPRECATION")
            val recorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                MediaRecorder(this)
            } else {
                MediaRecorder()
            }

            recorder.setAudioSource(MediaRecorder.AudioSource.MIC)
            if (useOggOpus) {
                recorder.setOutputFormat(MediaRecorder.OutputFormat.OGG)
                recorder.setAudioEncoder(MediaRecorder.AudioEncoder.OPUS)
                recorder.setAudioSamplingRate(48000)
                recorder.setAudioEncodingBitRate(32000)
            } else {
                recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                recorder.setAudioSamplingRate(44100)
                recorder.setAudioEncodingBitRate(64000)
            }
            recorder.setAudioChannels(1)
            recorder.setOutputFile(outFile.absolutePath)
            recorder.prepare()
            recorder.start()

            waMediaRecorder = recorder
            waPttFile = outFile
            waPttMimeType = mime
            waPttStartMs = System.currentTimeMillis()
            mapOf("ok" to true, "mimeType" to mime)
        } catch (t: Throwable) {
            cleanupWaPttRecorder()
            mapOf("ok" to false, "error" to (t.message ?: "ptt_start_failed"))
        }
    }

    private fun stopWaPttRecording(): Map<String, Any?> {
        val recorder = waMediaRecorder
        val outFile = waPttFile
        val mime = waPttMimeType
        val durationMs = (System.currentTimeMillis() - waPttStartMs).coerceAtLeast(0L)
        waMediaRecorder = null
        waPttFile = null

        if (recorder == null || outFile == null) {
            return mapOf("ok" to false, "error" to "not_recording")
        }
        return try {
            try {
                recorder.stop()
            } catch (_: Throwable) {}
            try {
                recorder.release()
            } catch (_: Throwable) {}

            val bytes = if (outFile.exists()) outFile.readBytes() else ByteArray(0)
            try {
                outFile.delete()
            } catch (_: Throwable) {}

            if (bytes.isEmpty()) {
                mapOf("ok" to false, "error" to "empty_recording")
            } else {
                mapOf(
                    "ok" to true,
                    "bytes" to bytes,
                    "mimeType" to mime,
                    "durationMs" to durationMs.toInt()
                )
            }
        } catch (t: Throwable) {
            try {
                outFile.delete()
            } catch (_: Throwable) {}
            mapOf("ok" to false, "error" to (t.message ?: "ptt_stop_failed"))
        }
    }

    private fun cleanupWaPttRecorder() {
        val recorder = waMediaRecorder
        val outFile = waPttFile
        waMediaRecorder = null
        waPttFile = null
        if (recorder != null) {
            try {
                recorder.stop()
            } catch (_: Throwable) {}
            try {
                recorder.release()
            } catch (_: Throwable) {}
        }
        if (outFile != null) {
            try {
                outFile.delete()
            } catch (_: Throwable) {}
        }
    }

    private fun playWaVoiceNote(bytes: ByteArray, mimeType: String, speed: Float): Map<String, Any?> {
        stopWaVoiceNotePlayer()
        return try {
            val lower = mimeType.lowercase()
            val ext = when {
                lower.contains("mp4") || lower.contains("m4a") || lower.contains("aac") -> "m4a"
                lower.contains("mpeg") || lower.contains("mp3") -> "mp3"
                lower.contains("wav") -> "wav"
                else -> "ogg"
            }
            val tmp = File(cacheDir, "wa_vn_${System.currentTimeMillis()}.$ext")
            FileOutputStream(tmp).use { it.write(bytes) }

            val mp = MediaPlayer()
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            mp.setDataSource(tmp.absolutePath)
            mp.prepare()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                try {
                    mp.playbackParams = PlaybackParams().setSpeed(speed)
                } catch (_: Throwable) {}
            }
            mp.setOnCompletionListener {
                stopWaVoiceNotePlayer()
                runOnUiThread {
                    try {
                        mediaChannel?.invokeMethod("waVnDone", null)
                    } catch (_: Throwable) {}
                }
            }
            mp.setOnErrorListener { _, _, _ ->
                stopWaVoiceNotePlayer()
                runOnUiThread {
                    try {
                        mediaChannel?.invokeMethod("waVnDone", null)
                    } catch (_: Throwable) {}
                }
                true
            }
            waMediaPlayer = mp
            waVnFile = tmp
            mp.start()
            mapOf("ok" to true, "durationMs" to mp.duration)
        } catch (t: Throwable) {
            stopWaVoiceNotePlayer()
            mapOf("ok" to false, "error" to (t.message ?: "vn_play_failed"))
        }
    }

    private fun setWaVoiceNoteSpeed(speed: Float): Boolean {
        val mp = waMediaPlayer ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                mp.playbackParams = mp.playbackParams.setSpeed(speed)
                true
            } catch (_: Throwable) {
                false
            }
        } else {
            false
        }
    }

    private fun stopWaVoiceNotePlayer() {
        val mp = waMediaPlayer
        val tmp = waVnFile
        waMediaPlayer = null
        waVnFile = null
        if (mp != null) {
            try {
                if (mp.isPlaying) mp.stop()
            } catch (_: Throwable) {}
            try {
                mp.release()
            } catch (_: Throwable) {}
        }
        if (tmp != null) {
            try {
                tmp.delete()
            } catch (_: Throwable) {}
        }
    }
}
