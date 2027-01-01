package dev.coredeck.coredeck_mobile

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.util.TypedValue
import android.view.Gravity
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import java.lang.ref.WeakReference

/**
 * Full-screen Warm Charcoal Matte + Double-Bezel Amber alarm screen for Ring My Phone.
 * Shows over lock screen and wakes the display so the user can stop the alarm in 1 tap.
 */
class PhoneRingerActivity : Activity() {
    companion object {
        @Volatile
        private var activeRef: WeakReference<PhoneRingerActivity>? = null

        fun finishIfActive() {
            activeRef?.get()?.let { act ->
                act.runOnUiThread {
                    if (!act.isFinishing) act.finish()
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeRef = WeakReference(this)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON or
                    WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
            )
        }
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        val host = intent?.getStringExtra(PhoneRingerService.EXTRA_FROM_HOST)
            ?.takeIf { it.isNotBlank() }
            ?: PhoneRingerService.currentHostName

        val dp = { v: Float ->
            TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, resources.displayMetrics).toInt()
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.parseColor("#141312"))
            setPadding(dp(28f), dp(48f), dp(28f), dp(48f))
        }

        // Double-Bezel Matte Card
        val outerBezel = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#1C1B1A"))
                cornerRadius = dp(24f).toFloat()
                setStroke(dp(1.2f), Color.parseColor("#33D9A773"))
            }
            setPadding(dp(24f), dp(32f), dp(24f), dp(28f))
        }

        val badge = TextView(this).apply {
            text = "RING MY PHONE"
            setTextColor(Color.parseColor("#D9A773"))
            textSize = 12f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            letterSpacing = 0.14f
            gravity = Gravity.CENTER
        }

        val title = TextView(this).apply {
            text = "Found Your Phone?"
            setTextColor(Color.parseColor("#F5F2EE"))
            textSize = 26f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            gravity = Gravity.CENTER
            setPadding(0, dp(14f), 0, dp(8f))
        }

        val subtitle = TextView(this).apply {
            text = "Alarm triggered from $host\n(Bypasses Silent and Vibrate modes)"
            setTextColor(Color.parseColor("#A8A29E"))
            textSize = 14f
            gravity = Gravity.CENTER
            setPadding(0, 0, 0, dp(28f))
        }

        val stopButton = Button(this).apply {
            text = "STOP ALARM"
            setTextColor(Color.parseColor("#141312"))
            textSize = 16f
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            isAllCaps = true
            background = GradientDrawable().apply {
                setColor(Color.parseColor("#D9A773"))
                cornerRadius = dp(16f).toFloat()
            }
            setPadding(dp(32f), dp(16f), dp(32f), dp(16f))
            setOnClickListener {
                PhoneRingerService.stop(applicationContext)
                finish()
            }
        }

        outerBezel.addView(badge)
        outerBezel.addView(title)
        outerBezel.addView(subtitle)
        outerBezel.addView(
            stopButton,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )

        root.addView(
            outerBezel,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ),
        )
        setContentView(root)
    }

    override fun onDestroy() {
        if (activeRef?.get() === this) {
            activeRef = null
        }
        super.onDestroy()
    }
}
