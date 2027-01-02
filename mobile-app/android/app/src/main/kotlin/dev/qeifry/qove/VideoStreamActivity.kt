package dev.qeifry.qove

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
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
import android.os.SystemClock
import android.provider.OpenableColumns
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
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes as Media3AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.SeekParameters
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.CaptionStyleCompat
import androidx.media3.ui.SubtitleView
import org.json.JSONArray
import java.io.File
import java.lang.ref.WeakReference
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Qove Native Cinema Video Player (Warm Charcoal Matte + Double-Bezel + Champagne Amber).
 * - Zero stretch before video starts: Media3 AspectRatioFrameLayout + TextureView kept at alpha=0f
 *   until BOTH onVideoSizeChanged (width>0 & height>0) and onRenderedFirstFrame fire.
 * - 100% Material Rounded VectorDrawable icons matching Flutter Icons.*_rounded.
 * - Media3 ExoPlayer with HlsMediaSource (720p/1080p) + ProgressiveMediaSource (Original),
 *   singleton 256MB SimpleCache + CacheDataSource, SeekParameters.CLOSEST_SYNC, ultra-low startup
 *   buffer (120ms/300ms), and optimistic 0ms Play/Pause icon response.
 * - Resolution Switcher (720p / 1080p / Original), Download Original routed to Qove's Downloads tab,
 *   Portrait-only Horizontal Swipe Next/Prev with strict axis-lock, Hold-to-2x Speed,
 *   Resume Playback Position (SharedPreferences, >95% auto-clear), and Auto Subtitle (.srt/.vtt) + CC toggle.
 */
@OptIn(UnstableApi::class)
class VideoStreamActivity : Activity(), TextureView.SurfaceTextureListener {

    data class VideoPlaylistItem(
        val title: String,
        val filePath: String,
        val url: String,
        val originalUrl: String,
        val hlsBaseUrl: String,
        val subtitleUrl: String,
        val defaultQuality: String,
    )

    companion object {
        const val EXTRA_URL = "stream_url"
        const val EXTRA_TITLE = "stream_title"
        const val EXTRA_FILE_PATH = "stream_file_path"
        const val EXTRA_ORIGINAL_URL = "stream_original_url"
        const val EXTRA_HLS_BASE_URL = "stream_hls_base_url"
        const val EXTRA_SUBTITLE_URL = "stream_subtitle_url"
        const val EXTRA_DEFAULT_QUALITY = "stream_default_quality"
        const val EXTRA_PLAYLIST_JSON = "stream_playlist_json"
        const val EXTRA_CURRENT_INDEX = "stream_current_index"

        private const val QUALITY_720P = "720p"
        private const val QUALITY_1080P = "1080p"
        private const val QUALITY_ORIGINAL = "original"

        private const val AUTO_HIDE_MS = 3000L
        private const val PROGRESS_POLL_MS = 200L
        private const val HOLD_2X_DELAY_MS = 280L
        private const val VIDEO_CACHE_BYTES = 256L * 1024L * 1024L
        private const val RESUME_PREFS_NAME = "qove_video_resume_prefs"
        private const val SUBTITLE_PREFS_NAME = "qove_subtitle_style_prefs"
        private const val REQ_PICK_SUBTITLE = 9041
        private val SPEED_STEPS = floatArrayOf(1.0f, 1.25f, 1.5f, 2.0f)

        // Subtitle Style Presets (Qeifry Warm Editorial Palette)
        private val SUB_COLOR_VALUES = intArrayOf(
            Color.parseColor("#EDE6DA"), // Warm Parchment (default)
            Color.parseColor("#D9A773"), // Champagne Amber
            Color.parseColor("#FFFFFF"), // White
            Color.parseColor("#E6C973"), // Muted Yellow
        )
        private val SUB_COLOR_LABELS = arrayOf("Parchment", "Amber", "White", "Yellow")
        private val SUB_EDGE_LABELS = arrayOf("Shadow", "Outline", "Soft Box", "Solid Box", "None")
        private val SUB_FONT_LABELS = arrayOf("Sans", "Medium", "Serif", "Mono")
        private val SUB_SIZE_LABELS = arrayOf("S", "M", "L", "XL")
        private val SUB_SIZE_SP = floatArrayOf(15f, 19f, 23f, 27f)
        private const val SUB_MARGIN_MIN = 0.04f
        private const val SUB_MARGIN_MAX = 0.24f
        private const val SUB_MARGIN_DEFAULT = 0.08f
        private val COLOR_SUBTITLE_SOFT_BOX = Color.argb(184, 21, 20, 19) // rgba(21, 20, 19, 0.72)
        private val COLOR_SUBTITLE_SOLID_BOX = Color.parseColor("#151413")
        private val COLOR_SUBTITLE_SHADOW = Color.argb(215, 18, 16, 14)
        private val COLOR_SUBTITLE_OUTLINE = Color.argb(235, 15, 14, 13)

        // Qeifry Warm Charcoal Matte Palette (Zero Glassy Blur, Zero Neon)
        private val COLOR_CANVAS = Color.parseColor("#0F0E0D")
        private val COLOR_WELL = Color.parseColor("#151413")
        private val COLOR_SURFACE = Color.parseColor("#262523")
        private val COLOR_SURFACE_LIT_TOP = Color.parseColor("#2C2A28")
        private val COLOR_SURFACE_SHADE_BOT = Color.parseColor("#22211F")
        private val COLOR_ELEVATED = Color.parseColor("#2E2D2B")
        private val COLOR_ELEVATED_TOP = Color.parseColor("#33312E")
        private val COLOR_ELEVATED_BOT = Color.parseColor("#242321")
        private val COLOR_BORDER = Color.parseColor("#3A3835")
        private val COLOR_AMBER = Color.parseColor("#D9A773")
        private val COLOR_AMBER_SOFT = Color.argb(38, 217, 167, 115)
        private val COLOR_PARCHMENT = Color.parseColor("#EDE6DA")
        private val COLOR_TAUPE = Color.parseColor("#8F887E")
        private val COLOR_SUBTITLE_BG = Color.parseColor("#CC1C1B1A")
        private val COLOR_CENTER_CONTROL_BG = Color.parseColor("#CC1C1B1A") // 80% opacity warm charcoal
        private val COLOR_BARRIER = Color.argb(170, 12, 11, 10)

        @Volatile
        private var sharedVideoCache: SimpleCache? = null

        @Synchronized
        private fun getOrCreateVideoCache(context: Context): SimpleCache {
            sharedVideoCache?.let { return it }
            val appCtx = context.applicationContext
            val cacheDir = File(appCtx.cacheDir, "qove_video_cache")
            if (!cacheDir.exists()) {
                cacheDir.mkdirs()
            }
            val evictor = LeastRecentlyUsedCacheEvictor(VIDEO_CACHE_BYTES)
            val dbProvider = StandaloneDatabaseProvider(appCtx)
            return SimpleCache(cacheDir, evictor, dbProvider).also {
                sharedVideoCache = it
            }
        }

        @Volatile
        private var pendingDeferredUrl: String? = null

        @Volatile
        private var pendingDeferredOriginalUrl: String? = null

        @Volatile
        private var pendingDeferredHlsBaseUrl: String? = null

        @Volatile
        private var pendingDeferredSubtitleUrl: String? = null

        @Volatile
        private var pendingDeferredQuality: String? = null

        // Static handoff avoids Binder 1MB TransactionTooLargeException while guaranteeing 0ms launch.
        @Volatile
        var pendingThumbnailBytes: ByteArray? = null
            set(value) {
                field = value
                pendingDeferredUrl = null
                pendingDeferredOriginalUrl = null
                pendingDeferredHlsBaseUrl = null
                pendingDeferredSubtitleUrl = null
                pendingDeferredQuality = null
            }

        @Volatile
        var pendingPlaylistJson: String? = null

        @Volatile
        private var activeInstanceRef: WeakReference<VideoStreamActivity>? = null

        fun attachStreamUrlIfActive(
            url: String,
            originalUrl: String? = null,
            hlsBaseUrl: String? = null,
            subtitleUrl: String? = null,
            defaultQuality: String? = null,
        ) {
            val clean = url.trim()
            pendingDeferredUrl = clean
            pendingDeferredOriginalUrl = originalUrl?.trim()
            pendingDeferredHlsBaseUrl = hlsBaseUrl?.trim()
            pendingDeferredSubtitleUrl = subtitleUrl?.trim()
            pendingDeferredQuality = defaultQuality?.trim()
            val act = activeInstanceRef?.get() ?: return
            act.runOnUiThread {
                act.attachDeferredStreamUrl(
                    url = clean,
                    originalUrl = originalUrl?.trim(),
                    hlsBaseUrl = hlsBaseUrl?.trim(),
                    subtitleUrl = subtitleUrl?.trim(),
                    defaultQuality = defaultQuality?.trim(),
                )
            }
        }
    }

    // Video & subtitle surfaces
    private lateinit var rootLayout: FrameLayout
    private lateinit var aspectRatioFrameLayout: AspectRatioFrameLayout
    private lateinit var textureView: TextureView
    private lateinit var thumbPlaceholder: ImageView
    private lateinit var subtitleView: SubtitleView

    // Chrome overlays
    private lateinit var chromeOverlay: FrameLayout
    private lateinit var topBar: LinearLayout
    private lateinit var titleTv: TextView
    private lateinit var qualityChip: LinearLayout
    private lateinit var qualityChipIcon: ImageView
    private lateinit var qualityChipLabel: TextView
    private lateinit var downloadBtn: FrameLayout
    private lateinit var speedChip: TextView
    private lateinit var lockIconView: ImageView

    private lateinit var centerControls: LinearLayout
    private lateinit var prevVideoBtn: FrameLayout
    private lateinit var prevVideoIcon: ImageView
    private lateinit var playPauseBtn: FrameLayout
    private lateinit var playPauseIconView: ImageView
    private lateinit var nextVideoBtn: FrameLayout
    private lateinit var nextVideoIcon: ImageView

    private lateinit var bottomBar: LinearLayout
    private lateinit var scrubber: QeifryScrubberView
    private lateinit var elapsedText: TextView
    private lateinit var totalText: TextView
    private lateinit var ccBtn: FrameLayout
    private lateinit var ccIconView: ImageView
    private lateinit var fitFillLabel: TextView
    private lateinit var fitFillIcon: ImageView
    private lateinit var fullscreenIcon: ImageView

    // Floating HUDs & overlays
    private lateinit var unlockPill: LinearLayout
    private lateinit var bufferingPill: LinearLayout
    private lateinit var hold2xPill: LinearLayout
    private lateinit var swipeNavPill: LinearLayout
    private lateinit var swipeNavIcon: ImageView
    private lateinit var swipeNavDirection: TextView
    private lateinit var swipeNavTitle: TextView
    private lateinit var matteToastPill: LinearLayout
    private lateinit var matteToastLabel: TextView
    private lateinit var matteToastActionBtn: TextView
    private lateinit var qualityModalScrim: FrameLayout
    private lateinit var qualityModalCard: LinearLayout
    private lateinit var qualityOptionsContainer: LinearLayout
    private lateinit var subtitleModalScrim: FrameLayout
    private lateinit var subtitleModalCard: LinearLayout
    private lateinit var subtitleModalContent: LinearLayout
    private var subtitlePreviewText: TextView? = null
    private var subtitleMarginValueLabel: TextView? = null
    private var subtitleOffsetValueLabel: TextView? = null

    // Double-tap seek feedback overlays
    private lateinit var leftSeekFeedback: LinearLayout
    private lateinit var leftSeekLabel: TextView
    private lateinit var rightSeekFeedback: LinearLayout
    private lateinit var rightSeekLabel: TextView

    // Vertical gesture HUD (left = Brightness, right = Volume)
    private lateinit var gestureHud: LinearLayout
    private lateinit var gestureHudIcon: ImageView
    private lateinit var gestureHudBar: VerticalMeterView
    private lateinit var gestureHudValue: TextView

    // Playback state
    private var exoPlayer: ExoPlayer? = null
    private var videoSurface: Surface? = null
    private var playlist: MutableList<VideoPlaylistItem> = mutableListOf()
    private var currentIndex: Int = 0
    private var currentStreamUrl: String = ""
    private var currentQuality: String = QUALITY_720P
    private var activeSubtitleMimeType: String? = null
    private var subtitlesEnabled: Boolean = true
    private var hasAutoFallenBackToOriginal: Boolean = false

    // Custom Subtitle Loader, Style Editor & Sync Offset state
    private var customSubtitleFile: File? = null
    private var customSubtitleDisplayName: String? = null
    private var customSubtitleMimeType: String? = null
    private var remoteSubtitleCachedFile: File? = null
    private var remoteSubtitleCachedUrl: String? = null
    private var shiftedSubtitleTempFile: File? = null
    private var subtitleOffsetMs: Long = 0L
    private var wasPlayingBeforeSubtitlePicker: Boolean = false
    private var subColorIdx: Int = 0
    private var subEdgeIdx: Int = 0
    private var subFontIdx: Int = 0
    private var subBold: Boolean = false
    private var subSizeIdx: Int = 1
    private var subBottomMargin: Float = SUB_MARGIN_DEFAULT
    private var subOffsetYFraction: Float = 0f

    // Direct Draggable Subtitle slow-smooth inertia state (0% CPU when idle)
    private var subDragStartTransY: Float = 0f
    private var subDragCurrentY: Float = 0f
    private var subDragTargetY: Float = 0f
    private var subDragVelocityY: Float = 0f
    private var subDragLastMoveY: Float = 0f
    private var subDragLastMoveMs: Long = 0L
    private var subInertiaRunning: Boolean = false
    private var subDefaultDetentFired: Boolean = false
    private val subInertiaFrameRunnable = object : Runnable {
        override fun run() {
            if (!subInertiaRunning) return
            val factor = if (activeDragMode == 4) 0.22f else 0.13f
            val delta = subDragTargetY - subDragCurrentY
            if (activeDragMode != 4 && abs(delta) < 0.6f) {
                subDragCurrentY = subDragTargetY
                subtitleView.translationY = subDragCurrentY
                subInertiaRunning = false
                persistSubtitleOffsetY()
                return
            }
            subDragCurrentY += delta * factor
            subtitleView.translationY = subDragCurrentY
            subtitleView.postOnAnimation(this)
        }
    }

    // Reveal gate: BOTH onVideoSizeChanged (w>0, h>0) AND onRenderedFirstFrame must fire
    private var hasValidVideoSize = false
    private var hasRenderedFirstFrame = false

    private val uiHandler = Handler(Looper.getMainLooper())
    private val easeOut = DecelerateInterpolator(1.8f)

    private var controlsVisible = true
    private var isLocked = false
    private var isUserSeeking = false
    private var isPrepared = false
    private var isPlayingState = false
    private var lastOptimisticToggleMs = 0L
    private var isFillMode = false
    private var isLandscapeLocked = false
    private var speedIndex = 0
    private var bufferedPercent = 0
    private var pendingSeekMs = -1L
    private var activeLoadToken = 0

