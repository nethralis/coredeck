package dev.coredeck.coredeck_mobile

import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.pow
import kotlin.math.roundToInt

/**
 * Native Kotlin physical gamepad input capture (0% Dart hop) for CoreDeck v0.21.0.
 *
 * Wire contract (13-byte binary packet on `/ws/display/stream`, opcode 0x2):
 * - byte[0]     = 0x47 ('G')
 * - byte[1..2]  = uint16 LE buttons:
 *     0x0001 A, 0x0002 B, 0x0004 X, 0x0008 Y,
 *     0x0010 LB, 0x0020 RB, 0x0040 Back, 0x0080 Start,
 *     0x0100 L3, 0x0200 R3,
 *     0x0400 DPadUp, 0x0800 DPadDown, 0x1000 DPadLeft, 0x2000 DPadRight,
 *     0x4000 Guide
 * - byte[3..4]  = int16 LE leftX  (-32768..32767, right = +)
 * - byte[5..6]  = int16 LE leftY  (-32768..32767, up = +; negated from Android AXIS_Y)
 * - byte[7..8]  = int16 LE rightX (-32768..32767, right = +)
 * - byte[9..10] = int16 LE rightY (-32768..32767, up = +; negated from Android right-stick Y)
 * - byte[11]    = uint8 leftTrigger  (0..255)
 * - byte[12]    = uint8 rightTrigger (0..255)
 */
