package dev.coredeck.coredeck_mobile

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import io.flutter.view.TextureRegistry
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Zero-copy hardware H.264 Annex-B decoder rendering directly into a Flutter SurfaceTexture.
 * Designed for ultra-low latency:
 * - Immediate output draining with zero artificial frame queuing
 * - Never corrupts P-frame chains (if queue backs up, skips cleanly to next SPS/IDR keyframe)
 * - BT.709 Full Range + KEY_LOW_LATENCY enabled on Android API 24+/30+.
 */
class H264SurfaceDecoder(
    private val textureEntry: TextureRegistry.SurfaceTextureEntry,
    private val width: Int,
    private val height: Int,
) {
    private val executor = Executors.newSingleThreadExecutor()
    private val disposed = AtomicBoolean(false)
    private val failed = AtomicBoolean(false)
    private val pendingTasks = AtomicInteger(0)
    private val frameCounter = AtomicLong(0)

    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private var waitingForKeyFrame = true

    val textureId: Long
        get() = textureEntry.id()

    fun start(): Boolean {
        return try {
            textureEntry.surfaceTexture().setDefaultBufferSize(width, height)
            val s = Surface(textureEntry.surfaceTexture())
            surface = s

            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
                format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_FULL)
                format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time priority
            }
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1536 * 1024)

            val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            mc.configure(format, s, null, 0)
            mc.start()
            codec = mc
            true
        } catch (_: Throwable) {
            failed.set(true)
            releaseSync()
            false
        }
    }

    fun decodeAsync(data: ByteArray, onError: (() -> Unit)? = null) {
        if (disposed.get() || failed.get() || data.isEmpty()) return

        // Guard against unbounded executor backlog: if > 3 frames are queued, drop to next keyframe cleanly
        // (never decode broken P-frames -> prevents blocky black/green macroblock artifacts!)
        val queued = pendingTasks.incrementAndGet()
        if (queued > 4 && !containsSpsOrIdr(data)) {
            pendingTasks.decrementAndGet()
            waitingForKeyFrame = true
            return
        }

        executor.execute {
            try {
                if (disposed.get() || failed.get()) return@execute
                val mc = codec ?: return@execute

                val isKey = containsSpsOrIdr(data)
                if (waitingForKeyFrame) {
                    if (!isKey) return@execute
                    waitingForKeyFrame = false
                }

                // Drain any already-decoded frames BEFORE queuing new input to keep latency near 0
                drainOutputsImmediate(mc)

                val inputIndex = mc.dequeueInputBuffer(15_000)
                if (inputIndex >= 0) {
                    val inputBuf = mc.getInputBuffer(inputIndex)
                    if (inputBuf != null && inputBuf.capacity() >= data.size) {
                        inputBuf.clear()
                        inputBuf.put(data)
                        val ptsUs = frameCounter.incrementAndGet() * 16_666L
                        mc.queueInputBuffer(inputIndex, 0, data.size, ptsUs, 0)
                    } else {
                        mc.queueInputBuffer(inputIndex, 0, 0, 0, 0)
                        waitingForKeyFrame = true
                    }
                } else {
                    // Input buffer full: resync cleanly on next IDR instead of corrupting P-frame chain
                    waitingForKeyFrame = true
                }

                // Immediately drain and render decoded output straight to SurfaceTexture (zero queuing)
                drainOutputsImmediate(mc)
            } catch (_: Throwable) {
                failed.set(true)
                onError?.invoke()
            } finally {
                pendingTasks.decrementAndGet()
            }
        }
    }

    private fun drainOutputsImmediate(mc: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        val readyIndices = ArrayList<Int>(4)
        var outIndex = mc.dequeueOutputBuffer(info, 0)
        while (outIndex >= 0) {
            readyIndices.add(outIndex)
            outIndex = mc.dequeueOutputBuffer(info, 0)
        }
        // Render only the newest ready frame if multiple completed together, avoiding visual stutter/queueing
        val lastIdx = readyIndices.size - 1
        for (i in readyIndices.indices) {
            mc.releaseOutputBuffer(readyIndices[i], i == lastIdx)
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        executor.execute {
            releaseSync()
        }
        executor.shutdown()
    }

    private fun releaseSync() {
        try {
            codec?.stop()
        } catch (_: Throwable) {
        }
        try {
            codec?.release()
        } catch (_: Throwable) {
        }
        codec = null

        try {
            surface?.release()
        } catch (_: Throwable) {
        }
        surface = null

        try {
            textureEntry.release()
        } catch (_: Throwable) {
        }
    }

    private fun containsSpsOrIdr(bytes: ByteArray): Boolean {
        var i = 0
        val limit = bytes.size - 4
        while (i <= limit) {
            if (bytes[i].toInt() == 0 && bytes[i + 1].toInt() == 0) {
                var nalOffset = -1
                if (bytes[i + 2].toInt() == 1) {
                    nalOffset = i + 3
                } else if (i + 4 < bytes.size && bytes[i + 2].toInt() == 0 && bytes[i + 3].toInt() == 1) {
                    nalOffset = i + 4
                }
                if (nalOffset in bytes.indices) {
                    val nalType = bytes[nalOffset].toInt() and 0x1F
                    if (nalType == 7 || nalType == 5) {
                        return true
                    }
                    i = nalOffset
                    continue
                }
            }
            i++
        }
        return false
    }
}