    // Hold-to-2x state
    private var isHold2xActive = false
    private var preHoldSpeed = 1.0f
    private var suppressNextSingleTap = false
    private val hold2xRunnable = Runnable {
        activateHold2xSpeed()
    }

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
    private val hideMatteToastRunnable = Runnable {
        matteToastPill.animate().alpha(0f).scaleX(0.95f).scaleY(0.95f).setDuration(180L)
            .setInterpolator(easeOut)
            .withEndAction { matteToastPill.visibility = View.GONE }
            .start()
    }

    // Gesture state with strict axis-lock
    private lateinit var gestureDetector: GestureDetector
    private var touchSlop = 16
    private var activePointerId = MotionEvent.INVALID_POINTER_ID
    private var activeDragMode = 0 // 0 = none, 1 = brightness (L), 2 = volume (R), 3 = portrait video swipe
    private var dragStartX = 0f
    private var dragStartY = 0f
    private var dragStartTimeMs = 0L
    private var dragStartBrightness = 0.5f
    private var dragStartVolumeNorm = 0.5f
    private var lastHapticStep = -1
    private var swipeThresholdCrossed = false

    private val hideControlsRunnable = Runnable {
        if (isPrepared && isPlayingState && !isUserSeeking && !isLocked &&
            activeDragMode == 0 && qualityModalScrim.visibility != View.VISIBLE &&
            subtitleModalScrim.visibility != View.VISIBLE
        ) {
            setControlsVisible(false)
        }
    }

    private val progressPollRunnable = object : Runnable {
        override fun run() {
            val player = exoPlayer
            if (player != null && !isUserSeeking) {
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
                    val sinceOptimistic = SystemClock.elapsedRealtime() - lastOptimisticToggleMs
                    if (sinceOptimistic > 250L && isPrepared) {
                        isPlayingState = player.playWhenReady && player.playbackState != Player.STATE_ENDED
                    }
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

    private fun isPortraitMode(): Boolean {
        return resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT
    }

    private fun currentItem(): VideoPlaylistItem {
        if (playlist.isEmpty()) {
            return VideoPlaylistItem(
                title = "PC Video",
                filePath = "",
                url = currentStreamUrl,
                originalUrl = currentStreamUrl,
                hlsBaseUrl = "",
                subtitleUrl = "",
                defaultQuality = QUALITY_ORIGINAL,
            )
        }
        return playlist[currentIndex.coerceIn(0, playlist.lastIndex)]
    }

    private fun buildDoubleBezelPill(
        radiusDp: Float = 14f,
        topLitColor: Int = COLOR_SURFACE_LIT_TOP,
        midColor: Int = COLOR_SURFACE,
        botShadeColor: Int = COLOR_SURFACE_SHADE_BOT,
        wellFill: Int = COLOR_WELL,
        borderColor: Int = COLOR_BORDER,
        insetDp: Int = 2,
    ): Drawable {
        val outer = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpf(radiusDp)
            setColor(wellFill)
            setStroke(dp(1).coerceAtLeast(1), borderColor)
        }
        val inner = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(topLitColor, midColor, botShadeColor),
        ).apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpf((radiusDp - insetDp.toFloat()).coerceAtLeast(4f))
        }
        val inset = dp(insetDp)
        return LayerDrawable(arrayOf(outer, inner)).apply {
            setLayerInset(1, inset, inset, inset, inset)
        }
    }

