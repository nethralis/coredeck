package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.content.Context
import android.content.pm.ActivityInfo
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.LayerDrawable
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.GestureDetector
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes as Media3AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import java.lang.ref.WeakReference
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Qove Netflix-Style Cinema Video Stream Player (Warm Charcoal Matte + Double-Bezel + Champagne Amber).
 * - 0ms perceived latency: renders cached thumbnail immediately, crossfading to hardware video on first frame.
 * - HTTP Range streaming (206 Partial Content) via AndroidX Media3 ExoPlayer + TextureView for MP4/MKV/HEVC & instant Fit/Fill scaling.
 * - Auto-hide cinema chrome (3s), playback speed (1x/1.25x/1.5x/2x), lock screen toggle.
 * - Center Netflix controls (-10s · Play/Pause · +10s) + double-tap left/right skip zones with ripple + haptics.
 * - Cinema vertical drag gestures: left side = Brightness, right side = Volume.
 */
class VideoStreamActivity : Activity(), TextureView.SurfaceTextureListener {
    companion object {
        const val EXTRA_URL = "stream_url"
        const val EXTRA_TITLE = "stream_title"

        @Volatile
        private var pendingDeferredUrl: String? = null

        // Static handoff avoids Binder 1MB TransactionTooLargeException while guaranteeing 0ms launch.
        @Volatile
        var pendingThumbnailBytes: ByteArray? = null
            set(value) {
                field = value
                pendingDeferredUrl = null
            }

        @Volatile
        private var activeInstanceRef: WeakReference<VideoStreamActivity>? = null

        fun attachStreamUrlIfActive(url: String) {
            val clean = url.trim()
            pendingDeferredUrl = clean
            val act = activeInstanceRef?.get() ?: return
            act.runOnUiThread { act.attachDeferredStreamUrl(clean) }
        }

        private const val AUTO_HIDE_MS = 3000L
        private const val PROGRESS_POLL_MS = 200L
        private val SPEED_STEPS = floatArrayOf(1.0f, 1.25f, 1.5f, 2.0f)

        // Qeifry Warm Charcoal Matte Palette (Zero Glassy, Zero Cold Green)
        private val COLOR_CANVAS = Color.parseColor("#0F0E0D")
        private val COLOR_WELL = Color.parseColor("#151413")
        private val COLOR_SURFACE = Color.parseColor("#262523")
        private val COLOR_ELEVATED = Color.parseColor("#2E2D2B")
        private val COLOR_BORDER = Color.parseColor("#3A3835")
        private val COLOR_AMBER = Color.parseColor("#D9A773")
        private val COLOR_PARCHMENT = Color.parseColor("#EDE6DA")
        private val COLOR_TAUPE = Color.parseColor("#8F887E")
    }

    private lateinit var rootLayout: FrameLayout
    private lateinit var textureView: TextureView
    private lateinit var thumbPlaceholder: ImageView
    private lateinit var chromeOverlay: FrameLayout
    private lateinit var topBar: LinearLayout
    private lateinit var centerControls: LinearLayout
    private lateinit var bottomBar: LinearLayout
    private lateinit var unlockPill: LinearLayout
    private lateinit var bufferingPill: LinearLayout
    private lateinit var playPauseIconView: CinemaIconView
    private lateinit var playPauseBtn: FrameLayout
    private lateinit var speedChip: TextView
    private lateinit var lockIconView: CinemaIconView
    private lateinit var fitFillLabel: TextView
    private lateinit var fitFillIcon: CinemaIconView
    private lateinit var fullscreenIcon: CinemaIconView
    private lateinit var scrubber: QeifryScrubberView
    private lateinit var elapsedText: TextView
    private lateinit var totalText: TextView

    // Double-tap seek feedback overlays
    private lateinit var leftSeekFeedback: LinearLayout
    private lateinit var leftSeekLabel: TextView
    private lateinit var rightSeekFeedback: LinearLayout
    private lateinit var rightSeekLabel: TextView

    // Vertical gesture HUD (left = Brightness, right = Volume)
    private lateinit var gestureHud: LinearLayout
    private lateinit var gestureHudIcon: CinemaIconView
    private lateinit var gestureHudBar: VerticalMeterView
    private lateinit var gestureHudValue: TextView

    private var exoPlayer: ExoPlayer? = null
    private var videoSurface: Surface? = null
    private var currentStreamUrl: String = ""
    private var videoWidth = 0
    private var videoHeight = 0

    private val uiHandler = Handler(Looper.getMainLooper())
    private val easeOut = DecelerateInterpolator(1.8f)

    private var controlsVisible = true
    private var isLocked = false
    private var isUserSeeking = false
    private var isPrepared = false
    private var isPlayingState = false
    private var isFillMode = false
    private var isLandscapeLocked = false
    private var speedIndex = 0
    private var bufferedPercent = 0
    private var pendingSeekMs = -1L

    // Accumulated double-tap seek feedback
    private var leftAccumSec = 0
    private var rightAccumSec = 0
    private val clearLeftSeekRunnable = Runnable {
        leftAccumSec = 0
        leftSeekFeedback.animate().alpha(0f).scaleX(0.95f).scaleY(0.95f).setDuration(180L)
            .setInterpolator(easeOut)
            .withEndAction { leftSeekFeedback.visibility = View.GONE }
            .start()
    }
    private val clearRightSeekRunnable = Runnable {
        rightAccumSec = 0
        rightSeekFeedback.animate().alpha(0f).scaleX(0.95f).scaleY(0.95f).setDuration(180L)
            .setInterpolator(easeOut)
            .withEndAction { rightSeekFeedback.visibility = View.GONE }
            .start()
    }
    private val hideUnlockPillRunnable = Runnable {
        unlockPill.animate().alpha(0f).setDuration(180L).setInterpolator(easeOut)
            .withEndAction { unlockPill.visibility = View.GONE }
            .start()
    }
    private val hideGestureHudRunnable = Runnable {
        gestureHud.animate().alpha(0f).setDuration(180L).setInterpolator(easeOut)
            .withEndAction { gestureHud.visibility = View.GONE }
            .start()
    }

    // Gesture state
    private lateinit var gestureDetector: GestureDetector
    private var touchSlop = 16
    private var activeDragMode = 0 // 0 = none, 1 = brightness (left), 2 = volume (right)
    private var dragStartX = 0f
    private var dragStartY = 0f
    private var dragStartBrightness = 0.5f
    private var dragStartVolumeNorm = 0.5f
    private var lastHapticStep = -1

    private val hideControlsRunnable = Runnable {
        if (isPrepared && isPlayingState && !isUserSeeking && !isLocked && activeDragMode == 0) {
            setControlsVisible(false)
        }
    }

