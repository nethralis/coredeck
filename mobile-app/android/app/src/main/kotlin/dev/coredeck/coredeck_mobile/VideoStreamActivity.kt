package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.SeekBar
import android.widget.TextView
import android.widget.Toast
import android.widget.VideoView

/**
 * Lightweight native Android HTTP Range streaming video player.
 * Streams & seeks PC videos directly over LAN/USB with CoreDeck's unified dark frosted glass controls.
 */
class VideoStreamActivity : Activity() {
    companion object {
        const val EXTRA_URL = "stream_url"
        const val EXTRA_TITLE = "stream_title"
        private const val AUTO_HIDE_MS = 3500L
        private const val PROGRESS_POLL_MS = 250L
    }

    private lateinit var videoView: VideoView
    private lateinit var topBar: LinearLayout
    private lateinit var bottomDock: LinearLayout
    private lateinit var bufferingPill: LinearLayout
    private lateinit var playPauseBtn: ImageButton
    private lateinit var seekBar: SeekBar
    private lateinit var timeLabel: TextView

    private val uiHandler = Handler(Looper.getMainLooper())
    private var controlsVisible = true
    private var isUserSeeking = false
    private var isPrepared = false

    private val hideControlsRunnable = Runnable {
        if (isPrepared && videoView.isPlaying && !isUserSeeking) {
            setControlsVisible(false)
        }
    }

