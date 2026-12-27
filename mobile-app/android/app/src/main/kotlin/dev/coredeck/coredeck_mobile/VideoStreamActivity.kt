package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.MediaController
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import android.widget.VideoView

/**
 * Lightweight native Android HTTP Range streaming video player.
 * Streams & seeks PC videos directly over LAN/USB without downloading the entire file.
 */
class VideoStreamActivity : Activity() {
    companion object {
        const val EXTRA_URL = "stream_url"
        const val EXTRA_TITLE = "stream_title"
    }

    private lateinit var videoView: VideoView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val streamUrl = intent.getStringExtra(EXTRA_URL)?.trim().orEmpty()
        val title = intent.getStringExtra(EXTRA_TITLE)?.trim().orEmpty().ifEmpty { "Video PC" }
        if (streamUrl.isEmpty()) {
            finish()
            return
        }

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        videoView = VideoView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            )
        }
        root.addView(videoView)

        val spinner = ProgressBar(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            )
        }
        root.addView(spinner)

        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(Color.parseColor("#B00A0B0E"))
            setPadding(24, 36, 24, 20)
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            )
        }

        val backBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
            setBackgroundColor(Color.TRANSPARENT)
            setColorFilter(Color.WHITE)
            setOnClickListener { finish() }
        }
        val titleTv = TextView(this).apply {
            text = title
            setTextColor(Color.WHITE)
            textSize = 15f
            maxLines = 1
            setPadding(20, 0, 12, 0)
        }
        topBar.addView(backBtn)
        topBar.addView(titleTv)
        root.addView(topBar)

        setContentView(root)

        val controller = MediaController(this)
        controller.setAnchorView(videoView)
        videoView.setMediaController(controller)

        val headers = mapOf(
            "Connection" to "keep-alive",
            "Accept" to "*/*",
        )
        videoView.setVideoURI(Uri.parse(streamUrl), headers)

        videoView.setOnPreparedListener { mp ->
            spinner.visibility = View.GONE
            mp.isLooping = false
            mp.setOnInfoListener { _, what, _ ->
                when (what) {
                    android.media.MediaPlayer.MEDIA_INFO_BUFFERING_START -> {
                        spinner.visibility = View.VISIBLE
                    }
                    android.media.MediaPlayer.MEDIA_INFO_BUFFERING_END,
                    android.media.MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START -> {
                        spinner.visibility = View.GONE
                    }
                }
                false
            }
            videoView.start()
        }
        videoView.setOnErrorListener { _, what, extra ->
            spinner.visibility = View.GONE
            Toast.makeText(
                this,
                "Gagal memutar video stream ($what/$extra). Coba Download untuk diputar lokal.",
                Toast.LENGTH_LONG,
            ).show()
            true
        }
    }

    override fun onPause() {
        super.onPause()
        try {
            if (videoView.isPlaying) videoView.pause()
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        try { videoView.stopPlayback() } catch (_: Exception) {}
        super.onDestroy()
    }
}
