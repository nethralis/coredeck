package dev.coredeck.coredeck_mobile

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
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
 * into a Flutter SurfaceProducer (ImageReader HardwareBuffer on Impeller / API 29+,
 * automatic SurfaceTexture fallback on older APIs) via MediaCodec.Callback on an
 * URGENT_DISPLAY HandlerThread.
 *
 * Key properties:
 * - Zero polling delay: onOutputBufferAvailable renders the microsecond hardware finishes decoding.
 * - Burst-tolerant GOP-aware drop-to-latest: absorbs normal 60 FPS TCP/Wi-Fi micro-bursts
 *   (up to 8 frames / 220ms) without triggering false IDR resync freezes or sharp/blurry flashes,
 *   while still preventing latency drift on genuine stalls.
 * - BT.709 Limited Range (tv, matching Windows IntelQsvStreamRunner) + KEY_LOW_LATENCY +
 *   KEY_OPERATING_RATE (with safe fallback on picky SoCs).
 * - Measures & logs per-frame queue + hardware decode latency every 2.5s.
 */
class H264SurfaceDecoder(
    private val surfaceProducer: TextureRegistry.SurfaceProducer,
    private val width: Int,
    private val height: Int,
    private val onError: (() -> Unit)? = null,
    private val onStats: ((Map<String, Any>) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckH264"
        // Absorb normal 60 FPS TCP/Wi-Fi A-MPDU bursts (3-6 frames arriving within a few ms)
        // so we don't spuriously drop P-frames and freeze until the next IDR (up to 2s later).
        private const val MAX_QUEUED_FRAMES = 8
        private const val MAX_QUEUE_AGE_NS = 220_000_000L // 220 ms
        private const val IDR_FLUSH_AGE_NS = 50_000_000L // 50 ms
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
    private val pendingFrames = ArrayDeque<PendingFrame>(12)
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
    private var codec: MediaCodec? = null

    val textureId: Long
        get() = surfaceProducer.id()

    fun start(): Boolean {
        return try {
            surfaceProducer.setSize(width, height)
            val s = surfaceProducer.getSurface()

            val thread = HandlerThread("CoreDeckH264Codec", Process.THREAD_PRIORITY_URGENT_DISPLAY)
            thread.start()
            val handler = Handler(thread.looper)
            codecThread = thread
            codecHandler = handler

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
                        // Immediately render to SurfaceProducer on the exact microsecond decode completes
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
                    val std = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                        format.containsKey(MediaFormat.KEY_COLOR_STANDARD)
                    ) format.getInteger(MediaFormat.KEY_COLOR_STANDARD) else -1
                    val rng = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                        format.containsKey(MediaFormat.KEY_COLOR_RANGE)
                    ) format.getInteger(MediaFormat.KEY_COLOR_RANGE) else -1
                    val trc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                        format.containsKey(MediaFormat.KEY_COLOR_TRANSFER)
                    ) format.getInteger(MediaFormat.KEY_COLOR_TRANSFER) else -1
                    Log.i(TAG, "MediaCodec output format (std=$std rng=$rng trc=$trc): $format")
                }
            }, handler)

            configureCodecWithFallback(mc, s)
            mc.start()
            codec = mc
            Log.i(
                TAG,
                "Started H264SurfaceDecoder ${width}x${height} producer=${surfaceProducer.javaClass.simpleName} " +
                    "handlesCrop=${surfaceProducer.handlesCropAndRotation()}",
            )
            true
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to start H264SurfaceDecoder: ${t.message}")
            failed.set(true)
            releaseSync()
            false
        }
    }

    private fun buildMediaFormat(includeLowLatencyHints: Boolean): MediaFormat {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            // Strictly match Windows IntelQsvStreamRunner BT.709 Limited Range (tv, video_full_range_flag=0)
            // so Android MediaCodec + Impeller Vulkan SurfaceProducer render crisp true blacks with zero fog.
            format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
        }
        if (includeLowLatencyHints) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time
                format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            }
        }
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2 * 1024 * 1024)
        return format
    }

    private fun configureCodecWithFallback(mc: MediaCodec, surface: Surface) {
        try {
            mc.configure(buildMediaFormat(includeLowLatencyHints = true), surface, null, 0)
        } catch (e: Throwable) {
            Log.w(TAG, "Low-latency MediaCodec configure failed (${e.message}), retrying base format")
            mc.reset()
            mc.configure(buildMediaFormat(includeLowLatencyHints = false), surface, null, 0)
        }
    }

    /**
     * Thread-safe, non-blocking frame ingress (invoked on Flutter's background BinaryMessenger thread).
     * Never blocks the caller and absorbs brief 60 FPS network bursts without spurious IDR drops.
     */
    fun enqueueFrame(data: ByteArray) {
        if (disposed.get() || failed.get() || data.isEmpty()) return

        val isKey = containsSpsOrIdr(data)
        val nowNs = System.nanoTime()

        synchronized(queueLock) {
            if (disposed.get() || failed.get()) return

            if (isKey) {
                // Only flush pending frames ahead of an IDR when recovering or genuinely backed up;
                // preserves smooth motion if 1-2 fresh P-frames (<50ms) arrived in the same burst.
                if (pendingFrames.isNotEmpty()) {
                    val head = pendingFrames.peekFirst()
                    val headAgeNs = if (head != null) (nowNs - head.enqueuedNs) else 0L
                    if (waitingForKeyFrame || pendingFrames.size >= 3 || headAgeNs > IDR_FLUSH_AGE_NS) {
                        droppedCount += pendingFrames.size
                        pendingFrames.clear()
                    }
                }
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
                    // Decoder genuinely fell behind -> drop stale P-frames and resync cleanly on next IDR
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

        // SurfaceProducer owns its Surface (ImageReader or SurfaceTexture) and must be
        // released on the main thread for FlutterJNI texture unregistration safety.
        val mainLooper = Looper.getMainLooper()
        if (Looper.myLooper() == mainLooper) {
            try { surfaceProducer.release() } catch (_: Throwable) {}
        } else {
            Handler(mainLooper).post {
                try { surfaceProducer.release() } catch (_: Throwable) {}
            }
        }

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