    private val progressPollRunnable = object : Runnable {
        override fun run() {
            if (isPrepared && !isUserSeeking) {
                try {
                    val dur = videoView.duration.coerceAtLeast(0)
                    val pos = videoView.currentPosition.coerceIn(0, dur.coerceAtLeast(1))
                    if (dur > 0) {
                        seekBar.max = dur
                        seekBar.progress = pos
                        timeLabel.text = "${formatMs(pos)} / ${formatMs(dur)}"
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

    private fun buildGlassPill(
        radiusDp: Int = 18,
        fillArgb: Int = Color.argb(224, 16, 19, 26),
        strokeArgb: Int = Color.argb(38, 255, 255, 255),
    ): GradientDrawable {
        return GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dp(radiusDp).toFloat()
            setColor(fillArgb)
            setStroke(dp(1).coerceAtLeast(1), strokeArgb)
        }
    }

    private fun buildCircleControlBg(
        fillArgb: Int = Color.argb(24, 255, 255, 255),
        strokeArgb: Int = Color.argb(36, 255, 255, 255),
    ): GradientDrawable {
        return GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(fillArgb)
            setStroke(dp(1).coerceAtLeast(1), strokeArgb)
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
        val playing = try { videoView.isPlaying } catch (_: Exception) { false }
        playPauseBtn.setImageResource(
            if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
        )
        playPauseBtn.contentDescription = if (playing) "Jeda" else "Putar"
    }

    private fun setControlsVisible(visible: Boolean) {
        controlsVisible = visible
        uiHandler.removeCallbacks(hideControlsRunnable)
        val alphaTarget = if (visible) 1f else 0f
        if (visible) {
            topBar.visibility = View.VISIBLE
            bottomDock.visibility = View.VISIBLE
        }
        topBar.animate().alpha(alphaTarget).setDuration(180L).withEndAction {
            if (!controlsVisible) topBar.visibility = View.GONE
        }.start()
        bottomDock.animate().alpha(alphaTarget).setDuration(180L).withEndAction {
            if (!controlsVisible) bottomDock.visibility = View.GONE
        }.start()
        if (visible && isPrepared && videoView.isPlaying) {
            uiHandler.postDelayed(hideControlsRunnable, AUTO_HIDE_MS)
        }
    }

    private fun enterImmersiveDark() {
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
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

        val streamUrl = intent.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val title = intent.getStringExtra(EXTRA_TITLE)?.trim().orEmpty().ifEmpty { "Video PC" }
        if (streamUrl.isEmpty()) {
            finish()
            return
        }

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#05070B"))
        }

        videoView = VideoView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            )
            setOnClickListener {
                setControlsVisible(!controlsVisible)
            }
        }
        root.addView(videoView)

        // Dark frosted glass buffering pill
        bufferingPill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildGlassPill(radiusDp = 999)
            setPadding(dp(14), dp(10), dp(16), dp(10))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
            val spinner = ProgressBar(context).apply {
                indeterminateTintList = ColorStateList.valueOf(Color.parseColor("#10B981"))
                layoutParams = LinearLayout.LayoutParams(dp(18), dp(18))
            }
            val label = TextView(context).apply {
                text = "Memuat stream..."
                setTextColor(Color.parseColor("#E2E8F0"))
                textSize = 12.5f
                setPadding(dp(10), 0, 0, 0)
            }
            addView(spinner)
            addView(label)
        }
        root.addView(bufferingPill)

        // Top floating dark frosted glass bar
        topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildGlassPill(radiusDp = 16)
            setPadding(dp(10), dp(8), dp(14), dp(8))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            ).apply {
                setMargins(dp(16), dp(22), dp(16), 0)
            }
        }

        val closeBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
            background = buildCircleControlBg()
            setColorFilter(Color.parseColor("#E2E8F0"))
            contentDescription = "Tutup"
            layoutParams = LinearLayout.LayoutParams(dp(36), dp(36))
            setPadding(dp(8), dp(8), dp(8), dp(8))
            setOnClickListener { finish() }
        }
        val titleTv = TextView(this).apply {
            text = title
            setTextColor(Color.parseColor("#F8FAFC"))
            textSize = 14f
            typeface = Typeface.create(Typeface.SANS_SERIF, Typeface.BOLD)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(12), 0, dp(8), 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        topBar.addView(closeBtn)
        topBar.addView(titleTv)
        root.addView(topBar)

        // Bottom floating dark frosted glass playback dock (replaces legacy Android MediaController)
        bottomDock = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = buildGlassPill(radiusDp = 18)
            setPadding(dp(14), dp(10), dp(14), dp(12))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ).apply {
                setMargins(dp(16), 0, dp(16), dp(20))
            }
        }

        val seekRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        seekBar = SeekBar(this).apply {
            progressTintList = ColorStateList.valueOf(Color.parseColor("#10B981"))
            progressBackgroundTintList = ColorStateList.valueOf(Color.argb(46, 255, 255, 255))
            thumbTintList = ColorStateList.valueOf(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(sb: SeekBar?, progress: Int, fromUser: Boolean) {
                    if (fromUser && isPrepared) {
                        val dur = videoView.duration.coerceAtLeast(0)
                        timeLabel.text = "${formatMs(progress)} / ${formatMs(dur)}"
                    }
                }

                override fun onStartTrackingTouch(sb: SeekBar?) {
                    isUserSeeking = true
                    uiHandler.removeCallbacks(hideControlsRunnable)
                }

                override fun onStopTrackingTouch(sb: SeekBar?) {
                    isUserSeeking = false
                    if (isPrepared && sb != null) {
                        try { videoView.seekTo(sb.progress) } catch (_: Exception) {}
                    }
                    if (videoView.isPlaying) {
                        uiHandler.postDelayed(hideControlsRunnable, AUTO_HIDE_MS)
                    }
                }
            })
        }

        timeLabel = TextView(this).apply {
            text = "00:00 / 00:00"
            setTextColor(Color.parseColor("#CBD5E1"))
            textSize = 11.5f
            typeface = Typeface.MONOSPACE
            setPadding(dp(8), 0, 0, 0)
        }
        seekRow.addView(seekBar)
        seekRow.addView(timeLabel)

        val controlsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(8)
            }
        }

        val rewBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_media_rew)
            background = buildCircleControlBg()
            setColorFilter(Color.parseColor("#E2E8F0"))
            contentDescription = "Mundur 10 detik"
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
            setOnClickListener {
                if (isPrepared) {
                    val target = (videoView.currentPosition - 10_000).coerceAtLeast(0)
                    videoView.seekTo(target)
                    setControlsVisible(true)
                }
            }
        }

        playPauseBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_media_pause)
            background = buildCircleControlBg(
                fillArgb = Color.argb(46, 16, 185, 129),
                strokeArgb = Color.argb(140, 16, 185, 129),
            )
            setColorFilter(Color.WHITE)
            contentDescription = "Putar atau Jeda"
            layoutParams = LinearLayout.LayoutParams(dp(48), dp(48)).apply {
                marginStart = dp(18)
                marginEnd = dp(18)
            }
            setOnClickListener {
                if (!isPrepared) return@setOnClickListener
                if (videoView.isPlaying) {
                    videoView.pause()
                    uiHandler.removeCallbacks(hideControlsRunnable)
                } else {
                    videoView.start()
                    uiHandler.postDelayed(hideControlsRunnable, AUTO_HIDE_MS)
                }
                syncPlayPauseIcon()
            }
        }

        val fwdBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_media_ff)
            background = buildCircleControlBg()
            setColorFilter(Color.parseColor("#E2E8F0"))
            contentDescription = "Maju 10 detik"
            layoutParams = LinearLayout.LayoutParams(dp(40), dp(40))
            setOnClickListener {
                if (isPrepared) {
                    val dur = videoView.duration.coerceAtLeast(0)
                    val target = (videoView.currentPosition + 10_000).coerceAtMost(dur)
                    videoView.seekTo(target)
                    setControlsVisible(true)
                }
            }
        }

        controlsRow.addView(rewBtn)
        controlsRow.addView(playPauseBtn)
        controlsRow.addView(fwdBtn)

        bottomDock.addView(seekRow)
        bottomDock.addView(controlsRow)
        root.addView(bottomDock)

        setContentView(root)
        enterImmersiveDark()

        val headers = mapOf(
            "Connection" to "keep-alive",
            "Accept" to "*/*",
        )
        videoView.setVideoURI(Uri.parse(streamUrl), headers)

        videoView.setOnPreparedListener { mp ->
            isPrepared = true
            bufferingPill.visibility = View.GONE
            mp.isLooping = false
            mp.setOnInfoListener { _, what, _ ->
                when (what) {
                    MediaPlayer.MEDIA_INFO_BUFFERING_START -> {
                        bufferingPill.visibility = View.VISIBLE
                    }
                    MediaPlayer.MEDIA_INFO_BUFFERING_END,
                    MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START -> {
                        bufferingPill.visibility = View.GONE
                    }
                }
                false
            }
            videoView.start()
            syncPlayPauseIcon()
            uiHandler.removeCallbacks(progressPollRunnable)
            uiHandler.post(progressPollRunnable)
            uiHandler.postDelayed(hideControlsRunnable, AUTO_HIDE_MS)
        }

        videoView.setOnCompletionListener {
            syncPlayPauseIcon()
            setControlsVisible(true)
        }

        videoView.setOnErrorListener { _, what, extra ->
            bufferingPill.visibility = View.GONE
            Toast.makeText(
                this,
                "Gagal memutar stream video ($what/$extra). Coba unduh untuk diputar lokal.",
                Toast.LENGTH_LONG,
            ).show()
            true
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) enterImmersiveDark()
    }

    override fun onPause() {
        super.onPause()
        uiHandler.removeCallbacks(hideControlsRunnable)
        uiHandler.removeCallbacks(progressPollRunnable)
        try {
            if (videoView.isPlaying) videoView.pause()
        } catch (_: Exception) {}
    }

    override fun onResume() {
        super.onResume()
        if (isPrepared) {
            uiHandler.post(progressPollRunnable)
        }
    }

    override fun onDestroy() {
        uiHandler.removeCallbacksAndMessages(null)
        try { videoView.stopPlayback() } catch (_: Exception) {}
        super.onDestroy()
    }
}