    private fun buildDoubleBezelCircle(
        topLitColor: Int = COLOR_SURFACE_LIT_TOP,
        midColor: Int = COLOR_SURFACE,
        botShadeColor: Int = COLOR_SURFACE_SHADE_BOT,
        wellFill: Int = COLOR_WELL,
        borderColor: Int = COLOR_BORDER,
    ): Drawable {
        val outer = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(wellFill)
            setStroke(dp(1).coerceAtLeast(1), borderColor)
        }
        val inner = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(topLitColor, midColor, botShadeColor),
        ).apply {
            shape = GradientDrawable.OVAL
        }
        val inset = dp(2)
        return LayerDrawable(arrayOf(outer, inner)).apply {
            setLayerInset(1, inset, inset, inset, inset)
        }
    }

    private fun buildTranslucentCenterControlCircle(): Drawable {
        return GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(COLOR_CENTER_CONTROL_BG)
        }
    }

    private fun createVectorIcon(resId: Int, tintColor: Int): ImageView {
        return ImageView(this).apply {
            setImageResource(resId)
            scaleType = ImageView.ScaleType.FIT_CENTER
            imageTintList = ColorStateList.valueOf(tintColor)
        }
    }

    private fun ImageView.setVectorIcon(resId: Int, tintColor: Int? = null) {
        setImageResource(resId)
        if (tintColor != null) {
            imageTintList = ColorStateList.valueOf(tintColor)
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

    private fun showMatteToast(
        message: String,
        durationMs: Long = 2200L,
        actionLabel: String? = null,
        actionContentDescription: String? = null,
        onAction: (() -> Unit)? = null,
    ) {
        uiHandler.removeCallbacks(hideMatteToastRunnable)
        matteToastLabel.text = message
        val hasAction = !actionLabel.isNullOrEmpty() && onAction != null
        matteToastPill.background = buildDoubleBezelPill(
            radiusDp = 16f,
            topLitColor = COLOR_ELEVATED_TOP,
            midColor = COLOR_ELEVATED,
            botShadeColor = COLOR_ELEVATED_BOT,
            borderColor = if (hasAction) Color.argb(125, 217, 167, 115) else COLOR_BORDER,
            insetDp = 3,
        )
        if (hasAction) {
            matteToastActionBtn.text = actionLabel
            matteToastActionBtn.contentDescription = actionContentDescription ?: actionLabel
            matteToastActionBtn.visibility = View.VISIBLE
            matteToastActionBtn.setOnClickListener {
                uiHandler.removeCallbacks(hideMatteToastRunnable)
                onAction.invoke()
            }
        } else {
            matteToastActionBtn.visibility = View.GONE
            matteToastActionBtn.setOnClickListener(null)
        }
        if (matteToastPill.visibility != View.VISIBLE) {
            matteToastPill.visibility = View.VISIBLE
            matteToastPill.alpha = 0f
            matteToastPill.scaleX = 0.95f
            matteToastPill.scaleY = 0.95f
        }
        matteToastPill.animate().alpha(1f).scaleX(1f).scaleY(1f)
            .setDuration(160L).setInterpolator(easeOut).start()
        uiHandler.postDelayed(hideMatteToastRunnable, durationMs)
    }

    private fun syncPlayPauseIcon() {
        playPauseIconView.setVectorIcon(
            if (isPlayingState) R.drawable.ic_qove_pause else R.drawable.ic_qove_play_arrow,
            COLOR_AMBER,
        )
        playPauseBtn.contentDescription = if (isPlayingState) "Pause" else "Play"
    }

    private fun syncPlaylistControls() {
        val showNav = playlist.size > 1
        val hasPrev = currentIndex > 0
        val hasNext = currentIndex < playlist.lastIndex

        prevVideoBtn.visibility = if (showNav) View.VISIBLE else View.GONE
        nextVideoBtn.visibility = if (showNav) View.VISIBLE else View.GONE

        prevVideoBtn.isEnabled = hasPrev
        prevVideoBtn.alpha = if (hasPrev) 1f else 0.35f
        prevVideoIcon.imageTintList = ColorStateList.valueOf(if (hasPrev) COLOR_PARCHMENT else COLOR_TAUPE)

        nextVideoBtn.isEnabled = hasNext
        nextVideoBtn.alpha = if (hasNext) 1f else 0.35f
        nextVideoIcon.imageTintList = ColorStateList.valueOf(if (hasNext) COLOR_PARCHMENT else COLOR_TAUPE)
    }

    private fun syncQualityChip() {
        val label = when (currentQuality) {
            QUALITY_720P -> "720p"
            QUALITY_1080P -> "1080p"
            else -> "Original"
        }
        qualityChipLabel.text = label
        val isAccent = currentQuality != QUALITY_720P && currentItem().hlsBaseUrl.isNotEmpty()
        val tint = if (isAccent) COLOR_AMBER else COLOR_PARCHMENT
        qualityChipLabel.setTextColor(tint)
        qualityChipIcon.imageTintList = ColorStateList.valueOf(tint)
    }

    private fun hasAnySubtitle(): Boolean {
        return customSubtitleFile != null || currentItem().subtitleUrl.isNotEmpty()
    }

    private fun activeSubtitleLabel(): String {
        val customName = customSubtitleDisplayName
        if (customSubtitleFile != null && !customName.isNullOrEmpty()) {
            return customName
        }
        if (currentItem().subtitleUrl.isNotEmpty()) {
            return "PC sidecar subtitle"
        }
        return "No subtitle loaded"
    }

    private fun syncSubtitleUi() {
        val hasSubtitle = hasAnySubtitle()
        val active = hasSubtitle && subtitlesEnabled
        subtitleView.visibility = if (active) View.VISIBLE else View.GONE
        val tint = when {
            active -> COLOR_AMBER
            hasSubtitle -> COLOR_PARCHMENT
            else -> COLOR_PARCHMENT
        }
        ccBtn.alpha = 1f
        ccIconView.imageTintList = ColorStateList.valueOf(tint)
        exoPlayer?.let { player ->
            val builder = player.trackSelectionParameters.buildUpon()
            builder.setTrackTypeDisabled(C.TRACK_TYPE_TEXT, !active)
            player.trackSelectionParameters = builder.build()
        }
    }

    private fun scheduleAutoHide() {
        uiHandler.removeCallbacks(hideControlsRunnable)
        if (controlsVisible && isPrepared && isPlayingState && !isUserSeeking && !isLocked &&
            qualityModalScrim.visibility != View.VISIBLE &&
            subtitleModalScrim.visibility != View.VISIBLE
        ) {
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
        lockIconView.setVectorIcon(
            if (isLocked) R.drawable.ic_qove_lock else R.drawable.ic_qove_lock_open,
            if (isLocked) COLOR_AMBER else COLOR_PARCHMENT,
        )
        if (isLocked) {
            dismissQualityModal()
            dismissSubtitleModal()
            if (isHold2xActive) releaseHold2xSpeed()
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
        return when (speed) {
            1.0f -> "1x"
            2.0f -> "2x"
            else -> "${speed}x"
        }
    }

    private fun applyPlaybackSpeed(speed: Float) {
        val player = exoPlayer ?: return
        try {
            player.playbackParameters = PlaybackParameters(speed)
        } catch (_: Exception) {}
    }

    private fun activateHold2xSpeed() {
        if (isLocked || activeDragMode != 0 || exoPlayer == null ||
            qualityModalScrim.visibility == View.VISIBLE ||
            subtitleModalScrim.visibility == View.VISIBLE
        ) {
            return
        }
        preHoldSpeed = SPEED_STEPS[speedIndex]
        isHold2xActive = true
        suppressNextSingleTap = true
        applyPlaybackSpeed(2.0f)
        tickHaptic(rootLayout, strong = true)
        hold2xPill.visibility = View.VISIBLE
        hold2xPill.alpha = 0f
        hold2xPill.scaleX = 0.95f
        hold2xPill.scaleY = 0.95f
        hold2xPill.animate().alpha(1f).scaleX(1f).scaleY(1f)
            .setDuration(140L).setInterpolator(easeOut).start()
    }

    private fun releaseHold2xSpeed() {
        uiHandler.removeCallbacks(hold2xRunnable)
        if (!isHold2xActive) return
        isHold2xActive = false
        applyPlaybackSpeed(preHoldSpeed)
        hold2xPill.animate().alpha(0f).scaleX(0.95f).scaleY(0.95f)
            .setDuration(150L).setInterpolator(easeOut)
            .withEndAction { hold2xPill.visibility = View.GONE }
            .start()
    }

    private fun seekByDelta(deltaMs: Int, showSideFeedback: Boolean = false) {
        val player = exoPlayer ?: return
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

    /**
     * Optimistic 0ms UI update on Play/Pause tap: flip icon immediately BEFORE ExoPlayer callback!
     */
    private fun togglePlayPause() {
        val player = exoPlayer ?: return
        tickHaptic(playPauseBtn, strong = true)
        try {
            val ended = player.playbackState == Player.STATE_ENDED
            val nextPlaying = if (ended) true else !isPlayingState
            // 0ms optimistic UI flip before player state callback
            isPlayingState = nextPlaying
            lastOptimisticToggleMs = SystemClock.elapsedRealtime()
            syncPlayPauseIcon()

            if (ended) {
                player.seekTo(0L)
                player.play()
                scheduleAutoHide()
            } else if (nextPlaying) {
                player.play()
                scheduleAutoHide()
            } else {
                player.pause()
                uiHandler.removeCallbacks(hideControlsRunnable)
            }
        } catch (_: Exception) {}
    }

    private fun toggleFitFill() {
        isFillMode = !isFillMode
        tickHaptic(rootLayout)
        aspectRatioFrameLayout.resizeMode = if (isFillMode) {
            AspectRatioFrameLayout.RESIZE_MODE_ZOOM
        } else {
            AspectRatioFrameLayout.RESIZE_MODE_FIT
        }
        fitFillLabel.text = if (isFillMode) "Fill" else "Fit"
        val tint = if (isFillMode) COLOR_AMBER else COLOR_PARCHMENT
        fitFillLabel.setTextColor(tint)
        fitFillIcon.imageTintList = ColorStateList.valueOf(tint)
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
        syncFullscreenIcon()
        scheduleAutoHide()
    }

    private fun syncFullscreenIcon() {
        val inLandscape = isLandscapeLocked || !isPortraitMode()
        fullscreenIcon.setVectorIcon(
            if (inLandscape) R.drawable.ic_qove_fullscreen_exit else R.drawable.ic_qove_fullscreen,
            if (isLandscapeLocked) COLOR_AMBER else COLOR_PARCHMENT,
        )
    }

    // ------------------------------------------------------------------------
    // Custom Subtitle Loader, Style Editor & Sync Offset (Warm Charcoal Matte)
    // ------------------------------------------------------------------------
    private fun getSubtitleCacheDir(): File {
        val dir = File(cacheDir, "qove_subtitles")
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    private fun loadSubtitleStylePrefs() {
        val prefs = getSharedPreferences(SUBTITLE_PREFS_NAME, Context.MODE_PRIVATE)
        subColorIdx = prefs.getInt("sub_color", 0).coerceIn(0, SUB_COLOR_VALUES.lastIndex)
        subEdgeIdx = prefs.getInt("sub_edge", 0).coerceIn(0, SUB_EDGE_LABELS.lastIndex)
        subFontIdx = prefs.getInt("sub_font", 0).coerceIn(0, SUB_FONT_LABELS.lastIndex)
        subBold = prefs.getBoolean("sub_bold", false)
        subSizeIdx = prefs.getInt("sub_size", 1).coerceIn(0, SUB_SIZE_SP.lastIndex)
        subBottomMargin = prefs.getFloat("sub_bottom_margin", SUB_MARGIN_DEFAULT)
            .coerceIn(SUB_MARGIN_MIN, SUB_MARGIN_MAX)
        subOffsetYFraction = prefs.getFloat("sub_offset_y_frac", 0f).coerceIn(-0.72f, 0.20f)
    }

    private fun saveSubtitleStylePrefs() {
        val prefs = getSharedPreferences(SUBTITLE_PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putInt("sub_color", subColorIdx)
            .putInt("sub_edge", subEdgeIdx)
            .putInt("sub_font", subFontIdx)
            .putBoolean("sub_bold", subBold)
            .putInt("sub_size", subSizeIdx)
            .putFloat("sub_bottom_margin", subBottomMargin)
            .putFloat("sub_offset_y_frac", subOffsetYFraction)
            .apply()
    }

    private fun clampSubtitleTranslationY(rawY: Float): Float {
        val h = rootLayout.height.toFloat().coerceAtLeast(dpf(320f))
        val minY = -h * 0.72f
        val maxY = h * 0.16f
        return rawY.coerceIn(minY, maxY)
    }

    private fun applyPersistedSubtitleTranslationY() {
        val h = rootLayout.height.toFloat()
        if (h <= 0f) return
        val y = clampSubtitleTranslationY(subOffsetYFraction * h)
        subDragCurrentY = y
        subDragTargetY = y
        subtitleView.translationY = y
    }

    private fun persistSubtitleOffsetY() {
        val h = rootLayout.height.toFloat()
        if (h <= 0f) return
        subOffsetYFraction = (subDragCurrentY / h).coerceIn(-0.72f, 0.20f)
        saveSubtitleStylePrefs()
    }

    private fun startSubtitleInertiaLoop() {
        if (!subInertiaRunning) {
            subInertiaRunning = true
            subtitleView.postOnAnimation(subInertiaFrameRunnable)
        }
    }

    private fun isTouchInSubtitleBand(target: View, x: Float, y: Float): Boolean {
        if (!hasAnySubtitle() || !subtitlesEnabled) return false
        val w = target.width.toFloat().coerceAtLeast(1f)
        val h = target.height.toFloat().coerceAtLeast(1f)
        if (x < w * 0.14f || x > w * 0.86f) return false
        if (controlsVisible && y > h - dpf(72f)) return false
        val baselineY = h * (1f - subBottomMargin) - dpf(28f)
        val subCenterY = baselineY + subtitleView.translationY
        return abs(y - subCenterY) <= dpf(48f)
    }

    private fun resetSubtitlePosition() {
        subInertiaRunning = false
        subBottomMargin = SUB_MARGIN_DEFAULT
        subOffsetYFraction = 0f
        subDragTargetY = 0f
        saveSubtitleStylePrefs()
        subtitleView.setBottomPaddingFraction(subBottomMargin)
        subtitleView.animate()
            .translationY(0f)
            .setDuration(260L)
            .setInterpolator(DecelerateInterpolator(2.0f))
            .withEndAction {
                subDragCurrentY = 0f
                subDragTargetY = 0f
            }
            .start()
    }

    private fun resolveSubtitleTypeface(): Typeface {
        val style = if (subBold) Typeface.BOLD else Typeface.NORMAL
        return when (subFontIdx) {
            1 -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    Typeface.create(Typeface.SANS_SERIF, if (subBold) 700 else 500, false)
                } else {
                    Typeface.create("sans-serif-medium", style)
                }
            }
            2 -> Typeface.create(Typeface.SERIF, style)
            3 -> Typeface.create(Typeface.MONOSPACE, style)
            else -> Typeface.create(Typeface.SANS_SERIF, style)
        }
    }

    private fun applySubtitleStyle() {
        val fgColor = SUB_COLOR_VALUES[subColorIdx.coerceIn(0, SUB_COLOR_VALUES.lastIndex)]
        val bgColor: Int
        val edgeType: Int
        val edgeColor: Int
        when (subEdgeIdx) {
            0 -> { // Shadow (default)
                bgColor = Color.TRANSPARENT
                edgeType = CaptionStyleCompat.EDGE_TYPE_DROP_SHADOW
                edgeColor = COLOR_SUBTITLE_SHADOW
            }
            1 -> { // Outline
                bgColor = Color.TRANSPARENT
                edgeType = CaptionStyleCompat.EDGE_TYPE_OUTLINE
                edgeColor = COLOR_SUBTITLE_OUTLINE
            }
            2 -> { // Soft Box
                bgColor = COLOR_SUBTITLE_SOFT_BOX
                edgeType = CaptionStyleCompat.EDGE_TYPE_NONE
                edgeColor = Color.TRANSPARENT
            }
            3 -> { // Solid Box
                bgColor = COLOR_SUBTITLE_SOLID_BOX
                edgeType = CaptionStyleCompat.EDGE_TYPE_NONE
                edgeColor = Color.TRANSPARENT
            }
            else -> { // None
                bgColor = Color.TRANSPARENT
                edgeType = CaptionStyleCompat.EDGE_TYPE_NONE
                edgeColor = Color.TRANSPARENT
            }
        }
        val tf = resolveSubtitleTypeface()
        val sizeSp = SUB_SIZE_SP[subSizeIdx.coerceIn(0, SUB_SIZE_SP.lastIndex)]

        subtitleView.setApplyEmbeddedStyles(false)
        subtitleView.setApplyEmbeddedFontSizes(false)
        subtitleView.setStyle(
            CaptionStyleCompat(
                fgColor,
                bgColor,
                Color.TRANSPARENT,
                edgeType,
                edgeColor,
                tf,
            ),
        )
        subtitleView.setFixedTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        subtitleView.setBottomPaddingFraction(subBottomMargin)
        updateSubtitlePreviewView()
    }

    private fun updateSubtitlePreviewView() {
        val preview = subtitlePreviewText ?: return
        val fgColor = SUB_COLOR_VALUES[subColorIdx.coerceIn(0, SUB_COLOR_VALUES.lastIndex)]
        val sizeSp = (SUB_SIZE_SP[subSizeIdx.coerceIn(0, SUB_SIZE_SP.lastIndex)] * 0.78f).coerceIn(12f, 22f)
        preview.setTextColor(fgColor)
        preview.typeface = resolveSubtitleTypeface()
        preview.textSize = sizeSp
        when (subEdgeIdx) {
            0 -> {
                preview.background = null
                preview.setShadowLayer(dpf(3f), 0f, dpf(1.5f), COLOR_SUBTITLE_SHADOW)
            }
            1 -> {
                preview.background = null
                preview.setShadowLayer(dpf(2f), 0f, 0f, COLOR_SUBTITLE_OUTLINE)
            }
            2 -> {
                preview.setShadowLayer(0f, 0f, 0f, Color.TRANSPARENT)
                preview.background = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    cornerRadius = dpf(6f)
                    setColor(COLOR_SUBTITLE_SOFT_BOX)
                }
            }
            3 -> {
                preview.setShadowLayer(0f, 0f, 0f, Color.TRANSPARENT)
                preview.background = GradientDrawable().apply {
                    shape = GradientDrawable.RECTANGLE
                    cornerRadius = dpf(6f)
                    setColor(COLOR_SUBTITLE_SOLID_BOX)
                }
            }
            else -> {
                preview.background = null
                preview.setShadowLayer(0f, 0f, 0f, Color.TRANSPARENT)
            }
        }
    }

    private fun formatOffsetLabel(offsetMs: Long): String {
        val secs = offsetMs / 1000.0
        return when {
            offsetMs > 0L -> String.format("+%.1fs", secs)
            offsetMs < 0L -> String.format("%.1fs", secs)
            else -> "0.0s"
        }
    }

    private fun openSubtitlePicker() {
        tickHaptic(ccBtn, strong = true)
        wasPlayingBeforeSubtitlePicker = isPlayingState || (exoPlayer?.playWhenReady == true)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQ_PICK_SUBTITLE)
        } catch (_: Exception) {
            showMatteToast("Unable to open file picker")
        }
    }

    private fun queryDisplayName(uri: Uri): String {
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        val name = cursor.getString(idx)?.trim()
                        if (!name.isNullOrEmpty()) return name
                    }
                }
            }
        } catch (_: Exception) {}
        return uri.lastPathSegment?.substringAfterLast('/')?.ifEmpty { "subtitle.srt" } ?: "subtitle.srt"
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_SUBTITLE || resultCode != RESULT_OK) return
        val uri = data?.data ?: return

        val displayName = queryDisplayName(uri)
        val lowerName = displayName.lowercase()
        try {
            val rawBytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
            if (rawBytes == null || rawBytes.isEmpty()) {
                showMatteToast("Subtitle file is empty")
                return
            }
            val headerSample = String(rawBytes, 0, rawBytes.size.coerceAtMost(512), Charsets.UTF_8)
            val isVtt = lowerName.endsWith(".vtt") || headerSample.trimStart('\uFEFF', ' ', '\n', '\r').startsWith("WEBVTT")
            val isSrt = lowerName.endsWith(".srt") || headerSample.contains("-->")
            if (!isVtt && !isSrt) {
                showMatteToast("Unsupported file. Please select .srt or .vtt")
                return
            }

            val ext = if (isVtt) "vtt" else "srt"
            val mime = if (isVtt) MimeTypes.TEXT_VTT else MimeTypes.APPLICATION_SUBRIP
            val outFile = File(getSubtitleCacheDir(), "local_${System.currentTimeMillis()}.$ext")
            outFile.writeBytes(rawBytes)

            customSubtitleFile?.delete()
            shiftedSubtitleTempFile?.delete()
            shiftedSubtitleTempFile = null
            customSubtitleFile = outFile
            customSubtitleDisplayName = displayName
            customSubtitleMimeType = mime
            subtitleOffsetMs = 0L
            subtitlesEnabled = true

            val resumePlaying = wasPlayingBeforeSubtitlePicker
            wasPlayingBeforeSubtitlePicker = false
            reloadSubtitlePreservingPlayback(playWhenReadyOverride = if (resumePlaying) true else null)
            if (subtitleModalScrim.visibility == View.VISIBLE) {
                rebuildSubtitleModalContent()
            }
            showMatteToast("Loaded: $displayName")
        } catch (_: Exception) {
            showMatteToast("Failed to load subtitle file")
        }
    }

    private fun shiftSubtitleFile(sourceFile: File, mimeType: String, offsetMs: Long): File {
        val isVtt = mimeType == MimeTypes.TEXT_VTT
        val ext = if (isVtt) "vtt" else "srt"
        val outFile = File(
            getSubtitleCacheDir(),
            "shifted_${System.currentTimeMillis()}_${offsetMs}.$ext",
        )
        val tsRegex = Regex("""(\d{1,2}:)?(\d{2}):(\d{2})([.,])(\d{3})""")
        val lines = sourceFile.readLines(Charsets.UTF_8)
        val sb = StringBuilder(sourceFile.length().toInt().coerceAtLeast(1024))
        for (line in lines) {
            if (line.contains("-->")) {
                val shifted = tsRegex.replace(line) { m ->
                    val hoursStr = m.groupValues[1].trimEnd(':')
                    val hours = if (hoursStr.isNotEmpty()) hoursStr.toLongOrNull() ?: 0L else 0L
                    val mins = m.groupValues[2].toLongOrNull() ?: 0L
                    val secs = m.groupValues[3].toLongOrNull() ?: 0L
                    val sep = if (isVtt) "." else ","
                    val ms = m.groupValues[5].toLongOrNull() ?: 0L
                    val total = (hours * 3_600_000L + mins * 60_000L + secs * 1_000L + ms + offsetMs)
                        .coerceAtLeast(0L)
                    val outH = total / 3_600_000L
                    val outM = (total % 3_600_000L) / 60_000L
                    val outS = (total % 60_000L) / 1_000L
                    val outMs = total % 1_000L
                    String.format("%02d:%02d:%02d%s%03d", outH, outM, outS, sep, outMs)
                }
                sb.append(shifted).append('\n')
            } else {
                sb.append(line).append('\n')
            }
        }
        outFile.writeText(sb.toString(), Charsets.UTF_8)
        return outFile
    }

    private fun adjustSubtitleOffset(deltaMs: Long, reset: Boolean = false) {
        if (!hasAnySubtitle()) {
            showMatteToast("Load a subtitle first")
            return
        }
        val nextOffset = if (reset) 0L else (subtitleOffsetMs + deltaMs).coerceIn(-60_000L, 60_000L)
        if (nextOffset == subtitleOffsetMs && !reset) return
        subtitleOffsetMs = nextOffset
        subtitleOffsetValueLabel?.text = formatOffsetLabel(subtitleOffsetMs)

        if (subtitleOffsetMs == 0L) {
            shiftedSubtitleTempFile?.delete()
            shiftedSubtitleTempFile = null
            reloadSubtitlePreservingPlayback()
            return
        }

        val localSource = customSubtitleFile
        if (localSource != null && localSource.exists()) {
            val mime = customSubtitleMimeType ?: inferSubtitleMimeType(localSource.name)
            try {
                val shifted = shiftSubtitleFile(localSource, mime, subtitleOffsetMs)
                shiftedSubtitleTempFile?.delete()
                shiftedSubtitleTempFile = shifted
                reloadSubtitlePreservingPlayback()
            } catch (_: Exception) {
                showMatteToast("Failed to shift subtitle timing")
            }
            return
        }

        // Remote PC sidecar subtitle: cache locally once, then shift off UI thread
        val remoteUrl = currentItem().subtitleUrl
        if (remoteUrl.isEmpty()) return
        val targetOffset = subtitleOffsetMs
        val loadToken = activeLoadToken
        Thread({
            try {
                val cachedFile = if (remoteSubtitleCachedUrl == remoteUrl &&
                    remoteSubtitleCachedFile?.exists() == true
                ) {
                    remoteSubtitleCachedFile!!
                } else {
                    val conn = (URL(remoteUrl).openConnection() as HttpURLConnection).apply {
                        connectTimeout = 5000
                        readTimeout = 8000
                    }
                    val bytes = conn.inputStream.use { it.readBytes() }
                    val contentType = conn.contentType?.lowercase().orEmpty()
                    conn.disconnect()
                    val header = String(bytes, 0, bytes.size.coerceAtMost(256), Charsets.UTF_8)
                    val isVtt = contentType.contains("vtt") ||
                        remoteUrl.lowercase().substringBefore('?').endsWith(".vtt") ||
                        header.trimStart('\uFEFF', ' ', '\n', '\r').startsWith("WEBVTT")
                    val ext = if (isVtt) "vtt" else "srt"
                    val file = File(getSubtitleCacheDir(), "remote_${System.currentTimeMillis()}.$ext")
                    file.writeBytes(bytes)
                    remoteSubtitleCachedFile?.delete()
                    remoteSubtitleCachedFile = file
                    remoteSubtitleCachedUrl = remoteUrl
                    file
                }
                val mime = if (cachedFile.extension.equals("vtt", ignoreCase = true)) {
                    MimeTypes.TEXT_VTT
                } else {
                    MimeTypes.APPLICATION_SUBRIP
                }
                val shifted = shiftSubtitleFile(cachedFile, mime, targetOffset)
                runOnUiThread {
                    if (isFinishing || isDestroyed || loadToken != activeLoadToken ||
                        subtitleOffsetMs != targetOffset
                    ) {
                        shifted.delete()
                        return@runOnUiThread
                    }
                    shiftedSubtitleTempFile?.delete()
                    shiftedSubtitleTempFile = shifted
                    reloadSubtitlePreservingPlayback()
                }
            } catch (_: Exception) {
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) {
                        showMatteToast("Failed to sync sidecar subtitle")
                    }
                }
            }
        }, "Qove-SubtitleShift").start()
    }

    private fun resolveActiveSubtitleSource(): Pair<String, String?> {
        val shifted = shiftedSubtitleTempFile
        if (subtitleOffsetMs != 0L && shifted != null && shifted.exists()) {
            val mime = if (shifted.extension.equals("vtt", ignoreCase = true)) {
                MimeTypes.TEXT_VTT
            } else {
                MimeTypes.APPLICATION_SUBRIP
            }
            return Uri.fromFile(shifted).toString() to mime
        }
        val local = customSubtitleFile
        if (local != null && local.exists()) {
            return Uri.fromFile(local).toString() to (customSubtitleMimeType ?: inferSubtitleMimeType(local.name))
        }
        return currentItem().subtitleUrl to null
    }

    private fun reloadSubtitlePreservingPlayback(playWhenReadyOverride: Boolean? = null) {
        val player = exoPlayer
        syncSubtitleUi()
        if (player == null || currentStreamUrl.isEmpty()) return
        val preservedPos = player.currentPosition.coerceAtLeast(0L)
        val preservedPlayWhenReady = playWhenReadyOverride ?: player.playWhenReady
        val (subUriStr, subMimeOverride) = resolveActiveSubtitleSource()
        val mediaSource = buildMediaSource(currentStreamUrl, subUriStr, subMimeOverride)
        player.setMediaSource(mediaSource, preservedPos)
        player.playWhenReady = preservedPlayWhenReady
        isPlayingState = preservedPlayWhenReady
        syncPlayPauseIcon()
        player.prepare()
        syncSubtitleUi()
    }

    private fun createSettingChip(
        label: String,
        selected: Boolean,
        swatchColor: Int? = null,
        onClick: () -> Unit,
    ): LinearLayout {
        return LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(
                radiusDp = 12f,
                topLitColor = if (selected) COLOR_ELEVATED_TOP else COLOR_SURFACE_LIT_TOP,
                midColor = if (selected) COLOR_ELEVATED else COLOR_SURFACE,
                botShadeColor = if (selected) COLOR_ELEVATED_BOT else COLOR_SURFACE_SHADE_BOT,
                wellFill = COLOR_WELL,
                borderColor = if (selected) COLOR_AMBER else COLOR_BORDER,
                insetDp = 2,
            )
            setPadding(dp(11), dp(7), dp(11), dp(7))
            if (swatchColor != null) {
                addView(View(context).apply {
                    background = GradientDrawable().apply {
                        shape = GradientDrawable.OVAL
                        setColor(swatchColor)
                        setStroke(dp(1), Color.argb(90, 237, 230, 218))
                    }
                    layoutParams = LinearLayout.LayoutParams(dp(10), dp(10)).apply {
                        marginEnd = dp(6)
                    }
                })
            }
            addView(TextView(context).apply {
                text = label
                setTextColor(if (selected) COLOR_AMBER else COLOR_PARCHMENT)
                textSize = 12f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            })
            attachTactilePress(this, 0.94f)
            setOnClickListener {
                tickHaptic(this)
                onClick()
            }
        }
    }

    private fun createSectionLabel(textStr: String): TextView {
        return TextView(this).apply {
            text = textStr
            setTextColor(COLOR_TAUPE)
            textSize = 11f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            letterSpacing = 0.04f
            setPadding(dp(2), dp(10), 0, dp(6))
        }
    }

    private fun rebuildSubtitleModalContent() {
        subtitleModalContent.removeAllViews()
        val hasSub = hasAnySubtitle()

        // 1. Header Row: Title + Source + On/Off Toggle + Load .srt/.vtt Button
        val headerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            addView(TextView(context).apply {
                text = "Subtitles"
                setTextColor(COLOR_PARCHMENT)
                textSize = 15.5f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            })
            addView(TextView(context).apply {
                text = activeSubtitleLabel()
                setTextColor(COLOR_TAUPE)
                textSize = 11.5f
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
                setPadding(0, dp(2), dp(8), 0)
            })
        }
        headerRow.addView(titleCol)

        val toggleOnOff = createSettingChip(
            label = if (subtitlesEnabled && hasSub) "On" else "Off",
            selected = subtitlesEnabled && hasSub,
        ) {
            if (!hasAnySubtitle()) {
                showMatteToast("Load a .srt or .vtt file first")
            } else {
                subtitlesEnabled = !subtitlesEnabled
                syncSubtitleUi()
                rebuildSubtitleModalContent()
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginEnd = dp(6) }
        }
        headerRow.addView(toggleOnOff)

        val loadBtn = createSettingChip(
            label = "Load .srt / .vtt",
            selected = true,
        ) {
            openSubtitlePicker()
        }
        headerRow.addView(loadBtn)
        subtitleModalContent.addView(headerRow)

        // 2. Live Preview Well
        val previewWell = FrameLayout(this).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dpf(12f)
                setColor(COLOR_CANVAS)
                setStroke(dp(1), COLOR_BORDER)
            }
            setPadding(dp(12), dp(10), dp(12), dp(10))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) }
        }
        val previewTv = TextView(this).apply {
            text = "Subtitle live preview"
            gravity = Gravity.CENTER
            setPadding(dp(8), dp(3), dp(8), dp(3))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
        }
        subtitlePreviewText = previewTv
        previewWell.addView(previewTv)
        subtitleModalContent.addView(previewWell)
        updateSubtitlePreviewView()

        // 3. Sync Offset Row (-0.5s / Reset 0.0s / +0.5s)
        val offsetHeader = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(2), dp(10), dp(2), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            addView(TextView(context).apply {
                text = "SYNC OFFSET"
                setTextColor(COLOR_TAUPE)
                textSize = 11f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                letterSpacing = 0.04f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
            val offsetVal = TextView(context).apply {
                text = formatOffsetLabel(subtitleOffsetMs)
                setTextColor(if (subtitleOffsetMs != 0L) COLOR_AMBER else COLOR_PARCHMENT)
                textSize = 12f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                fontFeatureSettings = "tnum"
            }
            subtitleOffsetValueLabel = offsetVal
            addView(offsetVal)
        }
        subtitleModalContent.addView(offsetHeader)

        val offsetRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            alpha = if (hasSub) 1f else 0.45f
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            addView(createSettingChip("-0.5s", false) {
                adjustSubtitleOffset(-500L)
                rebuildSubtitleModalContent()
            }.apply {
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                    .apply { marginEnd = dp(6) }
            })
            addView(createSettingChip("Reset 0.0s", subtitleOffsetMs == 0L) {
                adjustSubtitleOffset(0L, reset = true)
                rebuildSubtitleModalContent()
            }.apply {
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1.15f)
                    .apply { marginEnd = dp(6) }
            })
            addView(createSettingChip("+0.5s", false) {
                adjustSubtitleOffset(500L)
                rebuildSubtitleModalContent()
            }.apply {
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
        }
        subtitleModalContent.addView(offsetRow)

        // 4. Color Selector
        subtitleModalContent.addView(createSectionLabel("COLOR"))
        val colorScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val colorRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for (i in SUB_COLOR_VALUES.indices) {
            colorRow.addView(
                createSettingChip(
                    label = SUB_COLOR_LABELS[i],
                    selected = subColorIdx == i,
                    swatchColor = SUB_COLOR_VALUES[i],
                ) {
                    subColorIdx = i
                    saveSubtitleStylePrefs()
                    applySubtitleStyle()
                    rebuildSubtitleModalContent()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply { if (i > 0) marginStart = dp(6) }
                },
            )
        }
        colorScroll.addView(colorRow)
        subtitleModalContent.addView(colorScroll)

        // 5. Edge / Background Selector
        subtitleModalContent.addView(createSectionLabel("EDGE & BACKGROUND"))
        val edgeScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val edgeRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for (i in SUB_EDGE_LABELS.indices) {
            edgeRow.addView(
                createSettingChip(
                    label = SUB_EDGE_LABELS[i],
                    selected = subEdgeIdx == i,
                ) {
                    subEdgeIdx = i
                    saveSubtitleStylePrefs()
                    applySubtitleStyle()
                    rebuildSubtitleModalContent()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply { if (i > 0) marginStart = dp(6) }
                },
            )
        }
        edgeScroll.addView(edgeRow)
        subtitleModalContent.addView(edgeScroll)

        // 6. Font & Weight Selector
        subtitleModalContent.addView(createSectionLabel("FONT & WEIGHT"))
        val fontScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val fontRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for (i in SUB_FONT_LABELS.indices) {
            fontRow.addView(
                createSettingChip(
                    label = SUB_FONT_LABELS[i],
                    selected = subFontIdx == i,
                ) {
                    subFontIdx = i
                    saveSubtitleStylePrefs()
                    applySubtitleStyle()
                    rebuildSubtitleModalContent()
                }.apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply { if (i > 0) marginStart = dp(6) }
                },
            )
        }
        fontRow.addView(
            createSettingChip(
                label = "Bold",
                selected = subBold,
            ) {
                subBold = !subBold
                saveSubtitleStylePrefs()
                applySubtitleStyle()
                rebuildSubtitleModalContent()
            }.apply {
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { marginStart = dp(6) }
            },
        )
        fontScroll.addView(fontRow)
        subtitleModalContent.addView(fontScroll)

        // 7. Size Selector (S / M / L / XL)
        subtitleModalContent.addView(createSectionLabel("SIZE"))
        val sizeRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        for (i in SUB_SIZE_LABELS.indices) {
            sizeRow.addView(
                createSettingChip(
                    label = SUB_SIZE_LABELS[i],
                    selected = subSizeIdx == i,
                ) {
                    subSizeIdx = i
                    saveSubtitleStylePrefs()
                    applySubtitleStyle()
                    rebuildSubtitleModalContent()
                }.apply {
                    gravity = Gravity.CENTER
                    layoutParams = LinearLayout.LayoutParams(
                        0,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                        1f,
                    ).apply { if (i > 0) marginStart = dp(6) }
                },
            )
        }
        subtitleModalContent.addView(sizeRow)

        // 8. Bottom Margin Slider
        val marginHeader = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(2), dp(10), dp(2), dp(4))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            addView(TextView(context).apply {
                text = "BOTTOM MARGIN"
                setTextColor(COLOR_TAUPE)
                textSize = 11f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                letterSpacing = 0.04f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
            val marginVal = TextView(context).apply {
                text = "${(subBottomMargin * 100f).roundToInt()}%"
                setTextColor(COLOR_PARCHMENT)
                textSize = 12f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                fontFeatureSettings = "tnum"
            }
            subtitleMarginValueLabel = marginVal
            addView(marginVal)
        }
        subtitleModalContent.addView(marginHeader)

        val marginNorm = ((subBottomMargin - SUB_MARGIN_MIN) / (SUB_MARGIN_MAX - SUB_MARGIN_MIN))
            .coerceIn(0f, 1f)
        val marginSlider = QeifrySliderView(this).apply {
            setFraction(marginNorm)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(30),
            )
            onChanged = { frac, isFinal ->
                val nextMargin = SUB_MARGIN_MIN + frac * (SUB_MARGIN_MAX - SUB_MARGIN_MIN)
                val prevPct = (subBottomMargin * 100f).roundToInt()
                val nextPct = (nextMargin * 100f).roundToInt()
                subBottomMargin = nextMargin
                subtitleMarginValueLabel?.text = "$nextPct%"
                subtitleView.setBottomPaddingFraction(subBottomMargin)
                if (nextPct != prevPct || isFinal) {
                    tickHaptic(this)
                }
                if (isFinal) {
                    saveSubtitleStylePrefs()
                }
            }
        }
        subtitleModalContent.addView(marginSlider)

        // 9. Reset Subtitle Position Action (resets dragged Y offset & bottom margin)
        val hasCustomPos = abs(subOffsetYFraction) > 0.005f ||
            abs(subBottomMargin - SUB_MARGIN_DEFAULT) > 0.005f
        val resetPosRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(8) }
            addView(TextView(context).apply {
                text = "Drag subtitles vertically on screen to reposition"
                setTextColor(COLOR_TAUPE)
                textSize = 11f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                    .apply { marginEnd = dp(8) }
            })
            addView(createSettingChip("Reset Position", hasCustomPos) {
                resetSubtitlePosition()
                rebuildSubtitleModalContent()
                showMatteToast("Subtitle position reset")
            })
        }
        subtitleModalContent.addView(resetPosRow)
    }

    private fun showSubtitleModal() {
        tickHaptic(ccBtn)
        uiHandler.removeCallbacks(hideControlsRunnable)
        dismissQualityModal()
        rebuildSubtitleModalContent()

        subtitleModalScrim.visibility = View.VISIBLE
        subtitleModalScrim.alpha = 0f
        subtitleModalCard.translationY = dpf(24f)
        subtitleModalScrim.animate().alpha(1f).setDuration(180L).setInterpolator(easeOut).start()
        subtitleModalCard.animate().translationY(0f).setDuration(200L).setInterpolator(easeOut).start()
    }

    private fun dismissSubtitleModal() {
        if (subtitleModalScrim.visibility != View.VISIBLE) return
        subtitleModalCard.animate().translationY(dpf(20f)).setDuration(150L).setInterpolator(easeOut).start()
        subtitleModalScrim.animate().alpha(0f).setDuration(150L).setInterpolator(easeOut)
            .withEndAction {
                subtitleModalScrim.visibility = View.GONE
                scheduleAutoHide()
            }
            .start()
    }

    // ------------------------------------------------------------------------
    // Resolution / Quality Selector (Matte Double-Bezel: 720p / 1080p / Original)
    // ------------------------------------------------------------------------
    private fun showQualityModal() {
        val item = currentItem()
        tickHaptic(qualityChip)
        uiHandler.removeCallbacks(hideControlsRunnable)
        qualityOptionsContainer.removeAllViews()

        val hasHls = item.hlsBaseUrl.isNotEmpty()
        val options = mutableListOf<Triple<String, String, String>>()
        if (hasHls) {
            options.add(Triple(QUALITY_720P, "720p", "Fast adaptive HLS"))
            options.add(Triple(QUALITY_1080P, "1080p", "Full HD HLS"))
        }
        options.add(Triple(QUALITY_ORIGINAL, "Original", "Original file, no transcoding"))

        for ((index, opt) in options.withIndex()) {
            val (key, name, desc) = opt
            val selected = currentQuality == key
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                background = buildDoubleBezelPill(
                    radiusDp = 14f,
                    topLitColor = if (selected) COLOR_ELEVATED_TOP else COLOR_SURFACE_LIT_TOP,
                    midColor = if (selected) COLOR_ELEVATED else COLOR_SURFACE,
                    botShadeColor = if (selected) COLOR_ELEVATED_BOT else COLOR_SURFACE_SHADE_BOT,
                    wellFill = COLOR_WELL,
                    borderColor = if (selected) COLOR_AMBER else COLOR_BORDER,
                )
                setPadding(dp(14), dp(12), dp(14), dp(12))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    if (index > 0) topMargin = dp(8)
                }

                val textCol = LinearLayout(context).apply {
                    orientation = LinearLayout.VERTICAL
                    layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                    addView(TextView(context).apply {
                        text = name
                        setTextColor(if (selected) COLOR_AMBER else COLOR_PARCHMENT)
                        textSize = 14f
                        typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                    })
                    addView(TextView(context).apply {
                        text = desc
                        setTextColor(COLOR_TAUPE)
                        textSize = 11.5f
                        setPadding(0, dp(2), 0, 0)
                    })
                }
                addView(textCol)

                if (selected) {
                    val activePill = TextView(context).apply {
                        text = "Active"
                        setTextColor(COLOR_AMBER)
                        textSize = 11f
                        typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                        background = GradientDrawable().apply {
                            shape = GradientDrawable.RECTANGLE
                            cornerRadius = dpf(999f)
                            setColor(COLOR_AMBER_SOFT)
                        }
                        setPadding(dp(10), dp(4), dp(10), dp(4))
                    }
                    addView(activePill)
                }

                attachTactilePress(this, 0.97f)
                setOnClickListener {
                    dismissQualityModal()
                    if (currentQuality != key) {
                        switchQuality(key)
                    }
                }
            }
            qualityOptionsContainer.addView(row)
        }

        qualityModalScrim.visibility = View.VISIBLE
        qualityModalScrim.alpha = 0f
        qualityModalCard.scaleX = 0.95f
        qualityModalCard.scaleY = 0.95f
        qualityModalScrim.animate().alpha(1f).setDuration(180L).setInterpolator(easeOut).start()
        qualityModalCard.animate().scaleX(1f).scaleY(1f).setDuration(180L).setInterpolator(easeOut).start()
    }

    private fun dismissQualityModal() {
        if (qualityModalScrim.visibility != View.VISIBLE) return
        qualityModalCard.animate().scaleX(0.95f).scaleY(0.95f).setDuration(150L).setInterpolator(easeOut).start()
        qualityModalScrim.animate().alpha(0f).setDuration(150L).setInterpolator(easeOut)
            .withEndAction {
                qualityModalScrim.visibility = View.GONE
                scheduleAutoHide()
            }
            .start()
    }

    private fun buildUrlForQuality(item: VideoPlaylistItem, quality: String): String {
        val hlsBase = item.hlsBaseUrl
        val orig = item.originalUrl.ifEmpty { item.url }
        return when (quality) {
            QUALITY_720P -> {
                if (hlsBase.isNotEmpty()) appendQueryParam(hlsBase, "quality", QUALITY_720P) else orig
            }
            QUALITY_1080P -> {
                if (hlsBase.isNotEmpty()) appendQueryParam(hlsBase, "quality", QUALITY_1080P) else orig
            }
            else -> orig
        }
    }

    private fun appendQueryParam(baseUrl: String, key: String, value: String): String {
        val sep = if (baseUrl.contains("?")) "&" else "?"
        return "$baseUrl$sep$key=$value"
    }

    private fun switchQuality(nextQuality: String) {
        val item = currentItem()
        val targetUrl = buildUrlForQuality(item, nextQuality)
        if (targetUrl.isEmpty()) return

        val player = exoPlayer
        val preservedPos = player?.currentPosition?.coerceAtLeast(0L) ?: 0L
        val preservedPlayWhenReady = player?.playWhenReady ?: true

        currentQuality = nextQuality
        currentStreamUrl = targetUrl
        hasAutoFallenBackToOriginal = (nextQuality == QUALITY_ORIGINAL)
        syncQualityChip()
        tickHaptic(qualityChip)
        showMatteToast("Quality: ${if (nextQuality == QUALITY_ORIGINAL) "Original" else nextQuality}")

        loadMediaIntoPlayer(
            streamUrl = targetUrl,
            subtitleUrl = item.subtitleUrl,
            startPositionMs = preservedPos,
            playWhenReady = preservedPlayWhenReady,
            resetVideoSurfaceReveal = false,
        )
    }

    // ------------------------------------------------------------------------
    // Download Original via Flutter DownloadManager -> Qove Downloads Tab
    // ------------------------------------------------------------------------
    private fun downloadOriginalVideo() {
        val item = currentItem()
        val downloadUrl = item.originalUrl.ifEmpty {
            if (!isHlsUrl(currentStreamUrl)) currentStreamUrl else ""
        }
        tickHaptic(downloadBtn, strong = true)
        if (downloadUrl.isEmpty() && item.filePath.isEmpty()) {
            showMatteToast("Original video URL unavailable")
            return
        }
        val rawName = item.filePath.substringAfterLast('/').substringAfterLast('\\')
            .ifEmpty { item.title }
            .ifEmpty { "Qove_Video_${System.currentTimeMillis()}.mp4" }
        val sanitizedBase = rawName.replace(Regex("[\\\\/:*?\"<>|]"), "_").trim()
        val safeTitle = if (sanitizedBase.contains('.')) sanitizedBase else "$sanitizedBase.mp4"

        val dispatched = MainActivity.requestVideoOriginalDownload(
            url = downloadUrl,
            filePath = item.filePath,
            title = safeTitle,
        )
        if (dispatched) {
            showMatteToast(
                message = "Downloading to Downloads",
                durationMs = 4500L,
                actionLabel = "View",
                actionContentDescription = "Show in Downloads",
            ) {
                tickHaptic(matteToastActionBtn, strong = true)
                MainActivity.requestOpenDownloadsTab()
                finish()
            }
            scheduleAutoHide()
        } else {
            showMatteToast("Failed to start download")
        }
    }

    // ------------------------------------------------------------------------
    // Resume Playback Position (SharedPreferences, auto-clear > 95%)
    // ------------------------------------------------------------------------
    private fun resumeKeyFor(item: VideoPlaylistItem): String {
        val raw = item.filePath.ifEmpty { item.title }.ifEmpty { item.originalUrl.ifEmpty { item.url } }
        val digest = MessageDigest.getInstance("SHA-256").digest(raw.toByteArray(Charsets.UTF_8))
        val hex = digest.take(12).joinToString("") { "%02x".format(it) }
        return "pos_$hex"
    }

    private fun loadSavedResumePosition(item: VideoPlaylistItem): Long {
        val prefs = getSharedPreferences(RESUME_PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getLong(resumeKeyFor(item), 0L).coerceAtLeast(0L)
    }

    private fun saveCurrentResumePosition(clearIfCompleted: Boolean = true) {
        val player = exoPlayer ?: return
        if (playlist.isEmpty()) return
        val item = currentItem()
        val key = resumeKeyFor(item)
        val prefs = getSharedPreferences(RESUME_PREFS_NAME, Context.MODE_PRIVATE)
        try {
            val pos = player.currentPosition.coerceAtLeast(0L)
            val dur = player.duration
            val completed = clearIfCompleted && dur != C.TIME_UNSET && dur > 0L && pos > (dur * 0.95).toLong()
            if (completed || pos < 3_000L) {
                prefs.edit().remove(key).apply()
            } else {
                prefs.edit().putLong(key, pos).apply()
            }
        } catch (_: Exception) {}
    }

    private fun clearSavedResumePosition(item: VideoPlaylistItem) {
        val prefs = getSharedPreferences(RESUME_PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().remove(resumeKeyFor(item)).apply()
    }

    // ------------------------------------------------------------------------
    // Playlist Video Switching (Buttons & Portrait Horizontal Swipe)
    // ------------------------------------------------------------------------
    private fun resolveInitialQuality(item: VideoPlaylistItem): String {
        val dq = item.defaultQuality.lowercase()
        return when {
            dq == QUALITY_720P && item.hlsBaseUrl.isNotEmpty() -> QUALITY_720P
            dq == QUALITY_1080P && item.hlsBaseUrl.isNotEmpty() -> QUALITY_1080P
            dq == QUALITY_ORIGINAL -> QUALITY_ORIGINAL
            item.hlsBaseUrl.isNotEmpty() && (item.url.isEmpty() || isHlsUrl(item.url)) -> QUALITY_720P
            else -> QUALITY_ORIGINAL
        }
    }

    private fun switchToPlaylistIndex(nextIndex: Int) {
        if (nextIndex !in playlist.indices || nextIndex == currentIndex) return
        saveCurrentResumePosition()
        releaseHold2xSpeed()
        dismissQualityModal()
        dismissSubtitleModal()

        // Clear per-video custom/shifted subtitle state when switching videos
        customSubtitleFile?.delete()
        customSubtitleFile = null
        customSubtitleDisplayName = null
        customSubtitleMimeType = null
        remoteSubtitleCachedFile?.delete()
        remoteSubtitleCachedFile = null
        remoteSubtitleCachedUrl = null
        shiftedSubtitleTempFile?.delete()
        shiftedSubtitleTempFile = null
        subtitleOffsetMs = 0L

        currentIndex = nextIndex
        val item = currentItem()
        titleTv.text = item.title.ifEmpty { "PC Video" }
        syncPlaylistControls()

        // Hide thumbnail placeholder from previous video & arm zero-stretch reveal gate
        thumbPlaceholder.animate().cancel()
        thumbPlaceholder.visibility = View.GONE
        thumbPlaceholder.setImageDrawable(null)
        subtitleView.setCues(emptyList())

        currentQuality = resolveInitialQuality(item)
        currentStreamUrl = item.url.ifEmpty { buildUrlForQuality(item, currentQuality) }
        hasAutoFallenBackToOriginal = (currentQuality == QUALITY_ORIGINAL)
        activeSubtitleMimeType = null
        syncQualityChip()
        syncSubtitleUi()

        val resumePos = loadSavedResumePosition(item)
        elapsedText.text = formatMs(resumePos.toInt())
        totalText.text = "00:00"
        scrubber.setState(0, 0, 0f)

        loadMediaIntoPlayer(
            streamUrl = currentStreamUrl,
            subtitleUrl = item.subtitleUrl,
            startPositionMs = resumePos,
            playWhenReady = true,
            resetVideoSurfaceReveal = true,
        )
        scheduleAutoHide()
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
        gestureHudIcon.setVectorIcon(
            if (isBrightness) R.drawable.ic_qove_brightness_6 else R.drawable.ic_qove_volume_up,
            COLOR_AMBER,
        )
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

    private fun parseInitialPlaylist(): Pair<MutableList<VideoPlaylistItem>, Int> {
        val initialIntentUrl = intent.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val deferred = pendingDeferredUrl?.trim().orEmpty()
        pendingDeferredUrl = null
        val resolvedUrl = initialIntentUrl.ifEmpty { deferred }

        val title = intent.getStringExtra(EXTRA_TITLE)?.trim().orEmpty().ifEmpty { "PC Video" }
        val filePath = intent.getStringExtra(EXTRA_FILE_PATH)?.trim().orEmpty()
        val originalUrl = intent.getStringExtra(EXTRA_ORIGINAL_URL)?.trim().orEmpty()
            .ifEmpty { pendingDeferredOriginalUrl.orEmpty() }
            .ifEmpty { if (!isHlsUrl(resolvedUrl)) resolvedUrl else "" }
        val hlsBaseUrl = intent.getStringExtra(EXTRA_HLS_BASE_URL)?.trim().orEmpty()
            .ifEmpty { pendingDeferredHlsBaseUrl.orEmpty() }
        val subtitleUrl = intent.getStringExtra(EXTRA_SUBTITLE_URL)?.trim().orEmpty()
            .ifEmpty { pendingDeferredSubtitleUrl.orEmpty() }
        val defaultQuality = intent.getStringExtra(EXTRA_DEFAULT_QUALITY)?.trim().orEmpty()
            .ifEmpty { pendingDeferredQuality.orEmpty() }

        pendingDeferredOriginalUrl = null
        pendingDeferredHlsBaseUrl = null
        pendingDeferredSubtitleUrl = null
        pendingDeferredQuality = null

        val rawJson = intent.getStringExtra(EXTRA_PLAYLIST_JSON)?.takeIf { it.isNotBlank() }
            ?: pendingPlaylistJson?.takeIf { it.isNotBlank() }
        pendingPlaylistJson = null

        val items = mutableListOf<VideoPlaylistItem>()
        if (!rawJson.isNullOrBlank()) {
            try {
                val arr = JSONArray(rawJson)
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val itemUrl = obj.optString("url", "").trim()
                    val itemOrig = obj.optString("originalUrl", "").trim()
                        .ifEmpty { if (!isHlsUrl(itemUrl)) itemUrl else "" }
                    items.add(
                        VideoPlaylistItem(
                            title = obj.optString("title", "").trim().ifEmpty { "Video ${i + 1}" },
                            filePath = obj.optString("filePath", "").trim(),
                            url = itemUrl,
                            originalUrl = itemOrig,
                            hlsBaseUrl = obj.optString("hlsBaseUrl", "").trim(),
                            subtitleUrl = obj.optString("subtitleUrl", "").trim(),
                            defaultQuality = obj.optString("defaultQuality", "").trim(),
                        ),
                    )
                }
            } catch (_: Exception) {}
        }

        if (items.isEmpty()) {
            items.add(
                VideoPlaylistItem(
                    title = title,
                    filePath = filePath,
                    url = resolvedUrl,
                    originalUrl = originalUrl,
                    hlsBaseUrl = hlsBaseUrl,
                    subtitleUrl = subtitleUrl,
                    defaultQuality = defaultQuality,
                ),
            )
            return items to 0
        }

        val idx = intent.getIntExtra(EXTRA_CURRENT_INDEX, 0).coerceIn(0, items.lastIndex)
        // Ensure active item picks up top-level URL override if its entry URL was blank
        if (items[idx].url.isEmpty() && resolvedUrl.isNotEmpty()) {
            items[idx] = items[idx].copy(
                url = resolvedUrl,
                originalUrl = items[idx].originalUrl.ifEmpty { originalUrl },
                hlsBaseUrl = items[idx].hlsBaseUrl.ifEmpty { hlsBaseUrl },
                subtitleUrl = items[idx].subtitleUrl.ifEmpty { subtitleUrl },
                defaultQuality = items[idx].defaultQuality.ifEmpty { defaultQuality },
            )
        }
        return items to idx
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeInstanceRef = WeakReference(this)
        touchSlop = ViewConfiguration.get(this).scaledTouchSlop

        val (parsedList, parsedIndex) = parseInitialPlaylist()
        playlist = parsedList
        currentIndex = parsedIndex
        val initialItem = currentItem()
        currentQuality = resolveInitialQuality(initialItem)
        currentStreamUrl = initialItem.url.ifEmpty { buildUrlForQuality(initialItem, currentQuality) }
        hasAutoFallenBackToOriginal = (currentQuality == QUALITY_ORIGINAL)

        val thumbBytes = pendingThumbnailBytes
        pendingThumbnailBytes = null

        rootLayout = FrameLayout(this).apply {
            setBackgroundColor(COLOR_CANVAS)
        }

        // 1. Zero-Stretch Media3 AspectRatioFrameLayout wrapping TextureView (alpha = 0f until size + first frame!)
        aspectRatioFrameLayout = AspectRatioFrameLayout(this).apply {
            resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            )
        }

        textureView = TextureView(this).apply {
            alpha = 0f
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            )
            surfaceTextureListener = this@VideoStreamActivity
        }
        aspectRatioFrameLayout.addView(textureView)
        rootLayout.addView(aspectRatioFrameLayout)

        // 2. Instant 0ms FIT_CENTER Thumbnail Placeholder (crossfades out ONLY when video size & first frame are ready)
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

        // 3. Media3 SubtitleView (styled from persisted Qeifry Subtitle Style Prefs)
        loadSubtitleStylePrefs()
        subtitleView = SubtitleView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        applySubtitleStyle()
        rootLayout.addView(subtitleView)
        rootLayout.addOnLayoutChangeListener { _, _, top, _, bottom, _, oldTop, _, oldBottom ->
            if ((bottom - top) != (oldBottom - oldTop) && activeDragMode != 4 && !subInertiaRunning) {
                applyPersistedSubtitleTranslationY()
            }
        }

        // 4. Cinema Touch Layer (Tap, Double-Tap L/R ±10s, Vertical Drag L/R, Portrait Horizontal Swipe, Hold-to-2x)
        val touchLayer = View(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }
        setupGestureHandling(touchLayer)
        rootLayout.addView(touchLayer)

        // 5. Double-Tap Left/Right Seek Feedback Badges (Solid Warm Charcoal Double-Bezel + Champagne Amber)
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
            addView(createVectorIcon(R.drawable.ic_qove_replay_10, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply { marginEnd = dp(6) }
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
            addView(createVectorIcon(R.drawable.ic_qove_forward_10, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply { marginStart = dp(6) }
            })
        }
        rootLayout.addView(rightSeekFeedback)

        // 6. Cinema Vertical Drag HUD (Slim Warm Charcoal Double-Bezel + Champagne Amber bar)
        gestureHudIcon = createVectorIcon(R.drawable.ic_qove_brightness_6, COLOR_AMBER).apply {
            layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply { bottomMargin = dp(8) }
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

        // 7. Hold-to-2x Speed Top-Center Pill (Warm Charcoal Double-Bezel + Champagne Amber)
        hold2xPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(
                radiusDp = 999f,
                topLitColor = COLOR_ELEVATED_TOP,
                midColor = COLOR_ELEVATED,
                botShadeColor = COLOR_ELEVATED_BOT,
                borderColor = COLOR_AMBER,
            )
            setPadding(dp(14), dp(8), dp(14), dp(8))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL,
            ).apply {
                topMargin = dp(24)
            }
            addView(TextView(context).apply {
                text = "2x"
                setTextColor(COLOR_AMBER)
                textSize = 13f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                fontFeatureSettings = "tnum"
            })
        }
        rootLayout.addView(hold2xPill)

        // 8. Portrait Horizontal Swipe Next/Prev Pill (Warm Charcoal Double-Bezel + Amber border on threshold)
        swipeNavIcon = createVectorIcon(R.drawable.ic_qove_skip_next, COLOR_AMBER).apply {
            layoutParams = LinearLayout.LayoutParams(dp(20), dp(20)).apply { marginEnd = dp(10) }
        }
        swipeNavDirection = TextView(this).apply {
            text = "Next"
            setTextColor(COLOR_AMBER)
            textSize = 11f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
        }
        swipeNavTitle = TextView(this).apply {
            text = ""
            setTextColor(COLOR_PARCHMENT)
            textSize = 13.5f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            maxWidth = dp(220)
        }
        swipeNavPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(radiusDp = 16f)
            setPadding(dp(14), dp(10), dp(16), dp(10))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
            addView(swipeNavIcon)
            addView(LinearLayout(context).apply {
                orientation = LinearLayout.VERTICAL
                addView(swipeNavDirection)
                addView(swipeNavTitle)
            })
        }
        rootLayout.addView(swipeNavPill)

        // 9. Buffering Pill (Solid Warm Charcoal Double-Bezel + Champagne Amber spinner)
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
                indeterminateTintList = ColorStateList.valueOf(COLOR_AMBER)
                layoutParams = LinearLayout.LayoutParams(dp(16), dp(16))
            }
            val label = TextView(context).apply {
                text = "Loading..."
                setTextColor(COLOR_PARCHMENT)
                textSize = 12f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                setPadding(dp(8), 0, 0, 0)
            }
            addView(spinner)
            addView(label)
        }
        rootLayout.addView(bufferingPill)

        // 10. Auto-Hide Cinema Chrome Overlay
        chromeOverlay = FrameLayout(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
        }

        // Top Feathered Scrim (Zero Boxy Chrome)
        val topScrim = View(this).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.argb(195, 15, 14, 13), Color.TRANSPARENT),
            )
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(104),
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
            contentDescription = "Back"
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
            addView(createVectorIcon(R.drawable.ic_qove_arrow_back, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(20), dp(20), Gravity.CENTER)
            })
            attachTactilePress(this)
            setOnClickListener {
                tickHaptic(this)
                finish()
            }
        }

        titleTv = TextView(this).apply {
            text = initialItem.title.ifEmpty { "PC Video" }
            setTextColor(COLOR_PARCHMENT)
            textSize = 15f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(12), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        // Resolution Switcher Chip (720p / 1080p / Original)
        qualityChipIcon = createVectorIcon(R.drawable.ic_qove_tune, COLOR_PARCHMENT).apply {
            layoutParams = LinearLayout.LayoutParams(dp(15), dp(15)).apply { marginEnd = dp(5) }
        }
        qualityChipLabel = TextView(this).apply {
            text = "720p"
            setTextColor(COLOR_PARCHMENT)
            textSize = 12f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
        }
        qualityChip = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildDoubleBezelPill(radiusDp = 12f)
            setPadding(dp(10), dp(7), dp(10), dp(7))
            contentDescription = "Select video quality"
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(36),
            ).apply {
                marginEnd = dp(6)
            }
            addView(qualityChipIcon)
            addView(qualityChipLabel)
            attachTactilePress(this)
            setOnClickListener { showQualityModal() }
        }

        // Download Original Button directly in top bar
        downloadBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Download original video"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(36)).apply {
                marginEnd = dp(6)
            }
            addView(createVectorIcon(R.drawable.ic_qove_download, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(19), dp(19), Gravity.CENTER)
            })
            attachTactilePress(this)
            setOnClickListener { downloadOriginalVideo() }
        }

        speedChip = TextView(this).apply {
            text = "1x"
            setTextColor(COLOR_PARCHMENT)
            textSize = 12f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            fontFeatureSettings = "tnum"
            gravity = Gravity.CENTER
            background = buildDoubleBezelPill(radiusDp = 12f)
            setPadding(dp(10), dp(7), dp(10), dp(7))
            contentDescription = "Playback speed"
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                dp(36),
            ).apply {
                marginEnd = dp(6)
            }
            attachTactilePress(this)
            setOnClickListener { cyclePlaybackSpeed() }
        }

        lockIconView = createVectorIcon(R.drawable.ic_qove_lock_open, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
        }
        val lockBtn = FrameLayout(this).apply {
            background = buildDoubleBezelCircle()
            contentDescription = "Lock screen"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(36))
            addView(lockIconView)
            attachTactilePress(this)
            setOnClickListener { toggleLock() }
        }

        topBar.addView(backBtn)
        topBar.addView(titleTv)
        topBar.addView(qualityChip)
        topBar.addView(downloadBtn)
        topBar.addView(speedChip)
        topBar.addView(lockBtn)
        chromeOverlay.addView(topBar)

        // Center Controls: Prev · -10s · Play/Pause (Champagne Amber) · +10s · Next
        centerControls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
        }

        prevVideoIcon = createVectorIcon(R.drawable.ic_qove_skip_previous, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
        }
        prevVideoBtn = FrameLayout(this).apply {
            background = buildTranslucentCenterControlCircle()
            contentDescription = "Previous video"
            layoutParams = LinearLayout.LayoutParams(dp(38), dp(38)).apply {
                marginEnd = dp(10)
            }
            addView(prevVideoIcon)
            attachTactilePress(this, 0.92f)
            setOnClickListener {
                if (currentIndex > 0) {
                    tickHaptic(this)
                    switchToPlaylistIndex(currentIndex - 1)
                }
            }
        }

        val rewBtn = FrameLayout(this).apply {
            background = buildTranslucentCenterControlCircle()
            contentDescription = "Rewind 10 seconds"
            layoutParams = LinearLayout.LayoutParams(dp(42), dp(42))
            addView(createVectorIcon(R.drawable.ic_qove_replay_10, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(22), dp(22), Gravity.CENTER)
            })
            attachTactilePress(this, 0.92f)
            setOnClickListener { seekByDelta(-10_000, showSideFeedback = false) }
        }

        playPauseIconView = createVectorIcon(R.drawable.ic_qove_pause, COLOR_AMBER).apply {
            layoutParams = FrameLayout.LayoutParams(dp(28), dp(28), Gravity.CENTER)
        }
        playPauseBtn = FrameLayout(this).apply {
            background = buildTranslucentCenterControlCircle()
            contentDescription = "Play or Pause"
            layoutParams = LinearLayout.LayoutParams(dp(56), dp(56)).apply {
                marginStart = dp(16)
                marginEnd = dp(16)
            }
            addView(playPauseIconView)
            attachTactilePress(this, 0.92f)
            setOnClickListener { togglePlayPause() }
        }

        val fwdBtn = FrameLayout(this).apply {
            background = buildTranslucentCenterControlCircle()
            contentDescription = "Forward 10 seconds"
            layoutParams = LinearLayout.LayoutParams(dp(42), dp(42))
            addView(createVectorIcon(R.drawable.ic_qove_forward_10, COLOR_PARCHMENT).apply {
                layoutParams = FrameLayout.LayoutParams(dp(22), dp(22), Gravity.CENTER)
            })
            attachTactilePress(this, 0.92f)
            setOnClickListener { seekByDelta(10_000, showSideFeedback = false) }
        }

        nextVideoIcon = createVectorIcon(R.drawable.ic_qove_skip_next, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
        }
        nextVideoBtn = FrameLayout(this).apply {
            background = buildTranslucentCenterControlCircle()
            contentDescription = "Next video"
            layoutParams = LinearLayout.LayoutParams(dp(38), dp(38)).apply {
                marginStart = dp(10)
            }
            addView(nextVideoIcon)
            attachTactilePress(this, 0.92f)
            setOnClickListener {
                if (currentIndex < playlist.lastIndex) {
                    tickHaptic(this)
                    switchToPlaylistIndex(currentIndex + 1)
                }
            }
        }

        centerControls.addView(prevVideoBtn)
        centerControls.addView(rewBtn)
        centerControls.addView(playPauseBtn)
        centerControls.addView(fwdBtn)
        centerControls.addView(nextVideoBtn)
        chromeOverlay.addView(centerControls)

        // Bottom Feathered Scrim + Qeifry Scrubber + CC / Fit-Fill / Fullscreen Row
        val bottomScrim = View(this).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.BOTTOM_TOP,
                intArrayOf(Color.argb(215, 15, 14, 13), Color.TRANSPARENT),
            )
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                dp(124),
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
                    if (player != null) {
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

        // Subtitle (CC) Settings Button
        ccIconView = createVectorIcon(R.drawable.ic_qove_closed_caption, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
        }
        ccBtn = FrameLayout(this).apply {
            background = buildDoubleBezelPill(radiusDp = 12f)
            contentDescription = "Subtitle settings"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(34)).apply {
                marginEnd = dp(8)
            }
            addView(ccIconView)
            attachTactilePress(this)
            setOnClickListener { showSubtitleModal() }
        }

        fitFillIcon = createVectorIcon(R.drawable.ic_qove_fit_screen, COLOR_PARCHMENT).apply {
            layoutParams = LinearLayout.LayoutParams(dp(16), dp(16)).apply { marginEnd = dp(5) }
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
            contentDescription = "Toggle Fit or Fill"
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

        fullscreenIcon = createVectorIcon(R.drawable.ic_qove_fullscreen, COLOR_PARCHMENT).apply {
            layoutParams = FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER)
        }
        val fullscreenBtn = FrameLayout(this).apply {
            background = buildDoubleBezelPill(radiusDp = 12f)
            contentDescription = "Toggle fullscreen"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(34))
            addView(fullscreenIcon)
            attachTactilePress(this)
            setOnClickListener { toggleFullscreenOrientation() }
        }

        bottomMetaRow.addView(elapsedText)
        bottomMetaRow.addView(slashText)
        bottomMetaRow.addView(totalText)
        bottomMetaRow.addView(spacer)
        bottomMetaRow.addView(ccBtn)
        bottomMetaRow.addView(fitFillBtn)
        bottomMetaRow.addView(fullscreenBtn)

        bottomBar.addView(scrubber)
        bottomBar.addView(bottomMetaRow)
        chromeOverlay.addView(bottomBar)
        rootLayout.addView(chromeOverlay)

        // 11. Lock-Screen Unlock Pill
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
            addView(createVectorIcon(R.drawable.ic_qove_lock, COLOR_AMBER).apply {
                layoutParams = LinearLayout.LayoutParams(dp(17), dp(17)).apply { marginEnd = dp(8) }
            })
            addView(TextView(context).apply {
                text = "Unlock"
                setTextColor(COLOR_PARCHMENT)
                textSize = 12.5f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            })
            attachTactilePress(this)
            setOnClickListener { toggleLock() }
        }
        rootLayout.addView(unlockPill)

        // 12. Matte Double-Bezel Floating Toast Pill (with optional Amber Action button)
        matteToastLabel = TextView(this).apply {
            text = ""
            setTextColor(COLOR_PARCHMENT)
            textSize = 12.5f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        }
        matteToastActionBtn = TextView(this).apply {
            text = "View"
            contentDescription = "Show in Downloads"
            setTextColor(COLOR_AMBER)
            textSize = 12f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dpf(999f)
                setColor(COLOR_AMBER_SOFT)
                setStroke(dp(1).coerceAtLeast(1), Color.argb(120, 217, 167, 115))
            }
            setPadding(dp(12), dp(5), dp(12), dp(5))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginStart = dp(12)
            }
            attachTactilePress(this, 0.94f)
        }
        matteToastPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            isClickable = true
            background = buildDoubleBezelPill(
                radiusDp = 16f,
                topLitColor = COLOR_ELEVATED_TOP,
                midColor = COLOR_ELEVATED,
                botShadeColor = COLOR_ELEVATED_BOT,
                borderColor = COLOR_BORDER,
                insetDp = 3,
            )
            setPadding(dp(16), dp(9), dp(14), dp(9))
            alpha = 0f
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply {
                bottomMargin = dp(84)
            }
            addView(matteToastLabel)
            addView(matteToastActionBtn)
        }
        rootLayout.addView(matteToastPill)

        // 13. Resolution Switcher Modal Overlay (Solid Warm Charcoal Matte Double-Bezel, Zero Glassy Blur)
        qualityOptionsContainer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        qualityModalCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = buildDoubleBezelPill(
                radiusDp = 22f,
                topLitColor = COLOR_ELEVATED_TOP,
                midColor = COLOR_ELEVATED,
                botShadeColor = COLOR_ELEVATED_BOT,
                wellFill = COLOR_WELL,
                borderColor = COLOR_BORDER,
                insetDp = 4,
            )
            setPadding(dp(18), dp(16), dp(18), dp(18))
            isClickable = true
            layoutParams = FrameLayout.LayoutParams(
                dp(300),
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
            addView(TextView(context).apply {
                text = "Video Quality"
                setTextColor(COLOR_PARCHMENT)
                textSize = 15.5f
                typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
                setPadding(dp(2), 0, 0, dp(12))
            })
            addView(qualityOptionsContainer)
        }
        qualityModalScrim = FrameLayout(this).apply {
            setBackgroundColor(COLOR_BARRIER)
            alpha = 0f
            visibility = View.GONE
            isClickable = true
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            setOnClickListener { dismissQualityModal() }
            addView(qualityModalCard)
        }
        rootLayout.addView(qualityModalScrim)

        // 14. Subtitle Settings Sheet Overlay (Solid Warm Charcoal Matte Double-Bezel)
        subtitleModalContent = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        val subtitleScroll = ScrollView(this).apply {
            isVerticalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            addView(subtitleModalContent)
        }
        val sheetWidth = (resources.displayMetrics.widthPixels - dp(24)).coerceAtMost(dp(420))
        subtitleModalCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = buildDoubleBezelPill(
                radiusDp = 22f,
                topLitColor = COLOR_ELEVATED_TOP,
                midColor = COLOR_ELEVATED,
                botShadeColor = COLOR_ELEVATED_BOT,
                wellFill = COLOR_WELL,
                borderColor = COLOR_BORDER,
                insetDp = 4,
            )
            setPadding(dp(16), dp(14), dp(16), dp(16))
            isClickable = true
            layoutParams = FrameLayout.LayoutParams(
                sheetWidth,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply {
                bottomMargin = dp(16)
                topMargin = dp(48)
            }
            addView(subtitleScroll)
        }
        subtitleModalScrim = FrameLayout(this).apply {
            setBackgroundColor(COLOR_BARRIER)
            alpha = 0f
            visibility = View.GONE
            isClickable = true
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            )
            setOnClickListener { dismissSubtitleModal() }
            addView(subtitleModalCard)
        }
        rootLayout.addView(subtitleModalScrim)

        syncQualityChip()
        syncPlaylistControls()
        syncSubtitleUi()
        syncFullscreenIcon()

        setContentView(rootLayout)
        enterImmersiveDark()

        // Start preparing ExoPlayer immediately when URL is known (restoring saved resume position)
        if (currentStreamUrl.isNotEmpty()) {
            val savedResume = loadSavedResumePosition(initialItem)
            prepareExoPlayer(
                streamUrl = currentStreamUrl,
                subtitleUrl = initialItem.subtitleUrl,
                startPositionMs = savedResume,
            )
        }
    }

    private fun setupGestureHandling(target: View) {
        gestureDetector = GestureDetector(
            this,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: MotionEvent): Boolean = true

                override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                    if (suppressNextSingleTap) {
                        suppressNextSingleTap = false
                        return true
                    }
                    if (isLocked) {
                        showUnlockPillTemporarily()
                    } else {
                        setControlsVisible(!controlsVisible)
                    }
                    return true
                }

                override fun onDoubleTap(e: MotionEvent): Boolean {
                    uiHandler.removeCallbacks(hold2xRunnable)
                    if (isLocked || exoPlayer == null) return true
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
                    activePointerId = event.getPointerId(0)
                    activeDragMode = 0
                    dragStartX = event.x
                    dragStartY = event.y
                    dragStartTimeMs = SystemClock.elapsedRealtime()
                    dragStartBrightness = currentBrightnessNorm()
                    val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                    val curVol = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
                    dragStartVolumeNorm = curVol.toFloat() / maxVol.toFloat()
                    lastHapticStep = -1
                    swipeThresholdCrossed = false
                    suppressNextSingleTap = false
                    uiHandler.removeCallbacks(hold2xRunnable)
                    uiHandler.postDelayed(hold2xRunnable, HOLD_2X_DELAY_MS)
                }

                MotionEvent.ACTION_POINTER_DOWN -> {
                    // Multi-touch protection: cancel pending hold-to-2x so 2-finger touches never jump
                    uiHandler.removeCallbacks(hold2xRunnable)
                }

                MotionEvent.ACTION_MOVE -> {
                    val pointerIndex = event.findPointerIndex(activePointerId)
                    if (pointerIndex < 0) return@setOnTouchListener true
                    val curX = event.getX(pointerIndex)
                    val curY = event.getY(pointerIndex)
                    val dx = curX - dragStartX
                    val dy = dragStartY - curY // upward = positive

                    if (abs(dx) > touchSlop || abs(dy) > touchSlop) {
                        uiHandler.removeCallbacks(hold2xRunnable)
                    }

                    if (isHold2xActive) {
                        return@setOnTouchListener true
                    }

                    // Strict axis-lock: decide ONCE per gesture, never mix vertical and horizontal!
                    if (activeDragMode == 0) {
                        val inSubBand = isTouchInSubtitleBand(target, dragStartX, dragStartY)
                        val subDragTrigger = inSubBand && abs(dy) > touchSlop * 0.9f && abs(dy) > abs(dx) * 1.15f
                        val verticalTrigger = abs(dy) > touchSlop * 1.4f && abs(dy) > abs(dx) * 1.35f
                        val horizontalTrigger = isPortraitMode() && playlist.size > 1 &&
                            abs(dx) > touchSlop * 1.4f && abs(dx) > abs(dy) * 1.5f
                        if (subDragTrigger) {
                            activeDragMode = 4
                            subDragStartTransY = subtitleView.translationY
                            subDragCurrentY = subDragStartTransY
                            subDragTargetY = subDragStartTransY
                            subDragVelocityY = 0f
                            subDragLastMoveY = curY
                            subDragLastMoveMs = SystemClock.elapsedRealtime()
                            subDefaultDetentFired = abs(subDragStartTransY) < dpf(8f)
                            tickHaptic(target)
                            startSubtitleInertiaLoop()
                        } else if (verticalTrigger) {
                            val halfW = (target.width / 2f).coerceAtLeast(1f)
                            activeDragMode = if (dragStartX < halfW) 1 else 2
                            tickHaptic(target)
                        } else if (horizontalTrigger) {
                            activeDragMode = 3
                        }
                    }

                    when (activeDragMode) {
                        1 -> {
                            val dragRange = (target.height * 0.65f).coerceAtLeast(dpf(180f))
                            val deltaNorm = dy / dragRange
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
                        }

                        2 -> {
                            val dragRange = (target.height * 0.65f).coerceAtLeast(dpf(180f))
                            val deltaNorm = dy / dragRange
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

                        3 -> {
                            updatePortraitSwipePreview(target, dx)
                        }

                        4 -> {
                            val nowMs = SystemClock.elapsedRealtime()
                            val dtMs = (nowMs - subDragLastMoveMs).coerceAtLeast(1L)
                            val instVel = (curY - subDragLastMoveY) / dtMs.toFloat()
                            subDragVelocityY = subDragVelocityY * 0.65f + instVel * 0.35f
                            subDragLastMoveY = curY
                            subDragLastMoveMs = nowMs

                            val rawTarget = subDragStartTransY + (curY - dragStartY)
                            subDragTargetY = clampSubtitleTranslationY(rawTarget)
                            if (abs(subDragTargetY) < dpf(6f) && !subDefaultDetentFired) {
                                subDefaultDetentFired = true
                                tickHaptic(target)
                            } else if (abs(subDragTargetY) > dpf(14f)) {
                                subDefaultDetentFired = false
                            }
                            startSubtitleInertiaLoop()
                        }
                    }
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    uiHandler.removeCallbacks(hold2xRunnable)
                    if (isHold2xActive) {
                        releaseHold2xSpeed()
                    }
                    if (activeDragMode == 1 || activeDragMode == 2) {
                        scheduleHideGestureHud()
                    } else if (activeDragMode == 3) {
                        val pointerIndex = event.findPointerIndex(activePointerId)
                        val endX = if (pointerIndex >= 0) event.getX(pointerIndex) else event.x
                        val dx = endX - dragStartX
                        finishPortraitSwipe(
                            target = target,
                            dx = dx,
                            commit = event.actionMasked == MotionEvent.ACTION_UP,
                        )
                    } else if (activeDragMode == 4) {
                        val coastDelta = (subDragVelocityY * 145f).coerceIn(-dpf(76f), dpf(76f))
                        subDragTargetY = clampSubtitleTranslationY(subDragTargetY + coastDelta)
                        if (abs(subDragTargetY) < dpf(8f)) {
                            subDragTargetY = 0f
                        }
                        activeDragMode = 0
                        activePointerId = MotionEvent.INVALID_POINTER_ID
                        startSubtitleInertiaLoop()
                        return@setOnTouchListener true
                    }
                    activeDragMode = 0
                    activePointerId = MotionEvent.INVALID_POINTER_ID
                }
            }
            true
        }
    }

    private fun updatePortraitSwipePreview(target: View, dx: Float) {
        if (!isPortraitMode() || playlist.size <= 1) return
        val goingNext = dx < 0f
        val targetIdx = if (goingNext) currentIndex + 1 else currentIndex - 1
        val threshold = max(dpf(84f), target.width * 0.22f)
        val hasTarget = targetIdx in playlist.indices

        if (swipeNavPill.visibility != View.VISIBLE) {
            swipeNavPill.visibility = View.VISIBLE
            swipeNavPill.alpha = 0f
            swipeNavPill.scaleX = 0.95f
            swipeNavPill.scaleY = 0.95f
            swipeNavPill.animate().alpha(1f).scaleX(1f).scaleY(1f)
                .setDuration(130L).setInterpolator(easeOut).start()
        }

        if (hasTarget) {
            val targetItem = playlist[targetIdx]
            swipeNavIcon.setVectorIcon(
                if (goingNext) R.drawable.ic_qove_skip_next else R.drawable.ic_qove_skip_previous,
                COLOR_AMBER,
            )
            swipeNavDirection.text = if (goingNext) "Next" else "Previous"
            swipeNavDirection.setTextColor(COLOR_AMBER)
            swipeNavTitle.text = targetItem.title.ifEmpty { "Video ${targetIdx + 1}" }
            swipeNavTitle.setTextColor(COLOR_PARCHMENT)

            val crossed = abs(dx) >= threshold
            if (crossed && !swipeThresholdCrossed) {
                swipeThresholdCrossed = true
                tickHaptic(target, strong = true)
                swipeNavPill.background = buildDoubleBezelPill(
                    radiusDp = 16f,
                    topLitColor = COLOR_ELEVATED_TOP,
                    midColor = COLOR_ELEVATED,
                    botShadeColor = COLOR_ELEVATED_BOT,
                    borderColor = COLOR_AMBER,
                )
            } else if (!crossed && swipeThresholdCrossed) {
                swipeThresholdCrossed = false
                swipeNavPill.background = buildDoubleBezelPill(radiusDp = 16f)
            }
            swipeNavPill.translationX = (dx * 0.18f).coerceIn(-dpf(36f), dpf(36f))
        } else {
            swipeThresholdCrossed = false
            swipeNavIcon.setVectorIcon(
                if (goingNext) R.drawable.ic_qove_skip_next else R.drawable.ic_qove_skip_previous,
                COLOR_TAUPE,
            )
            swipeNavDirection.text = if (goingNext) "Last video" else "First video"
            swipeNavDirection.setTextColor(COLOR_TAUPE)
            swipeNavTitle.text = currentItem().title
            swipeNavTitle.setTextColor(COLOR_TAUPE)
            swipeNavPill.background = buildDoubleBezelPill(radiusDp = 16f)
            swipeNavPill.translationX = (dx * 0.06f).coerceIn(-dpf(14f), dpf(14f))
        }
    }

    private fun finishPortraitSwipe(target: View, dx: Float, commit: Boolean) {
        val elapsedMs = (SystemClock.elapsedRealtime() - dragStartTimeMs).coerceAtLeast(1L)
        val velocity = abs(dx) / elapsedMs.toFloat() // px per ms
        val threshold = max(dpf(84f), target.width * 0.22f)
        val goingNext = dx < 0f
        val targetIdx = if (goingNext) currentIndex + 1 else currentIndex - 1

        swipeNavPill.animate().alpha(0f).translationX(0f).scaleX(0.95f).scaleY(0.95f)
            .setDuration(160L).setInterpolator(easeOut)
            .withEndAction {
                swipeNavPill.visibility = View.GONE
                swipeNavPill.background = buildDoubleBezelPill(radiusDp = 16f)
            }
            .start()

        val shouldSwitch = commit && isPortraitMode() && targetIdx in playlist.indices &&
            (abs(dx) >= threshold || (abs(dx) >= dpf(40f) && velocity >= 0.45f))
        if (shouldSwitch) {
            if (!swipeThresholdCrossed) {
                tickHaptic(target, strong = true)
            }
            switchToPlaylistIndex(targetIdx)
        }
        swipeThresholdCrossed = false
    }

    private fun attachDeferredStreamUrl(
        url: String,
        originalUrl: String? = null,
        hlsBaseUrl: String? = null,
        subtitleUrl: String? = null,
        defaultQuality: String? = null,
    ) {
        val clean = url.trim()
        pendingDeferredUrl = null
        pendingDeferredOriginalUrl = null
        pendingDeferredHlsBaseUrl = null
        pendingDeferredSubtitleUrl = null
        pendingDeferredQuality = null

        if (clean.isEmpty()) {
            bufferingPill.visibility = View.GONE
            showMatteToast("Failed to prepare video stream.")
            return
        }
        if (playlist.isNotEmpty()) {
            val cur = playlist[currentIndex]
            playlist[currentIndex] = cur.copy(
                url = clean,
                originalUrl = originalUrl?.takeIf { it.isNotEmpty() } ?: cur.originalUrl.ifEmpty {
                    if (!isHlsUrl(clean)) clean else ""
                },
                hlsBaseUrl = hlsBaseUrl?.takeIf { it.isNotEmpty() } ?: cur.hlsBaseUrl,
                subtitleUrl = subtitleUrl?.takeIf { it.isNotEmpty() } ?: cur.subtitleUrl,
                defaultQuality = defaultQuality?.takeIf { it.isNotEmpty() } ?: cur.defaultQuality,
            )
        }
        val updated = currentItem()
        if (currentStreamUrl == clean && exoPlayer != null) return
        currentQuality = resolveInitialQuality(updated)
        currentStreamUrl = clean
        syncQualityChip()
        syncSubtitleUi()
        val savedResume = loadSavedResumePosition(updated)
        prepareExoPlayer(
            streamUrl = clean,
            subtitleUrl = updated.subtitleUrl,
            startPositionMs = savedResume,
        )
    }

    private fun isHlsUrl(url: String): Boolean {
        val lower = url.lowercase()
        val pathOnly = lower.substringBefore('?')
        return pathOnly.endsWith(".m3u8") || lower.contains("/api/v1/files/hls/")
    }

    private fun inferSubtitleMimeType(subtitleUrl: String): String {
        val lower = subtitleUrl.lowercase()
        val pathOnly = lower.substringBefore('?')
        return when {
            pathOnly.endsWith(".vtt") || lower.contains("format=vtt") -> MimeTypes.TEXT_VTT
            else -> MimeTypes.APPLICATION_SUBRIP
        }
    }

    private fun buildHttpDataSourceFactory(): DefaultHttpDataSource.Factory {
        return DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(10_000)
            .setReadTimeoutMs(15_000)
            .setDefaultRequestProperties(
                mapOf(
                    "Connection" to "keep-alive",
                    "Accept" to "*/*",
                ),
            )
    }

    private fun buildMediaSource(
        streamUrl: String,
        subtitleUrl: String,
        subtitleMimeOverride: String? = null,
    ): MediaSource {
        val httpFactory = buildHttpDataSourceFactory()
        val upstreamFactory = DefaultDataSource.Factory(this, httpFactory)
        val cache = getOrCreateVideoCache(this)
        val cacheDataSourceFactory = CacheDataSource.Factory()
            .setCache(cache)
            .setUpstreamDataSourceFactory(upstreamFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)

        val mediaItemBuilder = MediaItem.Builder().setUri(Uri.parse(streamUrl))
        if (isHlsUrl(streamUrl)) {
            mediaItemBuilder.setMimeType(MimeTypes.APPLICATION_M3U8)
        }
        if (subtitleUrl.isNotEmpty()) {
            val mime = subtitleMimeOverride ?: inferSubtitleMimeType(subtitleUrl)
            activeSubtitleMimeType = mime
            val cfg = MediaItem.SubtitleConfiguration.Builder(Uri.parse(subtitleUrl))
                .setMimeType(mime)
                .setLanguage("und")
                .setSelectionFlags(C.SELECTION_FLAG_DEFAULT)
                .build()
            mediaItemBuilder.setSubtitleConfigurations(listOf(cfg))
        }

        // DefaultMediaSourceFactory transcodes external .srt/.vtt into application/x-media3-cues
        // during extraction (preventing Media3 1.5.x Legacy decoding disabled runtime crash),
        // and supports both http(s):// (HLS + Progressive) and file:// subtitle URIs.
        val mediaSourceFactory = DefaultMediaSourceFactory(cacheDataSourceFactory)
            .experimentalParseSubtitlesDuringExtraction(true)
        return mediaSourceFactory.createMediaSource(mediaItemBuilder.build())
    }

    private fun probeSubtitleMimeIfExtensionless(subtitleUrl: String, loadToken: Int) {
        if (subtitleUrl.isEmpty() || !subtitleUrl.startsWith("http", ignoreCase = true)) return
        val pathOnly = subtitleUrl.lowercase().substringBefore('?')
        if (pathOnly.endsWith(".srt") || pathOnly.endsWith(".vtt")) return

        Thread({
            try {
                val conn = (URL(subtitleUrl).openConnection() as HttpURLConnection).apply {
                    requestMethod = "HEAD"
                    connectTimeout = 2000
                    readTimeout = 2000
                }
                val contentType = conn.contentType?.lowercase().orEmpty()
                conn.disconnect()
                val detectedMime = if (contentType.contains("vtt")) {
                    MimeTypes.TEXT_VTT
                } else {
                    MimeTypes.APPLICATION_SUBRIP
                }
                if (detectedMime != activeSubtitleMimeType) {
                    runOnUiThread {
                        if (isFinishing || isDestroyed || loadToken != activeLoadToken) return@runOnUiThread
                        val player = exoPlayer ?: return@runOnUiThread
                        val pos = player.currentPosition.coerceAtLeast(0L)
                        val shouldPlay = player.playWhenReady
                        val merged = buildMediaSource(currentStreamUrl, subtitleUrl, detectedMime)
                        player.setMediaSource(merged, pos)
                        player.playWhenReady = shouldPlay
                        player.prepare()
                    }
                }
            } catch (_: Exception) {}
        }, "Qove-SubtitleProbe").start()
    }

    private fun prepareExoPlayer(
        streamUrl: String,
        subtitleUrl: String,
        startPositionMs: Long = 0L,
    ) {
        if (streamUrl.isEmpty()) return
        releasePlayer()

        try {
            val loadControl = DefaultLoadControl.Builder()
                .setBufferDurationsMs(
                    /* minBufferMs = */ 10_000,
                    /* maxBufferMs = */ 40_000,
                    /* bufferForPlaybackMs = */ 120,
                    /* bufferForPlaybackAfterRebufferMs = */ 300,
                )
                .setPrioritizeTimeOverSizeThresholds(true)
                .build()

            val audioAttrs = Media3AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build()

            val player = ExoPlayer.Builder(this)
                .setLoadControl(loadControl)
                .setAudioAttributes(audioAttrs, /* handleAudioFocus = */ true)
                .build()

            player.setSeekParameters(SeekParameters.CLOSEST_SYNC)
            player.repeatMode = Player.REPEAT_MODE_OFF
            exoPlayer = player
            videoSurface?.let { player.setVideoSurface(it) }

            player.addListener(object : Player.Listener {
                override fun onVideoSizeChanged(videoSize: VideoSize) {
                    if (videoSize.width > 0 && videoSize.height > 0) {
                        val aspect = (videoSize.width * videoSize.pixelWidthHeightRatio) /
                            videoSize.height.toFloat()
                        if (aspect > 0f && aspect.isFinite()) {
                            aspectRatioFrameLayout.setAspectRatio(aspect)
                            hasValidVideoSize = true
                            maybeRevealVideoSurface()
                        }
                    }
                }

                override fun onRenderedFirstFrame() {
                    hasRenderedFirstFrame = true
                    bufferingPill.visibility = View.GONE
                    maybeRevealVideoSurface()
                }

                override fun onCues(cueGroup: CueGroup) {
                    subtitleView.setCues(cueGroup.cues)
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
                            if (isHold2xActive) {
                                applyPlaybackSpeed(2.0f)
                            } else if (speedIndex != 0) {
                                applyPlaybackSpeed(SPEED_STEPS[speedIndex])
                            }
                            val sinceOptimistic = SystemClock.elapsedRealtime() - lastOptimisticToggleMs
                            if (sinceOptimistic > 250L) {
                                isPlayingState = player.playWhenReady
                            }
                            syncPlayPauseIcon()
                            syncSubtitleUi()
                            uiHandler.removeCallbacks(progressPollRunnable)
                            uiHandler.post(progressPollRunnable)
                            scheduleAutoHide()
                        }

                        Player.STATE_ENDED -> {
                            isPlayingState = false
                            syncPlayPauseIcon()
                            clearSavedResumePosition(currentItem())
                            setControlsVisible(true)
                        }

                        Player.STATE_IDLE -> {}
                    }
                }

                override fun onIsPlayingChanged(isPlaying: Boolean) {
                    val sinceOptimistic = SystemClock.elapsedRealtime() - lastOptimisticToggleMs
                    if (sinceOptimistic > 250L) {
                        isPlayingState = isPlaying
                        syncPlayPauseIcon()
                    }
                    if (isPlaying) {
                        scheduleAutoHide()
                    } else {
                        uiHandler.removeCallbacks(hideControlsRunnable)
                    }
                }

                override fun onPlayerError(error: PlaybackException) {
                    android.util.Log.e("VideoStreamActivity", "Playback error: ${error.errorCodeName}", error)
                    val item = currentItem()
                    val orig = item.originalUrl
                    // Smart fallback from HLS to Original if PC lacks ffmpeg or HLS fails
                    if (!hasAutoFallenBackToOriginal && currentQuality != QUALITY_ORIGINAL &&
                        orig.isNotEmpty() && orig != currentStreamUrl
                    ) {
                        hasAutoFallenBackToOriginal = true
                        currentQuality = QUALITY_ORIGINAL
                        currentStreamUrl = orig
                        syncQualityChip()
                        showMatteToast("HLS unavailable, switching to Original")
                        val fallbackPos = player.currentPosition.coerceAtLeast(0L)
                        loadMediaIntoPlayer(
                            streamUrl = orig,
                            subtitleUrl = item.subtitleUrl,
                            startPositionMs = fallbackPos,
                            playWhenReady = true,
                            resetVideoSurfaceReveal = false,
                        )
                        return
                    }
                    bufferingPill.visibility = View.GONE
                    showMatteToast("Playback failed (${error.errorCodeName}).", 3200L)
                }
            })

            loadMediaIntoPlayer(
                streamUrl = streamUrl,
                subtitleUrl = subtitleUrl,
                startPositionMs = startPositionMs,
                playWhenReady = true,
                resetVideoSurfaceReveal = true,
            )
        } catch (e: Exception) {
            bufferingPill.visibility = View.GONE
            showMatteToast("Stream error: ${e.message}", 3200L)
        }
    }

    private fun loadMediaIntoPlayer(
        streamUrl: String,
        subtitleUrl: String,
        startPositionMs: Long,
        playWhenReady: Boolean,
        resetVideoSurfaceReveal: Boolean,
    ) {
        val player = exoPlayer
        if (player == null) {
            prepareExoPlayer(streamUrl, subtitleUrl, startPositionMs)
            return
        }
        val token = ++activeLoadToken
        isPrepared = false
        bufferingPill.visibility = View.VISIBLE
        if (resetVideoSurfaceReveal) {
            hasValidVideoSize = false
            hasRenderedFirstFrame = false
            textureView.animate().cancel()
            textureView.alpha = 0f
        }
        isPlayingState = playWhenReady
        syncPlayPauseIcon()
        syncSubtitleUi()

        val (effectiveSubUri, effectiveSubMime) = if (subtitleUrl.isNotEmpty() || hasAnySubtitle()) {
            resolveActiveSubtitleSource()
        } else {
            "" to null
        }
        val mediaSource = buildMediaSource(streamUrl, effectiveSubUri, effectiveSubMime)
        if (startPositionMs > 0L) {
            player.setMediaSource(mediaSource, startPositionMs)
        } else {
            player.setMediaSource(mediaSource)
        }
        player.playWhenReady = playWhenReady
        player.prepare()

        if (effectiveSubUri.startsWith("http", ignoreCase = true)) {
            probeSubtitleMimeIfExtensionless(effectiveSubUri, token)
        }
    }

    /**
     * Zero-Stretch Gate: ONLY reveal TextureView and crossfade out the FIT_CENTER thumbnail
     * once BOTH onVideoSizeChanged (valid aspect ratio set) AND onRenderedFirstFrame have fired!
     */
    private fun maybeRevealVideoSurface() {
        if (!hasValidVideoSize || !hasRenderedFirstFrame) return
        if (textureView.alpha < 1f) {
            textureView.animate().alpha(1f).setDuration(180L).setInterpolator(easeOut).start()
        }
        if (thumbPlaceholder.visibility == View.VISIBLE) {
            thumbPlaceholder.animate().alpha(0f).setDuration(180L).setInterpolator(easeOut)
                .withEndAction { thumbPlaceholder.visibility = View.GONE }
                .start()
        }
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

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        when {
            subtitleModalScrim.visibility == View.VISIBLE -> dismissSubtitleModal()
            qualityModalScrim.visibility == View.VISIBLE -> dismissQualityModal()
            else -> @Suppress("DEPRECATION") super.onBackPressed()
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val sheetWidth = (resources.displayMetrics.widthPixels - dp(24)).coerceAtMost(dp(420))
        (subtitleModalCard.layoutParams as? FrameLayout.LayoutParams)?.let { lp ->
            lp.width = sheetWidth
            subtitleModalCard.layoutParams = lp
        }
        if (activeDragMode == 3 && newConfig.orientation != Configuration.ORIENTATION_PORTRAIT) {
            activeDragMode = 0
            swipeNavPill.visibility = View.GONE
            swipeNavPill.alpha = 0f
            swipeNavPill.translationX = 0f
        }
        syncFullscreenIcon()
        enterImmersiveDark()
    }

    override fun onSurfaceTextureAvailable(surfaceTexture: SurfaceTexture, width: Int, height: Int) {
        videoSurface?.release()
        val surface = Surface(surfaceTexture)
        videoSurface = surface
        val existingPlayer = exoPlayer
        if (existingPlayer != null) {
            existingPlayer.setVideoSurface(surface)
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
            val item = currentItem()
            prepareExoPlayer(
                streamUrl = currentStreamUrl,
                subtitleUrl = item.subtitleUrl,
                startPositionMs = loadSavedResumePosition(item),
            )
        }
    }

    override fun onSurfaceTextureSizeChanged(surfaceTexture: SurfaceTexture, width: Int, height: Int) {}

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
        releaseHold2xSpeed()
        saveCurrentResumePosition()
        uiHandler.removeCallbacks(hideControlsRunnable)
        uiHandler.removeCallbacks(progressPollRunnable)
        try {
            exoPlayer?.let {
                if (it.isPlaying || it.playWhenReady) {
                    it.pause()
                    isPlayingState = false
                    syncPlayPauseIcon()
                }
            }
        } catch (_: Exception) {}
    }

    override fun onResume() {
        super.onResume()
        if (exoPlayer != null) {
            uiHandler.post(progressPollRunnable)
        }
    }

    override fun onDestroy() {
        if (activeInstanceRef?.get() === this) {
            activeInstanceRef = null
        }
        saveCurrentResumePosition()
        customSubtitleFile?.delete()
        remoteSubtitleCachedFile?.delete()
        shiftedSubtitleTempFile?.delete()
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
    // Slim Horizontal Slider for Subtitle Bottom Margin (Champagne Amber)
    // ------------------------------------------------------------------------
    private class QeifrySliderView(context: Context) : View(context) {
        var onChanged: ((fraction: Float, isFinal: Boolean) -> Unit)? = null

        private var fraction = 0.2f
        private var dragging = false
        private val trackBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = COLOR_WELL }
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

        fun setFraction(value: Float) {
            fraction = value.coerceIn(0f, 1f)
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val pad = dpf(8f)
            val left = pad
            val right = (width - pad).coerceAtLeast(left + 1f)
            val trackW = right - left
            val cy = height / 2f
            val trackH = if (dragging) dpf(5f) else dpf(3.5f)
            val r = trackH / 2f

            trackRect.set(left, cy - r, right, cy + r)
            canvas.drawRoundRect(trackRect, r, r, trackBgPaint)

            val activeX = left + trackW * fraction
            if (activeX > left) {
                trackRect.set(left, cy - r, activeX, cy + r)
                canvas.drawRoundRect(trackRect, r, r, activePaint)
            }

            val thumbR = if (dragging) dpf(7.5f) else dpf(6f)
            canvas.drawCircle(activeX, cy, thumbR, thumbPaint)
            canvas.drawCircle(activeX, cy, thumbR, thumbRimPaint)
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            val pad = dpf(8f)
            val trackW = (width - pad * 2f).coerceAtLeast(1f)
            val nextFrac = ((event.x - pad) / trackW).coerceIn(0f, 1f)

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    parent?.requestDisallowInterceptTouchEvent(true)
                    dragging = true
                    fraction = nextFrac
                    onChanged?.invoke(fraction, false)
                    invalidate()
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (dragging) {
                        fraction = nextFrac
                        onChanged?.invoke(fraction, false)
                        invalidate()
                        return true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragging) {
                        dragging = false
                        fraction = nextFrac
                        onChanged?.invoke(fraction, true)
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
}