    private val progressPollRunnable = object : Runnable {
        override fun run() {
            val player = exoPlayer
            if (isPrepared && player != null && !isUserSeeking) {
                try {
                    val rawDur = player.duration
                    val dur = if (rawDur != C.TIME_UNSET && rawDur > 0L) {
                        rawDur.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                    } else {
                        0
                    }
                    val pos = player.currentPosition
                        .coerceIn(0L, dur.toLong().coerceAtLeast(1L))
                        .toInt()
                    bufferedPercent = player.bufferedPercentage.coerceIn(0, 100)
                    isPlayingState = player.isPlaying
                    if (dur > 0) {
                        scrubber.setState(
                            positionMs = pos,
                            durationMs = dur,
                            bufferedFraction = (bufferedPercent / 100f).coerceIn(0f, 1f),
                        )
                        elapsedText.text = formatMs(pos)
                        totalText.text = formatMs(dur)
                    }
                    syncPlayPauseIcon()
                } catch (_: Exception) {}
            }
            uiHandler.postDelayed(this, PROGRESS_POLL_MS)
        }
    }

    private fun dp(value: Int): Int {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value.toFloat(),
            resources.displayMetrics,
        ).toInt()
    }

    private fun dpf(value: Float): Float {
        return TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            value,
            resources.displayMetrics,
        )
    }

    private fun buildDoubleBezelPill(
        radiusDp: Float = 14f,
        innerFill: Int = COLOR_SURFACE,
        wellFill: Int = COLOR_WELL,
        borderColor: Int = COLOR_BORDER,
    ): Drawable {
        val outer = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpf(radiusDp)
            setColor(wellFill)
            setStroke(dp(1).coerceAtLeast(1), borderColor)
        }
        val inner = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpf((radiusDp - 2f).coerceAtLeast(4f))
            setColor(innerFill)
        }
        val inset = dp(2)
        return LayerDrawable(arrayOf(outer, inner)).apply {
            setLayerInset(1, inset, inset, inset, inset)
        }
    }

    private fun buildDoubleBezelCircle(
        innerFill: Int = COLOR_SURFACE,
        wellFill: Int = COLOR_WELL,
        borderColor: Int = COLOR_BORDER,
    ): Drawable {
        val outer = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(wellFill)
            setStroke(dp(1).coerceAtLeast(1), borderColor)
        }
        val inner = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(innerFill)
        }
        val inset = dp(2)
        return LayerDrawable(arrayOf(outer, inner)).apply {
            setLayerInset(1, inset, inset, inset, inset)
        }
    }

    private fun tickHaptic(view: View, strong: Boolean = false) {
        val constant = if (strong) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) HapticFeedbackConstants.CONFIRM
            else HapticFeedbackConstants.KEYBOARD_TAP
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) HapticFeedbackConstants.TEXT_HANDLE_MOVE
            else HapticFeedbackConstants.CLOCK_TICK
        }
        view.performHapticFeedback(constant, HapticFeedbackConstants.FLAG_IGNORE_GLOBAL_SETTING)
    }

    private fun attachTactilePress(view: View, pressedScale: Float = 0.94f) {
        view.setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    v.animate().scaleX(pressedScale).scaleY(pressedScale)
                        .setDuration(110L).setInterpolator(easeOut).start()
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    v.animate().scaleX(1f).scaleY(1f)
                        .setDuration(150L).setInterpolator(easeOut).start()
                }
            }
            false
        }
    }

    private fun formatMs(ms: Int): String {
        val totalSec = (ms / 1000).coerceAtLeast(0)
        val hours = totalSec / 3600
        val mins = (totalSec % 3600) / 60
        val secs = totalSec % 60
        return if (hours > 0) {
            String.format("%d:%02d:%02d", hours, mins, secs)
        } else {
            String.format("%02d:%02d", mins, secs)
        }
    }

    private fun syncPlayPauseIcon() {
        playPauseIconView.setIcon(if (isPlayingState) CinemaIcon.PAUSE else CinemaIcon.PLAY)
        playPauseBtn.contentDescription = if (isPlayingState) "Jeda" else "Putar"
    }

    private fun scheduleAutoHide() {
        uiHandler.removeCallbacks(hideControlsRunnable)
        if (controlsVisible && isPrepared && isPlayingState && !isUserSeeking && !isLocked) {
            uiHandler.postDelayed(hideControlsRunnable, AUTO_HIDE_MS)
        }
    }

    private fun setControlsVisible(visible: Boolean) {
        if (isLocked && visible) {
            showUnlockPillTemporarily()
            return
        }
        controlsVisible = visible
        uiHandler.removeCallbacks(hideControlsRunnable)
        if (visible) {
            chromeOverlay.visibility = View.VISIBLE
            chromeOverlay.animate()
                .alpha(1f)
                .setDuration(180L)
                .setInterpolator(easeOut)
                .withEndAction(null)
                .start()
            scheduleAutoHide()
        } else {
            chromeOverlay.animate()
                .alpha(0f)
                .setDuration(180L)
                .setInterpolator(easeOut)
                .withEndAction {
                    if (!controlsVisible) chromeOverlay.visibility = View.GONE
                }
                .start()
        }
    }

    private fun showUnlockPillTemporarily() {
        uiHandler.removeCallbacks(hideUnlockPillRunnable)
        unlockPill.visibility = View.VISIBLE
        unlockPill.animate().alpha(1f).setDuration(160L).setInterpolator(easeOut).start()
        uiHandler.postDelayed(hideUnlockPillRunnable, AUTO_HIDE_MS)
    }

    private fun toggleLock() {
        isLocked = !isLocked
        tickHaptic(rootLayout, strong = true)
        lockIconView.setIcon(if (isLocked) CinemaIcon.LOCK else CinemaIcon.UNLOCK)
        lockIconView.setTint(if (isLocked) COLOR_AMBER else COLOR_PARCHMENT)
        if (isLocked) {
            controlsVisible = false
            uiHandler.removeCallbacks(hideControlsRunnable)
            chromeOverlay.animate().alpha(0f).setDuration(160L).setInterpolator(easeOut)
                .withEndAction { chromeOverlay.visibility = View.GONE }.start()
            showUnlockPillTemporarily()
        } else {
            uiHandler.removeCallbacks(hideUnlockPillRunnable)
            unlockPill.visibility = View.GONE
            unlockPill.alpha = 0f
            setControlsVisible(true)
        }
    }

    private fun cyclePlaybackSpeed() {
        speedIndex = (speedIndex + 1) % SPEED_STEPS.size
        val speed = SPEED_STEPS[speedIndex]
        speedChip.text = formatSpeedLabel(speed)
        speedChip.setTextColor(if (speedIndex == 0) COLOR_PARCHMENT else COLOR_AMBER)
        tickHaptic(speedChip)
        applyPlaybackSpeed(speed)
        scheduleAutoHide()
    }

    private fun formatSpeedLabel(speed: Float): String {
        return when {
            speed == 1.0f -> "1x"
            speed == 2.0f -> "2x"
            else -> "${speed}x"
        }
    }

    private fun applyPlaybackSpeed(speed: Float) {
        val player = exoPlayer ?: return
        try {
            player.playbackParameters = PlaybackParameters(speed)
        } catch (_: Exception) {}
    }

    private fun seekByDelta(deltaMs: Int, showSideFeedback: Boolean = false) {
        val player = exoPlayer ?: return
        if (!isPrepared) return
        try {
            val rawDur = player.duration
            val dur = if (rawDur != C.TIME_UNSET && rawDur > 0L) rawDur else 0L
            val cur = player.currentPosition.coerceAtLeast(0L)
            val target = if (dur > 0L) {
                (cur + deltaMs).coerceIn(0L, dur)
            } else {
                (cur + deltaMs).coerceAtLeast(0L)
            }
            player.seekTo(target)
            if (dur > 0L) {
                val durInt = dur.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                val targetInt = target.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                scrubber.setState(
                    targetInt,
                    durInt,
                    (player.bufferedPercentage / 100f).coerceIn(0f, 1f),
                )
                elapsedText.text = formatMs(targetInt)
            }
            tickHaptic(rootLayout)
            if (showSideFeedback) {
                showDoubleTapFeedback(deltaMs < 0)
            } else {
                scheduleAutoHide()
            }
        } catch (_: Exception) {}
    }

    private fun showDoubleTapFeedback(isLeft: Boolean) {
        if (isLeft) {
            uiHandler.removeCallbacks(clearLeftSeekRunnable)
            leftAccumSec += 10
            leftSeekLabel.text = "-${leftAccumSec}s"
            leftSeekFeedback.visibility = View.VISIBLE
            leftSeekFeedback.scaleX = 0.94f
            leftSeekFeedback.scaleY = 0.94f
            leftSeekFeedback.animate().alpha(1f).scaleX(1f).scaleY(1f)
                .setDuration(140L).setInterpolator(easeOut).start()
            uiHandler.postDelayed(clearLeftSeekRunnable, 650L)
        } else {
            uiHandler.removeCallbacks(clearRightSeekRunnable)
            rightAccumSec += 10
            rightSeekLabel.text = "+${rightAccumSec}s"
            rightSeekFeedback.visibility = View.VISIBLE
            rightSeekFeedback.scaleX = 0.94f
            rightSeekFeedback.scaleY = 0.94f
            rightSeekFeedback.animate().alpha(1f).scaleX(1f).scaleY(1f)
                .setDuration(140L).setInterpolator(easeOut).start()
            uiHandler.postDelayed(clearRightSeekRunnable, 650L)
        }
    }

    private fun togglePlayPause() {
        val player = exoPlayer ?: return
        if (!isPrepared) return
        tickHaptic(playPauseBtn, strong = true)
        try {
            if (player.playbackState == Player.STATE_ENDED) {
                player.seekTo(0L)
                player.play()
                isPlayingState = true
                scheduleAutoHide()
            } else if (player.isPlaying) {
                player.pause()
                isPlayingState = false
                uiHandler.removeCallbacks(hideControlsRunnable)
            } else {
                player.play()
                isPlayingState = true
                scheduleAutoHide()
            }
            syncPlayPauseIcon()
        } catch (_: Exception) {}
    }

    private fun toggleFitFill() {
        isFillMode = !isFillMode
        tickHaptic(rootLayout)
        fitFillLabel.text = if (isFillMode) "Fill" else "Fit"
        fitFillIcon.setIcon(if (isFillMode) CinemaIcon.FILL else CinemaIcon.FIT)
        fitFillLabel.setTextColor(if (isFillMode) COLOR_AMBER else COLOR_PARCHMENT)
        fitFillIcon.setTint(if (isFillMode) COLOR_AMBER else COLOR_PARCHMENT)
        updateVideoTransform()
        scheduleAutoHide()
    }

    private fun toggleFullscreenOrientation() {
        isLandscapeLocked = !isLandscapeLocked
        tickHaptic(rootLayout)
        requestedOrientation = if (isLandscapeLocked) {
            ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        } else {
            ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
        }
        fullscreenIcon.setIcon(if (isLandscapeLocked) CinemaIcon.EXIT_FULLSCREEN else CinemaIcon.FULLSCREEN)
        fullscreenIcon.setTint(if (isLandscapeLocked) COLOR_AMBER else COLOR_PARCHMENT)
        scheduleAutoHide()
    }

    private fun updateVideoTransform() {
        val viewW = textureView.width.toFloat()
        val viewH = textureView.height.toFloat()
        if (viewW <= 0f || viewH <= 0f || videoWidth <= 0 || videoHeight <= 0) return

        val videoAspect = videoWidth.toFloat() / videoHeight.toFloat()
        val viewAspect = viewW / viewH

        val scaleX: Float
        val scaleY: Float
        if (isFillMode) {
            if (videoAspect > viewAspect) {
                scaleX = videoAspect / viewAspect
                scaleY = 1f
            } else {
                scaleX = 1f
                scaleY = viewAspect / videoAspect
            }
        } else {
            if (videoAspect > viewAspect) {
                scaleX = 1f
                scaleY = viewAspect / videoAspect
            } else {
                scaleX = videoAspect / viewAspect
                scaleY = 1f
            }
        }

        val matrix = Matrix()
        matrix.setScale(scaleX, scaleY, viewW / 2f, viewH / 2f)
        textureView.setTransform(matrix)
    }

    private fun currentBrightnessNorm(): Float {
        val lp = window.attributes
        if (lp.screenBrightness in 0f..1f) return lp.screenBrightness
        return try {
            val sys = Settings.System.getInt(contentResolver, Settings.System.SCREEN_BRIGHTNESS, 128)
            (sys / 255f).coerceIn(0.05f, 1f)
        } catch (_: Exception) {
            0.5f
        }
    }

    private fun showGestureHud(isBrightness: Boolean, normValue: Float) {
        uiHandler.removeCallbacks(hideGestureHudRunnable)
        val clamped = normValue.coerceIn(0f, 1f)
        val pct = (clamped * 100f).roundToInt()
        gestureHudIcon.setIcon(if (isBrightness) CinemaIcon.BRIGHTNESS else CinemaIcon.VOLUME)
        gestureHudBar.setProgress(clamped)
        gestureHudValue.text = "$pct%"
        if (gestureHud.visibility != View.VISIBLE) {
            gestureHud.visibility = View.VISIBLE
            gestureHud.alpha = 0f
            gestureHud.animate().alpha(1f).setDuration(120L).setInterpolator(easeOut).start()
        }
    }

    private fun scheduleHideGestureHud() {
        uiHandler.removeCallbacks(hideGestureHudRunnable)
        uiHandler.postDelayed(hideGestureHudRunnable, 650L)
    }

    private fun enterImmersiveDark() {
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let { controller ->
                controller.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                )
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeInstanceRef = WeakReference(this)
        touchSlop = ViewConfiguration.get(this).scaledTouchSlop

        val initialIntentUrl = intent.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val deferred = pendingDeferredUrl?.trim().orEmpty()
        pendingDeferredUrl = null
        currentStreamUrl = initialIntentUrl.ifEmpty { deferred }
        val title = intent.getStringExtra(EXTRA_TITLE)?.trim().orEmpty().ifEmpty { "Video PC" }
        val thumbBytes = pendingThumbnailBytes
        pendingThumbnailBytes = null

        rootLayout = FrameLayout(this).apply {
            setBackgroundColor(COLOR_CANVAS)
        }

        // 1. Video surface (TextureView enables crisp Fit/Fill transform matrix scaling)
        textureView = TextureView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            )
            surfaceTextureListener = this@VideoStreamActivity
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> updateVideoTransform() }
        }
        rootLayout.addView(textureView)

        // 2. Instant 0ms Thumbnail Placeholder (fades out on first rendered video frame)
        thumbPlaceholder = ImageView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(COLOR_CANVAS)
            if (thumbBytes != null && thumbBytes.isNotEmpty()) {
                try {
                    val bmp = BitmapFactory.decodeByteArray(thumbBytes, 0, thumbBytes.size)
                    if (bmp != null) {
                        setImageBitmap(bmp)
                    } else {
                        visibility = View.GONE
                    }
                } catch (_: Exception) {
                    visibility = View.GONE
                }
            } else {
                visibility = View.GONE
            }
        }
        rootLayout.addView(thumbPlaceholder)

        // 3. Cinema Touch Layer (Single tap = chrome, Double-tap L/R = ±10s, Vertical drag L/R = Brightness/Volume)
        val touchLayer = View(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        setupGestureHandling(touchLayer)
        rootLayout.addView(touchLayer)

        // 4. Double-Tap Left/Right Seek Feedback Badges (Solid Warm Charcoal Double-Bezel + Champagne Amber)
        leftSeekLabel = TextView(this).apply {
            text = "-10s"
            setTextColor(COLOR_AMBER)
            textSize = 14f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
        }
        leftSeekFeedback = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            background = buildDoubleBezelPill(radiusDp = 999f)
            setPadding(dp(16), dp(10), dp(16), dp(10))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.START or Gravity.CENTER_VERTICAL,
            ).apply {
                marginStart = dp(28)
            }
            addView(CinemaIconView(context, CinemaIcon.REWIND_10, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginEnd = dp(6) }
            })
            addView(leftSeekLabel)
        }
        rootLayout.addView(leftSeekFeedback)

        rightSeekLabel = TextView(this).apply {
            text = "+10s"
            setTextColor(COLOR_AMBER)
            textSize = 14f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
        }
        rightSeekFeedback = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            background = buildDoubleBezelPill(radiusDp = 999f)
            setPadding(dp(16), dp(10), dp(16), dp(10))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.END or Gravity.CENTER_VERTICAL,
            ).apply {
                marginEnd = dp(28)
            }
            addView(rightSeekLabel)
            addView(CinemaIconView(context, CinemaIcon.FORWARD_10, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply { marginStart = dp(6) }
            })
        }
        rootLayout.addView(rightSeekFeedback)

        // 5. Cinema Vertical Drag HUD (Slim Warm Charcoal Double-Bezel + Champagne Amber bar)
        gestureHudIcon = CinemaIconView(this, CinemaIcon.BRIGHTNESS, COLOR_AMBER).apply {
            layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply { bottomMargin = dp(8) }
        }
        gestureHudBar = VerticalMeterView(this).apply {
            layoutParams = LinearLayout.LayoutParams(dp(6), dp(112))
        }
        gestureHudValue = TextView(this).apply {
            text = "50%"
            setTextColor(COLOR_PARCHMENT)
            textSize = 11f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
            setPadding(0, dp(8), 0, 0)
        }
        gestureHud = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = buildDoubleBezelPill(radiusDp = 16f)
            setPadding(dp(10), dp(12), dp(10), dp(10))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
            addView(gestureHudIcon)
            addView(gestureHudBar)
            addView(gestureHudValue)
        }
        rootLayout.addView(gestureHud)

        // 6. Buffering Pill (Solid Warm Charcoal Double-Bezel + Champagne Amber spinner)
        bufferingPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(radiusDp = 999f)
            setPadding(dp(14), dp(8), dp(16), dp(8))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
            val spinner = ProgressBar(context).apply {
                indeterminateTintList = android.content.res.ColorStateList.valueOf(COLOR_AMBER)
                layoutParams = LinearLayout.LayoutParams(dp(16), dp(16))
            }
            val label = TextView(context).apply {
                text = "Memuat..."
                setTextColor(COLOR_PARCHMENT)
                textSize = 12f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                setPadding(dp(8), 0, 0, 0)
            }
            addView(spinner)
            addView(label)
        }
        rootLayout.addView(bufferingPill)

        // 7. Auto-Hide Cinema Chrome Overlay (Top bar + Netflix Center Controls + Qeifry Bottom Scrubber)
        chromeOverlay = FrameLayout(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }

        // Top Scrim + Top Bar (Back + Title + Speed Chip + Lock Toggle)
        val topScrim = View(this).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.argb(190, 15, 14, 13), Color.TRANSPARENT),
            )
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(96),
                Gravity.TOP,
            )
        }
        chromeOverlay.addView(topScrim)

        topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), dp(20), dp(16), dp(10))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            )
        }

        val backBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Kembali"
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
            addView(CinemaIconView(context, CinemaIcon.BACK, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
            })
            attachTactilePress(this)
            setOnClickListener {
                tickHaptic(this)
                finish()
            }
        }

        val titleTv = TextView(this).apply {
            text = title
            setTextColor(COLOR_PARCHMENT)
            textSize = 15f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(12), 0, dp(10), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        speedChip = TextView(this).apply {
            text = "1x"
            setTextColor(COLOR_PARCHMENT)
            textSize = 12f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
            gravity = Gravity.CENTER
            background = buildDoubleBezelPill(radiusDp = 12f)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            contentDescription = "Kecepatan putar"
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(36),
            ).apply {
                marginEnd = dp(8)
            }
            attachTactilePress(this)
            setOnClickListener { cyclePlaybackSpeed() }
        }

        lockIconView = CinemaIconView(this, CinemaIcon.UNLOCK, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(17), dp(17), Gravity.CENTER)
        }
        val lockBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Kunci layar"
            layoutParams = LinearLayout.LayoutParams(dp(38), dp(38))
            addView(lockIconView)
            attachTactilePress(this)
            setOnClickListener { toggleLock() }
        }

        topBar.addView(backBtn)
        topBar.addView(titleTv)
        topBar.addView(speedChip)
        topBar.addView(lockBtn)
        chromeOverlay.addView(topBar)

        // Netflix-style Center Controls: -10s · Play/Pause (Double-Bezel Warm Charcoal + Champagne Amber) · +10s
        centerControls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
        }

        val rewBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Mundur 10 detik"
            layoutParams = LinearLayout.LayoutParams(dp(50), dp(50))
            addView(CinemaIconView(context, CinemaIcon.REWIND_10, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER)
            })
            attachTactilePress(this, 0.92f)
            setOnClickListener { seekByDelta(-10_000, showSideFeedback = false) }
        }

        playPauseIconView = CinemaIconView(this, CinemaIcon.PAUSE, COLOR_AMBER).apply {
            layoutParams = FrameLayout.LayoutParams(dp(28), dp(28), Gravity.CENTER)
        }
        playPauseBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle(
                innerFill = COLOR_SURFACE,
                wellFill = COLOR_WELL,
                borderColor = COLOR_AMBER,
            )
            contentDescription = "Putar atau Jeda"
            layoutParams = LinearLayout.LayoutParams(dp(68), dp(68)).apply {
                marginStart = dp(28)
                marginEnd = dp(28)
            }
            addView(playPauseIconView)
            attachTactilePress(this, 0.92f)
            setOnClickListener { togglePlayPause() }
        }

        val fwdBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Maju 10 detik"
            layoutParams = LinearLayout.LayoutParams(dp(50), dp(50))
            addView(CinemaIconView(context, CinemaIcon.FORWARD_10, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER)
            })
            attachTactilePress(this, 0.92f)
            setOnClickListener { seekByDelta(10_000, showSideFeedback = false) }
        }

        centerControls.addView(rewBtn)
        centerControls.addView(playPauseBtn)
        centerControls.addView(fwdBtn)
        chromeOverlay.addView(centerControls)

        // Bottom Scrim + Qeifry Scrubber & Fit/Fill/Fullscreen Row
        val bottomScrim = View(this).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.BOTTOM_TOP,
                intArrayOf(Color.argb(210, 15, 14, 13), Color.TRANSPARENT),
            )
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(120),
                Gravity.BOTTOM,
            )
        }
        chromeOverlay.addView(bottomScrim)

        bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(18), dp(8), dp(18), dp(18))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            )
        }

        scrubber = QeifryScrubberView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(32),
            )
            onSeekListener = object : QeifryScrubberView.OnSeekListener {
                override fun onStartScrub() {
                    isUserSeeking = true
                    uiHandler.removeCallbacks(hideControlsRunnable)
                    tickHaptic(this@apply)
                }

                override fun onScrubbing(positionMs: Int) {
                    elapsedText.text = formatMs(positionMs)
                }

                override fun onStopScrub(positionMs: Int) {
                    isUserSeeking = false
                    val player = exoPlayer
                    if (isPrepared && player != null) {
                        try {
                            player.seekTo(positionMs.toLong())
                        } catch (_: Exception) {}
                    }
                    tickHaptic(this@apply)
                    scheduleAutoHide()
                }
            }
        }

        val bottomMetaRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(4)
            }
        }

        elapsedText = TextView(this).apply {
            text = "00:00"
            setTextColor(COLOR_PARCHMENT)
            textSize = 12f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
        }
        val slashText = TextView(this).apply {
            text = " / "
            setTextColor(COLOR_TAUPE)
            textSize = 11.5f
        }
        totalText = TextView(this).apply {
            text = "00:00"
            setTextColor(COLOR_TAUPE)
            textSize = 12f
            fontFeatureSettings = "tnum"
        }

        val spacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(0, 1, 1f)
        }

        fitFillIcon = CinemaIconView(this, CinemaIcon.FIT, COLOR_PARCHMENT).apply {
            layoutParams = LinearLayout.LayoutParams(dp(15), dp(15)).apply { marginEnd = dp(5) }
        }
        fitFillLabel = TextView(this).apply {
            text = "Fit"
            setTextColor(COLOR_PARCHMENT)
            textSize = 11.5f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        val fitFillBtn = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(radiusDp = 12f)
            setPadding(dp(10), dp(7), dp(12), dp(7))
            contentDescription = "Mode Fit atau Fill"
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(34),
            ).apply {
                marginEnd = dp(8)
            }
            addView(fitFillIcon)
            addView(fitFillLabel)
            attachTactilePress(this)
            setOnClickListener { toggleFitFill() }
        }

        fullscreenIcon = CinemaIconView(this, CinemaIcon.FULLSCREEN, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(16), dp(16), Gravity.CENTER)
        }
        val fullscreenBtn = FrameLayout(this).apply {
            background = buildDoubleBezelPill(radiusDp = 12f)
            contentDescription = "Putar layar penuh"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(34))
            addView(fullscreenIcon)
            attachTactilePress(this)
            setOnClickListener { toggleFullscreenOrientation() }
        }

        bottomMetaRow.addView(elapsedText)
        bottomMetaRow.addView(slashText)
        bottomMetaRow.addView(totalText)
        bottomMetaRow.addView(spacer)
        bottomMetaRow.addView(fitFillBtn)
        bottomMetaRow.addView(fullscreenBtn)

        bottomBar.addView(scrubber)
        bottomBar.addView(bottomMetaRow)
        chromeOverlay.addView(bottomBar)
        rootLayout.addView(chromeOverlay)

        // 8. Lock-Screen Unlock Pill (only visible when locked and user taps screen)
        unlockPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(radiusDp = 999f, borderColor = COLOR_AMBER)
            setPadding(dp(14), dp(10), dp(16), dp(10))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply {
                bottomMargin = dp(28)
            }
            addView(CinemaIconView(context, CinemaIcon.LOCK, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(16), dp(16)).apply { marginEnd = dp(8) }
            })
            addView(TextView(context).apply {
                text = "Buka Kunci"
                setTextColor(COLOR_PARCHMENT)
                textSize = 12.5f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            })
            attachTactilePress(this)
            setOnClickListener { toggleLock() }
        }
        rootLayout.addView(unlockPill)

        setContentView(rootLayout)
        enterImmersiveDark()

        // Start preparing ExoPlayer immediately when URL is known (even before TextureView surface arrives)
        if (currentStreamUrl.isNotEmpty()) {
            prepareExoPlayer(currentStreamUrl)
        }
    }

    private fun setupGestureHandling(target: View) {
        gestureDetector = GestureDetector(
            this,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: MotionEvent): Boolean = true

                override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                    if (isLocked) {
                        showUnlockPillTemporarily()
                    } else {
                        setControlsVisible(!controlsVisible)
                    }
                    return true
                }

                override fun onDoubleTap(e: MotionEvent): Boolean {
                    if (isLocked || !isPrepared) return true
                    val w = target.width.toFloat().coerceAtLeast(1f)
                    val ratio = e.x / w
                    when {
                        ratio < 0.42f -> seekByDelta(-10_000, showSideFeedback = true)
                        ratio > 0.58f -> seekByDelta(10_000, showSideFeedback = true)
                        else -> togglePlayPause()
                    }
                    return true
                }
            },
        )

        val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

        target.setOnTouchListener { _, event ->
            gestureDetector.onTouchEvent(event)
            if (isLocked) return@setOnTouchListener true

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    activeDragMode = 0
                    dragStartX = event.x
                    dragStartY = event.y
                    dragStartBrightness = currentBrightnessNorm()
                    val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                    val curVol = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
                    dragStartVolumeNorm = curVol.toFloat() / maxVol.toFloat()
                    lastHapticStep = -1
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.x - dragStartX
                    val dy = dragStartY - event.y // upward = positive
                    if (activeDragMode == 0 && abs(dy) > touchSlop * 1.4f && abs(dy) > abs(dx) * 1.25f) {
                        val halfW = (target.width / 2f).coerceAtLeast(1f)
                        activeDragMode = if (dragStartX < halfW) 1 else 2
                        tickHaptic(target)
                    }
                    if (activeDragMode != 0) {
                        val dragRange = (target.height * 0.65f).coerceAtLeast(dpf(180f))
                        val deltaNorm = dy / dragRange
                        if (activeDragMode == 1) {
                            val nextB = (dragStartBrightness + deltaNorm).coerceIn(0.02f, 1.0f)
                            window.attributes = window.attributes.apply {
                                screenBrightness = nextB
                            }
                            showGestureHud(isBrightness = true, normValue = nextB)
                            val step = (nextB * 20).roundToInt()
                            if (step != lastHapticStep && (step == 0 || step == 20)) {
                                lastHapticStep = step
                                tickHaptic(target)
                            }
                        } else if (activeDragMode == 2) {
                            val nextV = (dragStartVolumeNorm + deltaNorm).coerceIn(0f, 1f)
                            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                            val targetVol = (nextV * maxVol).roundToInt().coerceIn(0, maxVol)
                            audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, targetVol, 0)
                            showGestureHud(isBrightness = false, normValue = nextV)
                            if (targetVol != lastHapticStep && (targetVol == 0 || targetVol == maxVol)) {
                                lastHapticStep = targetVol
                                tickHaptic(target)
                            }
                        }
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (activeDragMode != 0) {
                        activeDragMode = 0
                        scheduleHideGestureHud()
                    }
                }
            }
            true
        }
    }

    private fun attachDeferredStreamUrl(url: String) {
        val clean = url.trim()
        pendingDeferredUrl = null
        if (clean.isEmpty()) {
            bufferingPill.visibility = View.GONE
            Toast.makeText(this, "Gagal menyiapkan stream video.", Toast.LENGTH_SHORT).show()
            return
        }
        if (currentStreamUrl == clean && exoPlayer != null) return
        currentStreamUrl = clean
        prepareExoPlayer(clean)
    }

    @OptIn(UnstableApi::class)
    private fun prepareExoPlayer(url: String) {
        if (url.isEmpty()) return
        releasePlayer()
        isPrepared = false
        bufferingPill.visibility = View.VISIBLE

        try {
            val httpFactory = DefaultHttpDataSource.Factory()
                .setAllowCrossProtocolRedirects(true)
                .setConnectTimeoutMs(10_000)
                .setReadTimeoutMs(15_000)
                .setDefaultRequestProperties(
                    mapOf(
                        "Connection" to "keep-alive",
                        "Accept" to "*/*",
                    ),
                )

            val loadControl = DefaultLoadControl.Builder()
                .setBufferDurationsMs(
                    /* minBufferMs = */ 15_000,
                    /* maxBufferMs = */ 50_000,
                    /* bufferForPlaybackMs = */ 500,
                    /* bufferForPlaybackAfterRebufferMs = */ 1_500,
                )
                .build()

            val audioAttrs = Media3AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build()

            val player = ExoPlayer.Builder(this)
                .setMediaSourceFactory(DefaultMediaSourceFactory(httpFactory))
                .setLoadControl(loadControl)
                .setAudioAttributes(audioAttrs, /* handleAudioFocus = */ true)
                .build()

            exoPlayer = player
            videoSurface?.let { player.setVideoSurface(it) }

            player.addListener(object : Player.Listener {
                override fun onVideoSizeChanged(videoSize: VideoSize) {
                    if (videoSize.width > 0 && videoSize.height > 0) {
                        videoWidth = videoSize.width
                        videoHeight = videoSize.height
                        updateVideoTransform()
                    }
                }

                override fun onRenderedFirstFrame() {
                    bufferingPill.visibility = View.GONE
                    fadeOutThumbnailPlaceholder()
                }

                override fun onPlaybackStateChanged(playbackState: Int) {
                    when (playbackState) {
                        Player.STATE_BUFFERING -> {
                            bufferingPill.visibility = View.VISIBLE
                        }
                        Player.STATE_READY -> {
                            isPrepared = true
                            bufferingPill.visibility = View.GONE
                            if (pendingSeekMs > 0L) {
                                player.seekTo(pendingSeekMs)
                                pendingSeekMs = -1L
                            }
                            if (speedIndex != 0) {
                                applyPlaybackSpeed(SPEED_STEPS[speedIndex])
                            }
                            isPlayingState = player.isPlaying || player.playWhenReady
                            syncPlayPauseIcon()
                            uiHandler.removeCallbacks(progressPollRunnable)
                            uiHandler.post(progressPollRunnable)
                            scheduleAutoHide()
                        }
                        Player.STATE_ENDED -> {
                            isPlayingState = false
                            syncPlayPauseIcon()
                            setControlsVisible(true)
                        }
                        Player.STATE_IDLE -> {}
                    }
                }

                override fun onIsPlayingChanged(isPlaying: Boolean) {
                    isPlayingState = isPlaying
                    syncPlayPauseIcon()
                    if (isPlaying) {
                        scheduleAutoHide()
                    } else {
                        uiHandler.removeCallbacks(hideControlsRunnable)
                    }
                }

                override fun onPlayerError(error: PlaybackException) {
                    bufferingPill.visibility = View.GONE
                    Toast.makeText(
                        this@VideoStreamActivity,
                        "Gagal memutar stream (${error.errorCodeName}). Coba unduh untuk diputar lokal.",
                        Toast.LENGTH_LONG,
                    ).show()
                }
            })

            player.repeatMode = Player.REPEAT_MODE_OFF
            player.setMediaItem(MediaItem.fromUri(Uri.parse(url)))
            player.playWhenReady = true
            player.prepare()
        } catch (e: Exception) {
            bufferingPill.visibility = View.GONE
            Toast.makeText(this, "Stream error: ${e.message}", Toast.LENGTH_LONG).show()
        }
    }

    private fun fadeOutThumbnailPlaceholder() {
        if (thumbPlaceholder.visibility != View.VISIBLE) return
        thumbPlaceholder.animate().alpha(0f).setDuration(180L).setInterpolator(easeOut)
            .withEndAction { thumbPlaceholder.visibility = View.GONE }
            .start()
    }

    private fun releasePlayer() {
        uiHandler.removeCallbacks(progressPollRunnable)
        try {
            exoPlayer?.let {
                if (isPrepared) {
                    pendingSeekMs = it.currentPosition.coerceAtLeast(0L)
                }
                it.clearVideoSurface()
                it.release()
            }
        } catch (_: Exception) {}
        exoPlayer = null
        isPrepared = false
        isPlayingState = false
    }

    override fun onSurfaceTextureAvailable(surfaceTexture: SurfaceTexture, width: Int, height: Int) {
        videoSurface?.release()
        val surface = Surface(surfaceTexture)
        videoSurface = surface
        val existingPlayer = exoPlayer
        if (existingPlayer != null) {
            existingPlayer.setVideoSurface(surface)
            updateVideoTransform()
            return
        }
        if (currentStreamUrl.isEmpty()) {
            val deferred = pendingDeferredUrl?.trim().orEmpty()
            pendingDeferredUrl = null
            if (deferred.isNotEmpty()) {
                currentStreamUrl = deferred
            }
        }
        if (currentStreamUrl.isNotEmpty()) {
            prepareExoPlayer(currentStreamUrl)
        }
    }

    override fun onSurfaceTextureSizeChanged(surfaceTexture: SurfaceTexture, width: Int, height: Int) {
        updateVideoTransform()
    }

    override fun onSurfaceTextureDestroyed(surfaceTexture: SurfaceTexture): Boolean {
        exoPlayer?.clearVideoSurface(videoSurface)
        videoSurface?.release()
        videoSurface = null
        return true
    }

    override fun onSurfaceTextureUpdated(surfaceTexture: SurfaceTexture) {}

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) enterImmersiveDark()
    }

    override fun onPause() {
        super.onPause()
        uiHandler.removeCallbacks(hideControlsRunnable)
        uiHandler.removeCallbacks(progressPollRunnable)
        try {
            exoPlayer?.let {
                if (isPrepared && it.isPlaying) {
                    it.pause()
                    isPlayingState = false
                    syncPlayPauseIcon()
                }
            }
        } catch (_: Exception) {}
    }

    override fun onResume() {
        super.onResume()
        if (isPrepared) {
            uiHandler.post(progressPollRunnable)
        }
    }

    override fun onDestroy() {
        if (activeInstanceRef?.get() === this) {
            activeInstanceRef = null
        }
        uiHandler.removeCallbacksAndMessages(null)
        releasePlayer()
        videoSurface?.release()
        videoSurface = null
        super.onDestroy()
    }

    // ------------------------------------------------------------------------
    // Custom Qeifry Scrubber: Slim Champagne Amber (#D9A773), Warm Taupe (#8F887E)
    // buffered bar, Warm Parchment (#EDE6DA) thumb, generous touch target.
    // ------------------------------------------------------------------------
    private class QeifryScrubberView(context: Context) : View(context) {
        interface OnSeekListener {
            fun onStartScrub()
            fun onScrubbing(positionMs: Int)
            fun onStopScrub(positionMs: Int)
        }

        var onSeekListener: OnSeekListener? = null

        private var durationMs = 0
        private var positionMs = 0
        private var bufferedFraction = 0f
        private var dragging = false

        private val trackBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_ELEVATED }
        private val bufferedPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_TAUPE }
        private val activePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_AMBER }
        private val thumbPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_PARCHMENT }
        private val thumbRimPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = COLOR_WELL
            style = Paint.Style.STROKE
            strokeWidth = dpf(1.5f)
        }
        private val trackRect = RectF()

        private fun dpf(v: Float): Float = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            v,
            resources.displayMetrics,
        )

        fun setState(positionMs: Int, durationMs: Int, bufferedFraction: Float) {
            if (dragging) return
            this.positionMs = positionMs
            this.durationMs = durationMs
            this.bufferedFraction = bufferedFraction
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val pad = dpf(8f)
            val left = pad
            val right = (width - pad).coerceAtLeast(left + 1f)
            val trackW = right - left
            val cy = height / 2f
            val trackH = if (dragging) dpf(5.5f) else dpf(3.5f)
            val r = trackH / 2f

            // Background track
            trackRect.set(left, cy - r, right, cy + r)
            canvas.drawRoundRect(trackRect, r, r, trackBgPaint)

            // Buffered bar (Warm Taupe)
            val bufX = left + trackW * bufferedFraction.coerceIn(0f, 1f)
            if (bufX > left) {
                trackRect.set(left, cy - r, bufX, cy + r)
                canvas.drawRoundRect(trackRect, r, r, bufferedPaint)
            }

            // Active bar (Champagne Amber)
            val frac = if (durationMs > 0) (positionMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f) else 0f
            val activeX = left + trackW * frac
            if (activeX > left) {
                trackRect.set(left, cy - r, activeX, cy + r)
                canvas.drawRoundRect(trackRect, r, r, activePaint)
            }

            // Warm Parchment thumb
            val thumbR = if (dragging) dpf(8f) else dpf(6f)
            canvas.drawCircle(activeX, cy, thumbR, thumbPaint)
            canvas.drawCircle(activeX, cy, thumbR, thumbRimPaint)
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            if (durationMs <= 0) return false
            val pad = dpf(8f)
            val trackW = (width - pad * 2f).coerceAtLeast(1f)
            val frac = ((event.x - pad) / trackW).coerceIn(0f, 1f)
            val targetMs = (frac * durationMs).roundToInt()

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    parent?.requestDisallowInterceptTouchEvent(true)
                    dragging = true
                    positionMs = targetMs
                    onSeekListener?.onStartScrub()
                    onSeekListener?.onScrubbing(targetMs)
                    invalidate()
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (dragging) {
                        positionMs = targetMs
                        onSeekListener?.onScrubbing(targetMs)
                        invalidate()
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragging) {
                        dragging = false
                        positionMs = targetMs
                        onSeekListener?.onStopScrub(targetMs)
                        invalidate()
                        return true
                    }
                }
            }
            return super.onTouchEvent(event)
        }
    }

    // ------------------------------------------------------------------------
    // Slim Vertical Meter for Brightness / Volume Gesture HUD
    // ------------------------------------------------------------------------
    private class VerticalMeterView(context: Context) : View(context) {
        private var progress = 0.5f
        private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_ELEVATED }
        private val fgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_AMBER }
        private val rect = RectF()

        fun setProgress(value: Float) {
            progress = value.coerceIn(0f, 1f)
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            val r = w / 2f
            rect.set(0f, 0f, w, h)
            canvas.drawRoundRect(rect, r, r, bgPaint)

            val fillH = h * progress
            if (fillH > 0.5f) {
                rect.set(0f, h - fillH, w, h)
                canvas.drawRoundRect(rect, r, r, fgPaint)
            }
        }
    }

    // ------------------------------------------------------------------------
    // Crisp Custom Vector Icons (No legacy blurry android.R.drawable icons)
    // ------------------------------------------------------------------------
    private enum class CinemaIcon {
        BACK, PLAY, PAUSE, REWIND_10, FORWARD_10,
        LOCK, UNLOCK, FIT, FILL, FULLSCREEN, EXIT_FULLSCREEN,
        BRIGHTNESS, VOLUME,
    }

    private class CinemaIconView(
        context: Context,
        private var icon: CinemaIcon,
        tintColor: Int,
    ) : View(context) {
        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = tintColor
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = tintColor
            style = Paint.Style.FILL
        }
        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = tintColor
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
        }

        fun setIcon(next: CinemaIcon) {
            if (icon != next) {
                icon = next
                invalidate()
            }
        }

        fun setTint(color: Int) {
            strokePaint.color = color
            fillPaint.color = color
            textPaint.color = color
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            val s = min(w, h)
            if (s <= 0f) return
            val cx = w / 2f
            val cy = h / 2f
            strokePaint.strokeWidth = max(2f, s * 0.105f)

            when (icon) {
                CinemaIcon.BACK -> {
                    val p = Path().apply {
                        moveTo(cx + s * 0.18f, cy - s * 0.30f)
                        lineTo(cx - s * 0.16f, cy)
                        lineTo(cx + s * 0.18f, cy + s * 0.30f)
                    }
                    canvas.drawPath(p, strokePaint)
                }
                CinemaIcon.PLAY -> {
                    val p = Path().apply {
                        moveTo(cx - s * 0.22f, cy - s * 0.30f)
                        lineTo(cx + s * 0.30f, cy)
                        lineTo(cx - s * 0.22f, cy + s * 0.30f)
                        close()
                    }
                    canvas.drawPath(p, fillPaint)
                }
                CinemaIcon.PAUSE -> {
                    val barW = s * 0.18f
                    val barH = s * 0.56f
                    val gap = s * 0.12f
                    val r = barW * 0.35f
                    canvas.drawRoundRect(
                        RectF(cx - gap / 2f - barW, cy - barH / 2f, cx - gap / 2f, cy + barH / 2f),
                        r, r, fillPaint,
                    )
                    canvas.drawRoundRect(
                        RectF(cx + gap / 2f, cy - barH / 2f, cx + gap / 2f + barW, cy + barH / 2f),
                        r, r, fillPaint,
                    )
                }
                CinemaIcon.REWIND_10 -> {
                    val r = s * 0.36f
                    val oval = RectF(cx - r, cy - r, cx + r, cy + r)
                    canvas.drawArc(oval, -55f, 290f, false, strokePaint)
                    // Arrow tip at top-left
                    val tipX = cx - r * 0.35f
                    val tipY = cy - r * 0.90f
                    val arrow = Path().apply {
                        moveTo(tipX + s * 0.12f, tipY - s * 0.08f)
                        lineTo(tipX - s * 0.06f, tipY + s * 0.04f)
                        lineTo(tipX + s * 0.09f, tipY + s * 0.14f)
                    }
                    canvas.drawPath(arrow, strokePaint)
                    textPaint.textSize = s * 0.36f
                    canvas.drawText("10", cx, cy + s * 0.14f, textPaint)
                }
                CinemaIcon.FORWARD_10 -> {
                    val r = s * 0.36f
                    val oval = RectF(cx - r, cy - r, cx + r, cy + r)
                    canvas.drawArc(oval, 235f, -290f, false, strokePaint)
                    val tipX = cx + r * 0.35f
                    val tipY = cy - r * 0.90f
                    val arrow = Path().apply {
                        moveTo(tipX - s * 0.12f, tipY - s * 0.08f)
                        lineTo(tipX + s * 0.06f, tipY + s * 0.04f)
                        lineTo(tipX - s * 0.09f, tipY + s * 0.14f)
                    }
                    canvas.drawPath(arrow, strokePaint)
                    textPaint.textSize = s * 0.36f
                    canvas.drawText("10", cx, cy + s * 0.14f, textPaint)
                }
                CinemaIcon.LOCK, CinemaIcon.UNLOCK -> {
                    val body = RectF(cx - s * 0.28f, cy - s * 0.04f, cx + s * 0.28f, cy + s * 0.36f)
                    canvas.drawRoundRect(body, s * 0.08f, s * 0.08f, strokePaint)
                    val shackleR = s * 0.17f
                    val shackleOval = RectF(cx - shackleR, cy - s * 0.36f, cx + shackleR, cy - s * 0.02f)
                    if (icon == CinemaIcon.LOCK) {
                        canvas.drawArc(shackleOval, 180f, 180f, false, strokePaint)
                        canvas.drawLine(cx - shackleR, cy - s * 0.19f, cx - shackleR, cy - s * 0.04f, strokePaint)
                        canvas.drawLine(cx + shackleR, cy - s * 0.19f, cx + shackleR, cy - s * 0.04f, strokePaint)
                    } else {
                        canvas.drawArc(shackleOval, 180f, 145f, false, strokePaint)
                        canvas.drawLine(cx - shackleR, cy - s * 0.19f, cx - shackleR, cy - s * 0.04f, strokePaint)
                    }
                }
                CinemaIcon.FIT -> {
                    val box = RectF(cx - s * 0.36f, cy - s * 0.26f, cx + s * 0.36f, cy + s * 0.26f)
                    canvas.drawRoundRect(box, s * 0.08f, s * 0.08f, strokePaint)
                    val inner = RectF(cx - s * 0.18f, cy - s * 0.12f, cx + s * 0.18f, cy + s * 0.12f)
                    canvas.drawRoundRect(inner, s * 0.04f, s * 0.04f, fillPaint)
                }
                CinemaIcon.FILL -> {
                    val box = RectF(cx - s * 0.36f, cy - s * 0.28f, cx + s * 0.36f, cy + s * 0.28f)
                    canvas.drawRoundRect(box, s * 0.08f, s * 0.08f, fillPaint)
                }
                CinemaIcon.FULLSCREEN -> {
                    val d = s * 0.32f
                    val arm = s * 0.16f
                    // 4 outward corners
                    canvas.drawPath(Path().apply {
                        moveTo(cx - d, cy - d + arm); lineTo(cx - d, cy - d); lineTo(cx - d + arm, cy - d)
                        moveTo(cx + d - arm, cy - d); lineTo(cx + d, cy - d); lineTo(cx + d, cy - d + arm)
                        moveTo(cx - d, cy + d - arm); lineTo(cx - d, cy + d); lineTo(cx - d + arm, cy + d)
                        moveTo(cx + d - arm, cy + d); lineTo(cx + d, cy + d); lineTo(cx + d, cy + d - arm)
                    }, strokePaint)
                }
                CinemaIcon.EXIT_FULLSCREEN -> {
                    val d = s * 0.16f
                    val arm = s * 0.16f
                    canvas.drawPath(Path().apply {
                        moveTo(cx - d - arm, cy - d); lineTo(cx - d, cy - d); lineTo(cx - d, cy - d - arm)
                        moveTo(cx + d, cy - d - arm); lineTo(cx + d, cy - d); lineTo(cx + d + arm, cy - d)
                        moveTo(cx - d - arm, cy + d); lineTo(cx - d, cy + d); lineTo(cx - d, cy + d + arm)
                        moveTo(cx + d, cy + d + arm); lineTo(cx + d, cy + d); lineTo(cx + d + arm, cy + d)
                    }, strokePaint)
                }
                CinemaIcon.BRIGHTNESS -> {
                    canvas.drawCircle(cx, cy, s * 0.16f, fillPaint)
                    val r1 = s * 0.26f
                    val r2 = s * 0.38f
                    for (i in 0 until 8) {
                        val rad = Math.toRadians(i * 45.0)
                        canvas.drawLine(
                            cx + (cos(rad) * r1).toFloat(),
                            cy + (sin(rad) * r1).toFloat(),
                            cx + (cos(rad) * r2).toFloat(),
                            cy + (sin(rad) * r2).toFloat(),
                            strokePaint,
                        )
                    }
                }
                CinemaIcon.VOLUME -> {
                    val speaker = Path().apply {
                        moveTo(cx - s * 0.34f, cy - s * 0.12f)
                        lineTo(cx - s * 0.16f, cy - s * 0.12f)
                        lineTo(cx + s * 0.04f, cy - s * 0.28f)
                        lineTo(cx + s * 0.04f, cy + s * 0.28f)
                        lineTo(cx - s * 0.16f, cy + s * 0.12f)
                        lineTo(cx - s * 0.34f, cy + s * 0.12f)
                        close()
                    }
                    canvas.drawPath(speaker, fillPaint)
                    val wave1 = RectF(cx + s * 0.02f, cy - s * 0.18f, cx + s * 0.26f, cy + s * 0.18f)
                    canvas.drawArc(wave1, -55f, 110f, false, strokePaint)
                    val wave2 = RectF(cx + s * 0.06f, cy - s * 0.30f, cx + s * 0.38f, cy + s * 0.30f)
                    canvas.drawArc(wave2, -55f, 110f, false, strokePaint)
                }
            }
        }
    }
}
