package dev.coredeck.coredeck_mobile

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.view.Surface
import android.view.WindowManager
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native Kotlin Gyroscope Aiming controller (0% Dart hop, 0% CPU when disabled).
 *
 * Modes:
 * - "off": sensor strictly unregistered (0% CPU/battery)
 * - "hold_lt": registers Sensor.TYPE_GYROSCOPE ONLY while LT (or manual hold) is pressed
 * - "always": active whenever Monitor Mode capture is enabled
 *
 * Automatically flips axes for Surface.ROTATION_90 (landscapeLeft) vs
 * Surface.ROTATION_270 (landscapeRight) and maintains sub-pixel float accumulators
 * before emitting relative mouse deltas directly to NativeDisplayWsClient.sendGyroDelta(dx, dy).
 */
class GyroAimController(
    context: Context,
    private val displayRotationProvider: () -> Int,
    private val onGyroDelta: (dx: Int, dy: Int) -> Unit,
) : SensorEventListener {
    companion object {
        private const val BASE_COUNTS_PER_RADIAN = 580f
        private const val DEFAULT_DEADZONE_RAD_S = 0.02f
        private const val MAX_DEADZONE_RAD_S = 0.15f
        private const val MAX_DT_SECONDS = 0.05f
    }

    private val sensorManager: SensorManager? =
        context.applicationContext.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private val gyroSensor: Sensor? = sensorManager?.getDefaultSensor(Sensor.TYPE_GYROSCOPE)

    private val registered = AtomicBoolean(false)
    private val lock = Any()

    @Volatile
    private var captureActive: Boolean = false
    @Volatile
    private var mode: String = "off" // "off" | "hold_lt" | "always"
    @Volatile
    private var sensitivity: Float = 1.0f
    @Volatile
    private var invertX: Boolean = false
    @Volatile
    private var invertY: Boolean = false
    @Volatile
    private var deadzoneRadS: Float = DEFAULT_DEADZONE_RAD_S
    @Volatile
    private var ltHeld: Boolean = false

    private var lastTimestampNs: Long = 0L
    private var accumX: Float = 0f
    private var accumY: Float = 0f

    fun isAvailable(): Boolean = gyroSensor != null

    fun setCaptureActive(active: Boolean) {
        synchronized(lock) {
            captureActive = active
            if (!active) {
                ltHeld = false
            }
            reconcileRegistrationLocked()
        }
    }

    fun setConfig(
        newMode: String,
        newSensitivity: Float,
        newInvertX: Boolean = false,
        newInvertY: Boolean = false,
        newDeadzone: Float = DEFAULT_DEADZONE_RAD_S,
    ) {
        val normalized = when (newMode.trim().lowercase()) {
            "hold_lt", "always" -> newMode.trim().lowercase()
            else -> "off"
        }
        synchronized(lock) {
            mode = normalized
            sensitivity = newSensitivity.coerceIn(0.25f, 3.0f)
            invertX = newInvertX
            invertY = newInvertY
            deadzoneRadS = newDeadzone.coerceIn(0.0f, MAX_DEADZONE_RAD_S)
            reconcileRegistrationLocked()
        }
    }

    fun setLeftTriggerHeld(held: Boolean) {
        synchronized(lock) {
            if (ltHeld == held) return
            ltHeld = held
            reconcileRegistrationLocked()
        }
    }

    fun stop() {
        synchronized(lock) {
            captureActive = false
            ltHeld = false
            unregisterLocked()
        }
    }

    private fun shouldRunLocked(): Boolean {
        if (!captureActive || gyroSensor == null) return false
        return when (mode) {
            "always" -> true
            "hold_lt" -> ltHeld
            else -> false
        }
    }

    private fun reconcileRegistrationLocked() {
        if (shouldRunLocked()) {
            registerLocked()
        } else {
            unregisterLocked()
        }
    }

    private fun registerLocked() {
        val sm = sensorManager ?: return
        val sensor = gyroSensor ?: return
        if (registered.compareAndSet(false, true)) {
            lastTimestampNs = 0L
            accumX = 0f
            accumY = 0f
            try {
                sm.registerListener(this, sensor, SensorManager.SENSOR_DELAY_GAME)
            } catch (_: Throwable) {
                registered.set(false)
            }
        }
    }

    private fun unregisterLocked() {
        if (registered.compareAndSet(true, false)) {
            lastTimestampNs = 0L
            accumX = 0f
            accumY = 0f
            try {
                sensorManager?.unregisterListener(this)
            } catch (_: Throwable) {}
        }
    }

    override fun onSensorChanged(event: SensorEvent?) {
        if (event == null || !registered.get()) return
        val ts = event.timestamp
        val prevTs = lastTimestampNs
        lastTimestampNs = ts
        if (prevTs == 0L || ts <= prevTs) return

        val dt = ((ts - prevTs) / 1_000_000_000.0f).coerceIn(0f, MAX_DT_SECONDS)
        if (dt <= 0f) return

        val omegaX = event.values[0]
        val omegaY = event.values[1]

        // Map physical device gyro axes cleanly for landscapeLeft (ROTATION_90) vs landscapeRight (ROTATION_270).
        // In ROTATION_90 (earpiece on left): +omegaX = yaw right (+dx), +omegaY = pitch down (+dy).
        // In ROTATION_270 (earpiece on right): both axes invert by 180 degrees.
        val rotation = try {
            displayRotationProvider()
        } catch (_: Throwable) {
            Surface.ROTATION_90
        }
        val sign = when (rotation) {
            Surface.ROTATION_270 -> -1f
            Surface.ROTATION_180 -> -1f
            else -> 1f
        }

        val floor = deadzoneRadS.coerceAtLeast(0f)
        val xSign = sign * (if (invertX) -1f else 1f)
        val ySign = sign * (if (invertY) -1f else 1f)

        val yawRadS = if (kotlin.math.abs(omegaX) < floor) 0f else omegaX * xSign
        val pitchRadS = if (kotlin.math.abs(omegaY) < floor) 0f else omegaY * ySign
        if (yawRadS == 0f && pitchRadS == 0f) return

        val scale = BASE_COUNTS_PER_RADIAN * sensitivity * dt
        accumX += yawRadS * scale
        accumY += pitchRadS * scale

        val ix = accumX.toInt()
        val iy = accumY.toInt()
        if (ix != 0 || iy != 0) {
            accumX -= ix
            accumY -= iy
            onGyroDelta(ix, iy)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        // No-op
    }
}