class GamepadInputHandler(
    private val onPacketReady: (ByteArray) -> Unit,
    private val onLeftTriggerHeldChanged: ((Boolean) -> Unit)? = null,
) {
    companion object {
        const val PACKET_MAGIC: Byte = 0x47 // 'G'
        const val PACKET_SIZE = 13

        const val BTN_A = 0x0001
        const val BTN_B = 0x0002
        const val BTN_X = 0x0004
        const val BTN_Y = 0x0008
        const val BTN_LB = 0x0010
        const val BTN_RB = 0x0020
        const val BTN_BACK = 0x0040
        const val BTN_START = 0x0080
        const val BTN_L3 = 0x0100
        const val BTN_R3 = 0x0200
        const val BTN_DPAD_UP = 0x0400
        const val BTN_DPAD_DOWN = 0x0800
        const val BTN_DPAD_LEFT = 0x1000
        const val BTN_DPAD_RIGHT = 0x2000
        const val BTN_GUIDE = 0x4000

        private const val RADIAL_DEADZONE = 0.12f
        private const val RESPONSE_EXPONENT = 1.45f
        private const val HAT_THRESHOLD = 0.5f
        private const val LT_HOLD_THRESHOLD = 64

        fun buildNeutralPacket(): ByteArray {
            val packet = ByteArray(PACKET_SIZE)
            packet[0] = PACKET_MAGIC
            return packet
        }

        fun packState(
            buttons: Int,
            leftX: Int,
            leftY: Int,
            rightX: Int,
            rightY: Int,
            leftTrigger: Int,
            rightTrigger: Int,
        ): ByteArray {
            val p = ByteArray(PACKET_SIZE)
            p[0] = PACKET_MAGIC
            val b = buttons and 0xFFFF
            p[1] = (b and 0xFF).toByte()
            p[2] = ((b ushr 8) and 0xFF).toByte()

            val lx = leftX.coerceIn(-32768, 32767)
            p[3] = (lx and 0xFF).toByte()
            p[4] = ((lx ushr 8) and 0xFF).toByte()

            val ly = leftY.coerceIn(-32768, 32767)
            p[5] = (ly and 0xFF).toByte()
            p[6] = ((ly ushr 8) and 0xFF).toByte()

            val rx = rightX.coerceIn(-32768, 32767)
            p[7] = (rx and 0xFF).toByte()
            p[8] = ((rx ushr 8) and 0xFF).toByte()

            val ry = rightY.coerceIn(-32768, 32767)
            p[9] = (ry and 0xFF).toByte()
            p[10] = ((ry ushr 8) and 0xFF).toByte()

            p[11] = leftTrigger.coerceIn(0, 255).toByte()
            p[12] = rightTrigger.coerceIn(0, 255).toByte()
            return p
        }

        fun isGamepadSource(source: Int): Boolean {
            return (source and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD ||
                (source and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK
        }

        fun isGamepadDevice(device: InputDevice?): Boolean {
            if (device == null || device.isVirtual) return false
            return isGamepadSource(device.sources)
        }
    }

    private val captureEnabled = AtomicBoolean(false)
    private val activeDeviceId = AtomicInteger(-1)
    private val stateLock = Any()

    private var keyButtons: Int = 0
    private var hatButtons: Int = 0
    private var leftX: Int = 0
    private var leftY: Int = 0
    private var rightX: Int = 0
    private var rightY: Int = 0
    private var analogLeftTrigger: Int = 0
    private var analogRightTrigger: Int = 0
    private var digitalLeftTrigger: Boolean = false
    private var digitalRightTrigger: Boolean = false
    private var lastLtHeld: Boolean = false
    private var lastSentPacket: ByteArray? = null

    fun isEnabled(): Boolean = captureEnabled.get()

    fun getActiveDeviceId(): Int = activeDeviceId.get()

    fun setCaptureEnabled(enabled: Boolean) {
        val prev = captureEnabled.getAndSet(enabled)
        if (prev && !enabled) {
            resetAndEmitNeutral(forceEmit = true)
        } else if (!prev && enabled) {
            synchronized(stateLock) {
                lastSentPacket = null
            }
        }
    }

    fun onDeviceRemoved(deviceId: Int) {
        if (deviceId == activeDeviceId.get()) {
            activeDeviceId.set(-1)
            resetAndEmitNeutral(forceEmit = true)
        }
    }

    fun resetAndEmitNeutral(forceEmit: Boolean = true) {
        var ltChanged = false
        var shouldEmit = false
        synchronized(stateLock) {
            val hadNonZero = keyButtons != 0 ||
                hatButtons != 0 ||
                leftX != 0 ||
                leftY != 0 ||
                rightX != 0 ||
                rightY != 0 ||
                analogLeftTrigger != 0 ||
                analogRightTrigger != 0 ||
                digitalLeftTrigger ||
                digitalRightTrigger
            keyButtons = 0
            hatButtons = 0
            leftX = 0
            leftY = 0
            rightX = 0
            rightY = 0
            analogLeftTrigger = 0
            analogRightTrigger = 0
            digitalLeftTrigger = false
            digitalRightTrigger = false
            if (lastLtHeld) {
                lastLtHeld = false
                ltChanged = true
            }
            val neutral = buildNeutralPacket()
            if (forceEmit || hadNonZero || lastSentPacket != null) {
                lastSentPacket = neutral
                shouldEmit = true
            }
        }
        if (ltChanged) {
            onLeftTriggerHeldChanged?.invoke(false)
        }
        if (shouldEmit) {
            onPacketReady(buildNeutralPacket())
        }
    }

    /**
     * Handles physical controller key events BEFORE Flutter / Android Back handling.
     * Strictly ignores phone Volume/Power/Home/Back keys and non-gamepad sources.
     */
    fun handleKeyEvent(event: KeyEvent): Boolean {
        if (!captureEnabled.get()) return false

        // Strictly never hijack phone hardware navigation/volume/power keys
        when (event.keyCode) {
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_VOLUME_MUTE,
            KeyEvent.KEYCODE_POWER,
            KeyEvent.KEYCODE_HOME,
            KeyEvent.KEYCODE_APP_SWITCH,
            KeyEvent.KEYCODE_CAMERA,
            KeyEvent.KEYCODE_BACK,
            -> return false
        }

        val device = event.device
        val fromGamepad = isGamepadSource(event.source) || isGamepadDevice(device)
        if (!fromGamepad) return false

        val isDown = event.action == KeyEvent.ACTION_DOWN
        val isUp = event.action == KeyEvent.ACTION_UP
        if (!isDown && !isUp) return false

        // Handle digital L2/R2 fallback for controllers that report triggers as keys
        if (event.keyCode == KeyEvent.KEYCODE_BUTTON_L2 || event.keyCode == KeyEvent.KEYCODE_BUTTON_R2) {
            if (event.repeatCount > 0) return true
            if (event.deviceId > 0) activeDeviceId.set(event.deviceId)
            val isL2 = event.keyCode == KeyEvent.KEYCODE_BUTTON_L2
            var packetToSend: ByteArray? = null
            var ltNotify: Boolean? = null
            synchronized(stateLock) {
                if (isL2) {
                    digitalLeftTrigger = isDown
                } else {
                    digitalRightTrigger = isDown
                }
                val res = buildPacketIfChangedLocked()
                packetToSend = res.first
                ltNotify = res.second
            }
            ltNotify?.let { onLeftTriggerHeldChanged?.invoke(it) }
            packetToSend?.let(onPacketReady)
            return true
        }

        val bit = mapKeyCodeToButtonBit(event.keyCode) ?: return false
        if (event.repeatCount > 0) return true
        if (event.deviceId > 0) activeDeviceId.set(event.deviceId)

        var packetToSend: ByteArray? = null
        var ltNotify: Boolean? = null
        synchronized(stateLock) {
            keyButtons = if (isDown) {
                keyButtons or bit
            } else {
                keyButtons and bit.inv()
            }
            val res = buildPacketIfChangedLocked()
            packetToSend = res.first
            ltNotify = res.second
        }
        ltNotify?.let { onLeftTriggerHeldChanged?.invoke(it) }
        packetToSend?.let(onPacketReady)
        return true
    }

    /**
     * Handles analog sticks, triggers, and D-pad hat switches across Xbox, DualSense, 8BitDo, GameSir.
     */
    fun handleGenericMotionEvent(event: MotionEvent): Boolean {
        if (!captureEnabled.get()) return false
        if (event.action != MotionEvent.ACTION_MOVE) return false
        if ((event.source and InputDevice.SOURCE_JOYSTICK) != InputDevice.SOURCE_JOYSTICK &&
            (event.source and InputDevice.SOURCE_GAMEPAD) != InputDevice.SOURCE_GAMEPAD
        ) {
            return false
        }

        val device = event.device
        if (device != null && device.isVirtual) return false
        if (event.deviceId > 0) activeDeviceId.set(event.deviceId)

        // Left stick: standard AXIS_X / AXIS_Y (negate Y so up = +)
        val rawLx = getCenteredAxis(event, device, MotionEvent.AXIS_X)
        val rawLy = -getCenteredAxis(event, device, MotionEvent.AXIS_Y)
        val (lxNorm, lyNorm) = applyRadialDeadzoneAndCurve(rawLx, rawLy)

        // Right stick: prefer AXIS_Z/AXIS_RZ (Xbox/DualSense/8BitDo/GameSir standard),
        // with automatic fallback to AXIS_RX/AXIS_RY for older/alternate HID mappings.
        val hasZ = device?.getMotionRange(MotionEvent.AXIS_Z, event.source) != null
        val hasRz = device?.getMotionRange(MotionEvent.AXIS_RZ, event.source) != null
        val hasRx = device?.getMotionRange(MotionEvent.AXIS_RX, event.source) != null
        val hasRy = device?.getMotionRange(MotionEvent.AXIS_RY, event.source) != null

        val rawRx: Float
        val rawRy: Float
        if (hasZ && hasRz) {
            val zVal = getCenteredAxis(event, device, MotionEvent.AXIS_Z)
            val rzVal = getCenteredAxis(event, device, MotionEvent.AXIS_RZ)
            if (zVal == 0f && rzVal == 0f && hasRx && hasRy) {
                rawRx = getCenteredAxis(event, device, MotionEvent.AXIS_RX)
                rawRy = -getCenteredAxis(event, device, MotionEvent.AXIS_RY)
            } else {
                rawRx = zVal
                rawRy = -rzVal
            }
        } else if (hasRx && hasRy) {
            rawRx = getCenteredAxis(event, device, MotionEvent.AXIS_RX)
            rawRy = -getCenteredAxis(event, device, MotionEvent.AXIS_RY)
        } else {
            rawRx = getCenteredAxis(event, device, MotionEvent.AXIS_Z)
            rawRy = -getCenteredAxis(event, device, MotionEvent.AXIS_RZ)
        }
        val (rxNorm, ryNorm) = applyRadialDeadzoneAndCurve(rawRx, rawRy)

        // Triggers: normalize both AXIS_LTRIGGER/RTRIGGER and AXIS_BRAKE/GAS (handles -1..1 & 0..1 quirks)
        val ltFloat = maxOf(
            readNormalizedTrigger(event, device, MotionEvent.AXIS_LTRIGGER),
            readNormalizedTrigger(event, device, MotionEvent.AXIS_BRAKE),
        )
        val rtFloat = maxOf(
            readNormalizedTrigger(event, device, MotionEvent.AXIS_RTRIGGER),
            readNormalizedTrigger(event, device, MotionEvent.AXIS_GAS),
        )

        // D-Pad Hat Switch (AXIS_HAT_X / AXIS_HAT_Y)
        val hatX = event.getAxisValue(MotionEvent.AXIS_HAT_X)
        val hatY = event.getAxisValue(MotionEvent.AXIS_HAT_Y)
        var nextHat = 0
        if (hatX <= -HAT_THRESHOLD) nextHat = nextHat or BTN_DPAD_LEFT
        else if (hatX >= HAT_THRESHOLD) nextHat = nextHat or BTN_DPAD_RIGHT
        if (hatY <= -HAT_THRESHOLD) nextHat = nextHat or BTN_DPAD_UP
        else if (hatY >= HAT_THRESHOLD) nextHat = nextHat or BTN_DPAD_DOWN

        var packetToSend: ByteArray? = null
        var ltNotify: Boolean? = null
        synchronized(stateLock) {
            hatButtons = nextHat
            leftX = floatAxisToInt16(lxNorm)
            leftY = floatAxisToInt16(lyNorm)
            rightX = floatAxisToInt16(rxNorm)
            rightY = floatAxisToInt16(ryNorm)
            analogLeftTrigger = (ltFloat * 255f).roundToInt().coerceIn(0, 255)
            analogRightTrigger = (rtFloat * 255f).roundToInt().coerceIn(0, 255)

            val res = buildPacketIfChangedLocked()
            packetToSend = res.first
            ltNotify = res.second
        }
        ltNotify?.let { onLeftTriggerHeldChanged?.invoke(it) }
        packetToSend?.let(onPacketReady)
        return true
    }

    private fun buildPacketIfChangedLocked(): Pair<ByteArray?, Boolean?> {
        val effLt = if (digitalLeftTrigger) maxOf(analogLeftTrigger, 255) else analogLeftTrigger
        val effRt = if (digitalRightTrigger) maxOf(analogRightTrigger, 255) else analogRightTrigger
        val buttons = keyButtons or hatButtons

        val ltHeldNow = effLt >= LT_HOLD_THRESHOLD
        val ltNotify = if (ltHeldNow != lastLtHeld) {
            lastLtHeld = ltHeldNow
            ltHeldNow
        } else {
            null
        }

        val packet = packState(
            buttons = buttons,
            leftX = leftX,
            leftY = leftY,
            rightX = rightX,
            rightY = rightY,
            leftTrigger = effLt,
            rightTrigger = effRt,
        )
        val prev = lastSentPacket
        if (prev != null && prev.contentEquals(packet)) {
            return Pair(null, ltNotify)
        }
        lastSentPacket = packet
        return Pair(packet, ltNotify)
    }

    private fun mapKeyCodeToButtonBit(keyCode: Int): Int? = when (keyCode) {
        KeyEvent.KEYCODE_BUTTON_A -> BTN_A
        KeyEvent.KEYCODE_BUTTON_B -> BTN_B
        KeyEvent.KEYCODE_BUTTON_X -> BTN_X
        KeyEvent.KEYCODE_BUTTON_Y -> BTN_Y
        KeyEvent.KEYCODE_BUTTON_L1 -> BTN_LB
        KeyEvent.KEYCODE_BUTTON_R1 -> BTN_RB
        KeyEvent.KEYCODE_BUTTON_SELECT -> BTN_BACK
        KeyEvent.KEYCODE_BUTTON_START -> BTN_START
        KeyEvent.KEYCODE_BUTTON_THUMBL -> BTN_L3
        KeyEvent.KEYCODE_BUTTON_THUMBR -> BTN_R3
        KeyEvent.KEYCODE_DPAD_UP -> BTN_DPAD_UP
        KeyEvent.KEYCODE_DPAD_DOWN -> BTN_DPAD_DOWN
        KeyEvent.KEYCODE_DPAD_LEFT -> BTN_DPAD_LEFT
        KeyEvent.KEYCODE_DPAD_RIGHT -> BTN_DPAD_RIGHT
        KeyEvent.KEYCODE_BUTTON_MODE -> BTN_GUIDE
        else -> null
    }

    private fun getCenteredAxis(event: MotionEvent, device: InputDevice?, axis: Int): Float {
        val value = event.getAxisValue(axis)
        val range = device?.getMotionRange(axis, event.source)
        val flat = range?.flat ?: 0f
        if (abs(value) <= flat) return 0f
        return value.coerceIn(-1f, 1f)
    }

    private fun readNormalizedTrigger(event: MotionEvent, device: InputDevice?, axis: Int): Float {
        val range = device?.getMotionRange(axis, event.source) ?: return 0f
        val raw = event.getAxisValue(axis)
        val normalized = if (range.min < -0.5f) {
            // Some DualSense/HID drivers report triggers from -1.0 (released) to +1.0 (pressed)
            ((raw + 1f) * 0.5f).coerceIn(0f, 1f)
        } else {
            raw.coerceIn(0f, 1f)
        }
        return if (normalized < 0.03f) 0f else normalized
    }

    private fun applyRadialDeadzoneAndCurve(x: Float, y: Float): Pair<Float, Float> {
        val mag = hypot(x.toDouble(), y.toDouble()).toFloat()
        if (mag <= RADIAL_DEADZONE) return Pair(0f, 0f)
        val clampedMag = mag.coerceAtMost(1f)
        val scaled = ((clampedMag - RADIAL_DEADZONE) / (1f - RADIAL_DEADZONE)).coerceIn(0f, 1f)
        val curved = scaled.pow(RESPONSE_EXPONENT)
        val nx = (x / mag) * curved
        val ny = (y / mag) * curved
        return Pair(nx.coerceIn(-1f, 1f), ny.coerceIn(-1f, 1f))
    }

    private fun floatAxisToInt16(value: Float): Int {
        val v = value.coerceIn(-1f, 1f)
        if (v == 0f) return 0
        return if (v < 0f) {
            (v * 32768f).roundToInt().coerceIn(-32768, 32767)
        } else {
            (v * 32767f).roundToInt().coerceIn(-32768, 32767)
        }
    }
}
