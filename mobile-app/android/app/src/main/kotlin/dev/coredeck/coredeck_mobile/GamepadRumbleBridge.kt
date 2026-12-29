package dev.coredeck.coredeck_mobile

import android.content.Context
import android.os.Build
import android.os.CombinedVibration
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.InputDevice
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dual-motor controller rumble passthrough bridge for CoreDeck v0.21.0.
 *
 * Receives 4-byte binary feedback `[0x52, largeMotor, smallMotor, flags]` directly
 * from `NativeDisplayWsClient` (0% Dart hop!):
 * - On Android 12+ (API 31+): drives the connected physical controller's
 *   `inputDevice.vibratorManager` with `CombinedVibration.startParallel()` for independent
 *   large/small rumble motors.
 * - Automatic fallback to phone `VibratorManager` / `Vibrator` when controller lacks motors.
 * - Built-in **1.2s anti-stuck watchdog** that automatically cancels vibration if no refresh arrives.
 */
class GamepadRumbleBridge(
    context: Context,
    private val activeDeviceIdProvider: () -> Int,
) {
    companion object {
        private const val WATCHDOG_TIMEOUT_MS = 1200L
    }

    private val appContext = context.applicationContext
    private val enabled = AtomicBoolean(true)
    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile
    private var lastVibratedDeviceId: Int = -1

    private val stopWatchdogRunnable = Runnable {
        stop()
    }

    fun setEnabled(isEnabled: Boolean) {
        enabled.set(isEnabled)
        if (!isEnabled) {
            stop()
        }
    }

    fun isEnabled(): Boolean = enabled.get()

    fun handleRumblePacket(largeMotor: Int, smallMotor: Int, flags: Int) {
        val large = largeMotor.coerceIn(0, 255)
        val small = smallMotor.coerceIn(0, 255)
        val stopRequested = (flags and 1) != 0 || (large == 0 && small == 0)

        if (!enabled.get() || stopRequested) {
            stop()
            return
        }

        mainHandler.removeCallbacks(stopWatchdogRunnable)
        mainHandler.postDelayed(stopWatchdogRunnable, WATCHDOG_TIMEOUT_MS)

        if (vibrateController(large, small)) {
            return
        }
        vibratePhoneFallback(large, small)
    }

    private fun vibrateController(large: Int, small: Int): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        val deviceId = activeDeviceIdProvider()
        if (deviceId <= 0) return false

        return try {
            val device = InputDevice.getDevice(deviceId) ?: return false
            val vm = device.vibratorManager
            val ids = vm.vibratorIds
            if (ids.isEmpty()) return false

            lastVibratedDeviceId = deviceId
            if (ids.size >= 2) {
                val parallel = CombinedVibration.startParallel()
                var added = false
                if (large > 0) {
                    parallel.addVibrator(
                        ids[0],
                        VibrationEffect.createOneShot(WATCHDOG_TIMEOUT_MS, large),
                    )
                    added = true
                }
                if (small > 0) {
                    parallel.addVibrator(
                        ids[1],
                        VibrationEffect.createOneShot(WATCHDOG_TIMEOUT_MS, small),
                    )
                    added = true
                }
                if (added) {
                    vm.vibrate(parallel.combine())
                    true
                } else {
                    vm.cancel()
                    true
                }
            } else {
                val amp = maxOf(large, small).coerceIn(1, 255)
                vm.defaultVibrator.vibrate(
                    VibrationEffect.createOneShot(WATCHDOG_TIMEOUT_MS, amp),
                )
                true
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun vibratePhoneFallback(large: Int, small: Int) {
        val amp = maxOf(large, small).coerceIn(1, 255)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = appContext.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
                val vib = vm?.defaultVibrator ?: return
                if (!vib.hasVibrator()) return
                vib.vibrate(VibrationEffect.createOneShot(WATCHDOG_TIMEOUT_MS, amp))
            } else {
                @Suppress("DEPRECATION")
                val vib = appContext.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator ?: return
                if (!vib.hasVibrator()) return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    vib.vibrate(VibrationEffect.createOneShot(WATCHDOG_TIMEOUT_MS, amp))
                } else {
                    @Suppress("DEPRECATION")
                    vib.vibrate(WATCHDOG_TIMEOUT_MS)
                }
            }
        } catch (_: Throwable) {}
    }

    fun stop() {
        mainHandler.removeCallbacks(stopWatchdogRunnable)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val idsToCancel = HashSet<Int>(2)
            val activeId = activeDeviceIdProvider()
            if (activeId > 0) idsToCancel.add(activeId)
            val lastId = lastVibratedDeviceId
            if (lastId > 0) idsToCancel.add(lastId)
            lastVibratedDeviceId = -1
            for (devId in idsToCancel) {
                try {
                    InputDevice.getDevice(devId)?.vibratorManager?.cancel()
                } catch (_: Throwable) {}
            }
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = appContext.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
                vm?.cancel()
            } else {
                @Suppress("DEPRECATION")
                val vib = appContext.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
                vib?.cancel()
            }
        } catch (_: Throwable) {}
    }
}
