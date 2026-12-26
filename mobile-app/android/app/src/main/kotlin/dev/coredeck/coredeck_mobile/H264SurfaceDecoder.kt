package dev.coredeck.coredeck_mobile

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import android.view.Surface
import io.flutter.view.TextureRegistry
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Ultra-low-latency asynchronous hardware H.264 Annex-B decoder rendering directly
 * into a Flutter SurfaceTexture via MediaCodec.Callback on an URGENT_DISPLAY HandlerThread.
 *
 * Key properties:
 * - Zero polling delay: onOutputBufferAvailable renders the microsecond hardware finishes decoding.
 * - Strict GOP-aware drop-to-latest: never queues > 2 frames (<= ~33ms max buffer), resyncs cleanly
 *   on SPS/IDR keyframes so P-frame chains never corrupt into blocky artifacts.
 * - BT.709 Full Range + KEY_LOW_LATENCY + KEY_OPERATING_RATE (max clock).
 * - Measures & logs per-frame queue + hardware decode latency every 2.5s.
 */
class H264SurfaceDecoder(
    private val textureEntry: TextureRegistry.SurfaceTextureEntry,
    private val width: Int,
    private val height: Int,
    private val onError: (() -> Unit)? = null,
    private val onStats: ((Map<String, Any>) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckH264"
        private const val MAX_QUEUED_FRAMES = 2
        private const val MAX_QUEUE_AGE_NS = 100_000_000L // 100 ms
        private const val STATS_WINDOW_NS = 2_500_000_000L // 2.5 s
    }

    private data class PendingFrame(
        val data: ByteArray,
        val isKeyFrame: Boolean,
        val enqueuedNs: Long,
    )

    private val disposed = AtomicBoolean(false)
    private val failed = AtomicBoolean(false)
    private val frameCounter = AtomicLong(0)

    private val queueLock = Any()
    private val pendingFrames = ArrayDeque<PendingFrame>(4)
    private val availableInputIndices = ArrayDeque<Int>(8)
    private var waitingForKeyFrame = true

    // Maps presentationTimeUs -> (enqueuedNs, submittedNs) for accurate decode-time logging
    private val submitTimesNs = ConcurrentHashMap<Long, Long>()
    private val queueWaitTimesNs = ConcurrentHashMap<Long, Long>()

    // Rolling perf metrics (updated on codec HandlerThread)
    private var windowStartNs = System.nanoTime()
    private var decodedCount = 0
    private var droppedCount = 0
    private var sumDecodeMs = 0.0
    private var sumQueueMs = 0.0

    private var codecThread: HandlerThread? = null
    private var codecHandler: Handler? = null
    private var surface: Surface? = null
    private var codec: MediaCodec? = null

    val textureId: Long
        get() = textureEntry.id()

    fun start(): Boolean {
        return try {
            textureEntry.surfaceTexture().setDefaultBufferSize(width, height)
            val s = Surface(textureEntry.surfaceTexture())
            surface = s

            val thread = HandlerThread("CoreDeckH264Codec", Process.THREAD_PRIORITY_URGENT_DISPLAY)
            thread.start()
            val handler = Handler(thread.looper)
            codecThread = thread
            codecHandler = handler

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
                format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time
                format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            }
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2 * 1024 * 1024)

            val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            mc.setCallback(object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(mcRef: MediaCodec, index: Int) {
                    if (disposed.get() || failed.get()) return
                    synchronized(queueLock) {
                        availableInputIndices.addLast(index)
                        drainPendingToInputBuffersLocked(mcRef)
                    }
                }

                override fun onOutputBufferAvailable(
                    mcRef: MediaCodec,
                    index: Int,
                    info: MediaCodec.BufferInfo,
                ) {
                    if (disposed.get() || failed.get()) {
                        try { mcRef.releaseOutputBuffer(index, false) } catch (_: Throwable) {}
                        return
                    }

                    val nowNs = System.nanoTime()
                    val submitNs = submitTimesNs.remove(info.presentationTimeUs)
                    val queueWaitNs = queueWaitTimesNs.remove(info.presentationTimeUs)

                    try {
                        // Immediately render to SurfaceTexture on the exact microsecond decode completes
                        mcRef.releaseOutputBuffer(index, true)
                    } catch (_: Throwable) {
                        triggerFailure()
                        return
                    }

                    decodedCount++
                    if (submitNs != null) {
                        sumDecodeMs += (nowNs - submitNs) / 1_000_000.0
                    }
                    if (queueWaitNs != null) {
                        sumQueueMs += queueWaitNs / 1_000_000.0
                    }

                    maybeEmitStats(nowNs)
                }

                override fun onError(mcRef: MediaCodec, e: MediaCodec.CodecException) {
                    Log.e(TAG, "MediaCodec async error: ${e.message}")
                    triggerFailure()
                }

                override fun onOutputFormatChanged(mcRef: MediaCodec, format: MediaFormat) {
                    Log.i(TAG, "MediaCodec output format: $format")
                }
            }, handler)

            mc.configure(format, s, null, 0)
            mc.start()
            codec = mc
            true
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to start H264SurfaceDecoder: ${t.message}")
            failed.set(true)
            releaseSync()
            false
        }
    }

    /**
     * Thread-safe, non-blocking frame ingress (invoked on Flutter's background BinaryMessenger thread).
     * Never blocks the caller and never lets stale frames accumulate.
     */
    fun enqueueFrame(data: ByteArray) {
        if (disposed.get() || failed.get() || data.isEmpty()) return

        val isKey = containsSpsOrIdr(data)
        val nowNs = System.nanoTime()

        synchronized(queueLock) {
            if (disposed.get() || failed.get()) return

            if (isKey) {
                // Fresh SPS/IDR supersedes any stale queued frames immediately
                droppedCount += pendingFrames.size
                pendingFrames.clear()
                waitingForKeyFrame = false
                pendingFrames.addLast(PendingFrame(data, true, nowNs))
            } else {
                if (waitingForKeyFrame) {
                    droppedCount++
                    return
                }

                val head = pendingFrames.peekFirst()
                val staleHead = head != null && (nowNs - head.enqueuedNs) > MAX_QUEUE_AGE_NS
                if (pendingFrames.size >= MAX_QUEUED_FRAMES || staleHead) {
                    // Decoder fell behind -> drop stale P-frames and resync cleanly on next IDR
                    droppedCount += pendingFrames.size + 1
                    pendingFrames.clear()
                    waitingForKeyFrame = true
                    return
                }

                pendingFrames.addLast(PendingFrame(data, false, nowNs))
            }

            val mc = codec ?: return
            drainPendingToInputBuffersLocked(mc)
        }
    }

    private fun drainPendingToInputBuffersLocked(mc: MediaCodec) {
        while (pendingFrames.isNotEmpty() && availableInputIndices.isNotEmpty()) {
            val frame = pendingFrames.removeFirst()
            if (waitingForKeyFrame && !frame.isKeyFrame) {
                droppedCount++
                continue
            }

            val inputIndex = availableInputIndices.removeFirst()
            try {
                val inputBuf = mc.getInputBuffer(inputIndex)
                if (inputBuf != null && inputBuf.capacity() >= frame.data.size) {
                    inputBuf.clear()
                    inputBuf.put(frame.data)

                    val ptsUs = frameCounter.incrementAndGet() * 16_666L
                    val nowNs = System.nanoTime()
                    submitTimesNs[ptsUs] = nowNs
                    queueWaitTimesNs[ptsUs] = (nowNs - frame.enqueuedNs).coerceAtLeast(0L)

                    val flags = if (frame.isKeyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    mc.queueInputBuffer(inputIndex, 0, frame.data.size, ptsUs, flags)
                    waitingForKeyFrame = false
                } else {
                    mc.queueInputBuffer(inputIndex, 0, 0, 0, 0)
                    waitingForKeyFrame = true
                    droppedCount++
                }
            } catch (t: Throwable) {
                Log.e(TAG, "queueInputBuffer failed: ${t.message}")
                triggerFailure()
                return
            }
        }
    }

    private fun maybeEmitStats(nowNs: Long) {
        val elapsedNs = nowNs - windowStartNs
        if (elapsedNs < STATS_WINDOW_NS || decodedCount == 0) return

        val elapsedSec = elapsedNs / 1_000_000_000.0
        val fps = decodedCount / elapsedSec
        val avgDecodeMs = sumDecodeMs / decodedCount
        val avgQueueMs = sumQueueMs / decodedCount
        val dropped = droppedCount

        Log.i(
            TAG,
            String.format(
                "perf fps=%.1f avgDecode=%.1fms avgQueue=%.1fms drop=%d",
                fps,
                avgDecodeMs,
                avgQueueMs,
                dropped,
            ),
        )

        onStats?.invoke(
            mapOf(
                "decodedFps" to Math.round(fps * 10.0) / 10.0,
                "avgDecodeMs" to Math.round(avgDecodeMs * 10.0) / 10.0,
                "avgQueueMs" to Math.round(avgQueueMs * 10.0) / 10.0,
                "droppedFrames" to dropped,
            ),
        )

        windowStartNs = nowNs
        decodedCount = 0
        droppedCount = 0
        sumDecodeMs = 0.0
        sumQueueMs = 0.0
        if (submitTimesNs.size > 64) submitTimesNs.clear()
        if (queueWaitTimesNs.size > 64) queueWaitTimesNs.clear()
    }

    private fun triggerFailure() {
        if (failed.compareAndSet(false, true)) {
            onError?.invoke()
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        val handler = codecHandler
        if (handler != null) {
            handler.post {
                releaseSync()
            }
        } else {
            releaseSync()
        }
    }

    private fun releaseSync() {
        synchronized(queueLock) {
            pendingFrames.clear()
            availableInputIndices.clear()
        }
        submitTimesNs.clear()
        queueWaitTimesNs.clear()

        try { codec?.stop() } catch (_: Throwable) {}
        try { codec?.release() } catch (_: Throwable) {}
        codec = null

        try { surface?.release() } catch (_: Throwable) {}
        surface = null

        try { textureEntry.release() } catch (_: Throwable) {}

        try { codecThread?.quitSafely() } catch (_: Throwable) {}
        codecThread = null
        codecHandler = null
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
