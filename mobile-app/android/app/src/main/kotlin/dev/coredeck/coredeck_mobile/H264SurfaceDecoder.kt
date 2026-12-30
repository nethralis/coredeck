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
    private val initialTargetFps: Int = 60,
    private val onError: (() -> Unit)? = null,
    private val onStats: ((Map<String, Any>) -> Unit)? = null,
    private val onRequestIdr: (() -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckH264"
        // Burst-tolerant low-latency queue: absorbs 3-5 frame Wi-Fi A-MPDU micro-bursts
        // naturally through MediaCodec without dropping P-frames mid-GOP (prevents datamosh!),
        // and only triggers a clean hard-resync to the next IDR on genuine stalls (> 8 frames or > 350ms).
        const val MAX_QUEUED_FRAMES = 5
        const val DEFAULT_OPERATING_RATE = 120
        private const val HARD_RESYNC_MAX_FRAMES = 8
        private const val HARD_RESYNC_AGE_NS = 350_000_000L // 350 ms genuine stall
        private const val FIRST_STATS_WINDOW_NS = 1_000_000_000L // 1.0 s fast initial HUD emit
        private const val FIRST_STATS_MIN_FRAMES = 15
        private const val STATS_WINDOW_NS = 2_500_000_000L // 2.5 s steady-state
        private const val RECOVER_COOLDOWN_NS = 3_000_000_000L // 3 s
        private const val IDR_REQUEST_COOLDOWN_NS = 750_000_000L // 750 ms
    }

    private data class PendingFrame(
        val data: ByteArray,
        val isKeyFrame: Boolean,
        val enqueuedNs: Long,
    )

    private val disposed = AtomicBoolean(false)
    private val failed = AtomicBoolean(false)
    private val reconfiguring = AtomicBoolean(false)
    @Volatile
    private var targetFps: Int = initialTargetFps.coerceIn(15, 120)
    private var lastPtsUs: Long = 0L

    private val queueLock = Any()
    private val pendingFrames = ArrayDeque<PendingFrame>(8)
    private val availableInputIndices = ArrayDeque<Int>(8)
    private var waitingForKeyFrame = true
    private var lastSpsBytes: ByteArray? = null
    private var lastRecoveryNs = 0L
    private val lastIdrRequestNs = AtomicLong(0L)
    private val rxBytesWindow = AtomicLong(0L)

    // Maps presentationTimeUs -> (enqueuedNs, submittedNs) for accurate decode-time logging
    private val submitTimesNs = ConcurrentHashMap<Long, Long>()
    private val queueWaitTimesNs = ConcurrentHashMap<Long, Long>()

    // Rolling perf metrics (updated on codec HandlerThread)
    private var windowStartNs = System.nanoTime()
    private var emittedFirstStats = false
    private var decodedCount = 0
    private var droppedCount = 0
    private var sumDecodeMs = 0.0
    private var sumQueueMs = 0.0

    private var codecThread: HandlerThread? = null
    private var codecHandler: Handler? = null
    private var codec: MediaCodec? = null
    private var activeSurface: Surface? = null

    val textureId: Long
        get() = surfaceProducer.id()

    fun start(): Boolean {
        return try {
            surfaceProducer.setSize(width, height)
            val s = surfaceProducer.getSurface()
            activeSurface = s
            applySurfaceFrameRate(s, targetFps.toFloat())

            val thread = HandlerThread("CoreDeckH264Codec", Process.THREAD_PRIORITY_URGENT_DISPLAY)
            thread.start()
            val handler = Handler(thread.looper)
            codecThread = thread
            codecHandler = handler

            val mc = createAndStartCodec(s, handler)
            codec = mc
            windowStartNs = System.nanoTime()
            emittedFirstStats = false
            Log.i(
                TAG,
                "Started H264SurfaceDecoder ${width}x${height}@${targetFps}fps producer=${surfaceProducer.javaClass.simpleName} " +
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

    /**
     * Updates the Surface preferred frame rate cadence (API 30+) when the stream switches
     * between 30 FPS and 60 FPS so Xiaomi HyperOS / LTPO panels lock cleanly without judder.
     */
    fun updateTargetFps(fps: Int) {
        val clamped = fps.coerceIn(15, 120)
        if (clamped == targetFps) return
        targetFps = clamped
        val s = activeSurface
        if (s != null && !disposed.get()) {
            applySurfaceFrameRate(s, clamped.toFloat())
        }
    }

    private fun applySurfaceFrameRate(surface: Surface, fps: Float) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            if (!surface.isValid) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                surface.setFrameRate(
                    fps,
                    Surface.FRAME_RATE_COMPATIBILITY_DEFAULT,
                    Surface.CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS,
                )
            } else {
                surface.setFrameRate(fps, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
            }
            Log.i(TAG, "Applied Surface.setFrameRate(${fps}f)")
        } catch (t: Throwable) {
            Log.w(TAG, "Surface.setFrameRate(${fps}f) skipped: ${t.message}")
        }
    }

    private fun createAndStartCodec(surface: Surface, handler: Handler): MediaCodec {
        val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val callback = object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(mcRef: MediaCodec, index: Int) {
                if (disposed.get() || failed.get() || reconfiguring.get() || mcRef !== codec) return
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
                if (disposed.get() || failed.get() || reconfiguring.get() || mcRef !== codec) {
                    try { mcRef.releaseOutputBuffer(index, false) } catch (_: Throwable) {}
                    return
                }

                val nowNs = System.nanoTime()
                val submitNs = submitTimesNs.remove(info.presentationTimeUs)
                val queueWaitNs = queueWaitTimesNs.remove(info.presentationTimeUs)

                // Never render empty/codec-config buffers to the Surface (prevents blank/white flashes)
                val shouldRender = info.size > 0 &&
                    (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0

                try {
                    // Use VSync-aligned immediate release (boolean render) instead of System.nanoTime(),
                    // which can arrive 1-2ms late at SurfaceFlinger on MediaTek c2.mtk / 120Hz panels
                    // and cause 60fps micro-stutter / visual flicker.
                    mcRef.releaseOutputBuffer(index, shouldRender)
                } catch (_: Throwable) {
                    attemptInPlaceRecoveryOrFail("releaseOutputBuffer failed")
                    return
                }

                if (shouldRender) {
                    decodedCount++
                    if (submitNs != null) {
                        sumDecodeMs += (nowNs - submitNs) / 1_000_000.0
                    }
                    if (queueWaitNs != null) {
                        sumQueueMs += queueWaitNs / 1_000_000.0
                    }
                    maybeEmitStats(nowNs)
                }
            }

            override fun onError(mcRef: MediaCodec, e: MediaCodec.CodecException) {
                if (disposed.get() || mcRef !== codec) return
                Log.e(TAG, "MediaCodec async error: ${e.message} (transient=${e.isTransient}, recoverable=${e.isRecoverable})")
                attemptInPlaceRecoveryOrFail("CodecException: ${e.message}")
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
        }

        configureCodecWithFallback(mc, surface, callback, handler)
        mc.start()
        return mc
    }

    /**
     * Safely resets and reconfigures MediaCodec IN-PLACE onto the existing SurfaceProducer
     * WITHOUT releasing the SurfaceProducer, keeping the last valid rendered frame on screen
     * (zero blank/white flash during QSV <-> NVENC switch, reconnect, or transient codec error).
     */
    private fun attemptInPlaceRecoveryOrFail(reason: String, keepPendingKeyFrame: Boolean = false) {
        if (disposed.get() || failed.get()) return
        val handler = codecHandler ?: run {
            triggerFailure()
            return
        }
        val nowNs = System.nanoTime()
        if (!keepPendingKeyFrame && (nowNs - lastRecoveryNs) < RECOVER_COOLDOWN_NS) {
            Log.e(TAG, "In-place codec recovery rate-limited ($reason); escalating failure")
            triggerFailure()
            return
        }
        if (!reconfiguring.compareAndSet(false, true)) return
        lastRecoveryNs = nowNs

        handler.post {
            try {
                if (disposed.get() || failed.get()) return@post
                val surface = activeSurface ?: surfaceProducer.getSurface()
                if (!surface.isValid) {
                    triggerFailure()
                    return@post
                }

                synchronized(queueLock) {
                    availableInputIndices.clear()
                    if (keepPendingKeyFrame) {
                        // Keep only the newest keyframe (and any subsequent P-frames) so recovery is instant
                        var latestKeyIdx = -1
                        val list = pendingFrames.toList()
                        for (i in list.indices.reversed()) {
                            if (list[i].isKeyFrame) {
                                latestKeyIdx = i
                                break
                            }
                        }
                        pendingFrames.clear()
                        if (latestKeyIdx >= 0) {
                            for (i in latestKeyIdx until list.size) {
                                pendingFrames.addLast(list[i])
                            }
                            waitingForKeyFrame = false
                        } else {
                            waitingForKeyFrame = true
                        }
                    } else {
                        pendingFrames.clear()
                        waitingForKeyFrame = true
                    }
                }
                submitTimesNs.clear()
                queueWaitTimesNs.clear()

                val oldCodec = codec
                codec = null
                try { oldCodec?.stop() } catch (_: Throwable) {}
                try { oldCodec?.release() } catch (_: Throwable) {}

                val fresh = createAndStartCodec(surface, handler)
                codec = fresh
                Log.i(TAG, "In-place MediaCodec reconfigure succeeded ($reason)")
            } catch (t: Throwable) {
                Log.e(TAG, "In-place MediaCodec reconfigure failed ($reason): ${t.message}")
                triggerFailure()
            } finally {
                reconfiguring.set(false)
                val mc = codec
                if (mc != null && !disposed.get() && !failed.get()) {
                    synchronized(queueLock) {
                        drainPendingToInputBuffersLocked(mc)
                    }
                }
            }
        }
    }

    private fun buildMediaFormat(
        includeLowLatency: Boolean,
        operatingRate: Int? = DEFAULT_OPERATING_RATE,
        includePriority: Boolean = includeLowLatency || operatingRate != null,
        isMtkCodec: Boolean = false,
        includeMtkVendorKeys: Boolean = false,
    ): MediaFormat {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        format.setInteger(MediaFormat.KEY_FRAME_RATE, targetFps)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            // Strictly match Windows IntelQsvStreamRunner BT.709 Limited Range (tv, video_full_range_flag=0)
            // so Android MediaCodec + Impeller Vulkan SurfaceProducer render crisp true blacks with zero fog.
            format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
        }
        if (includeLowLatency && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            } catch (_: Throwable) {}
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (includePriority) {
                try {
                    format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time
                } catch (_: Throwable) {}
            }
            if (operatingRate != null && operatingRate > 0) {
                try {
                    format.setInteger(MediaFormat.KEY_OPERATING_RATE, operatingRate)
                } catch (_: Throwable) {}
            }
        }
        if (isMtkCodec && includeMtkVendorKeys) {
            try { format.setInteger("vendor.mtk-codec2.low-latency-mode", 1) } catch (_: Throwable) {}
            try { format.setInteger("vendor.low-latency.enable", 1) } catch (_: Throwable) {}
        }
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2 * 1024 * 1024)
        return format
    }

    private fun configureCodecWithFallback(
        mc: MediaCodec,
        surface: Surface,
        callback: MediaCodec.Callback,
        handler: Handler,
    ) {
        val codecName = try { mc.name } catch (_: Throwable) { "" }
        val isMtk = codecName.lowercase().startsWith("c2.mtk")

        // Prefer explicit KEY_LOW_LATENCY=1 (API 30+) + KEY_OPERATING_RATE=120 (API 23+) over
        // Short.MAX_VALUE (32767) which MediaTek c2.mtk / older HALs can reject or silently clamp.
        // Re-attach MediaCodec.Callback after every mc.reset() so fallback stages stay async!
        val attempts = ArrayList<Pair<String, () -> MediaFormat>>(5)
        if (isMtk) {
            attempts.add(
                "mtk_ull_120" to {
                    buildMediaFormat(
                        includeLowLatency = true,
                        operatingRate = DEFAULT_OPERATING_RATE,
                        includePriority = true,
                        isMtkCodec = true,
                        includeMtkVendorKeys = true,
                    )
                },
            )
        }
        attempts.add(
            "ull_120" to {
                buildMediaFormat(
                    includeLowLatency = true,
                    operatingRate = DEFAULT_OPERATING_RATE,
                    includePriority = true,
                )
            },
        )
        attempts.add(
            "ull_no_oprate" to {
                buildMediaFormat(
                    includeLowLatency = true,
                    operatingRate = null,
                    includePriority = true,
                )
            },
        )
        attempts.add(
            "oprate_120_no_ll" to {
                buildMediaFormat(
                    includeLowLatency = false,
                    operatingRate = DEFAULT_OPERATING_RATE,
                    includePriority = true,
                )
            },
        )
        attempts.add(
            "base_safe" to {
                buildMediaFormat(
                    includeLowLatency = false,
                    operatingRate = null,
                    includePriority = false,
                )
            },
        )

        var lastError: Throwable? = null
        for ((idx, entry) in attempts.withIndex()) {
            val (label, formatBuilder) = entry
            if (idx > 0) {
                try { mc.reset() } catch (_: Throwable) {}
            }
            try {
                mc.setCallback(callback, handler)
                mc.configure(formatBuilder(), surface, null, 0)
                Log.i(TAG, "Configured H.264 decoder ($codecName) profile=$label opRate=${if (label.contains("120")) DEFAULT_OPERATING_RATE else 0}")
                return
            } catch (t: Throwable) {
                lastError = t
                Log.w(TAG, "MediaCodec configure profile=$label failed ($codecName: ${t.message}), trying fallback")
            }
        }
        throw lastError ?: IllegalStateException("MediaCodec configure failed for $codecName")
    }

    fun recordRxBytes(byteCount: Int) {
        if (byteCount > 0) {
            rxBytesWindow.addAndGet(byteCount.toLong())
        }
    }

    private fun maybeRequestIdr(nowNs: Long) {
        val prev = lastIdrRequestNs.get()
        if ((nowNs - prev) < IDR_REQUEST_COOLDOWN_NS) return
        if (lastIdrRequestNs.compareAndSet(prev, nowNs)) {
            onRequestIdr?.invoke()
        }
    }

    /**
     * Thread-safe, non-blocking frame ingress (invoked on Flutter's background BinaryMessenger thread).
     * Never blocks the caller; drops stale queued frames immediately on IDR so latency stays ultra-low.
     */
    fun enqueueFrame(data: ByteArray) {
        if (disposed.get() || failed.get() || data.isEmpty()) return

        val spsBytes = extractSpsNal(data)
        val isKey = spsBytes != null || containsSpsOrIdr(data)
        val nowNs = System.nanoTime()
        var needsSpsReconfigure = false

        var shouldRequestIdr = false

        synchronized(queueLock) {
            if (disposed.get() || failed.get()) return

            if (isKey) {
                if (spsBytes != null) {
                    val prev = lastSpsBytes
                    if (prev != null && !prev.contentEquals(spsBytes)) {
                        needsSpsReconfigure = true
                    }
                    lastSpsBytes = spsBytes
                }
                // Always drop stale queued frames ahead of a fresh IDR so we immediately
                // jump to the latest keyframe with minimum latency.
                if (pendingFrames.isNotEmpty()) {
                    droppedCount += pendingFrames.size
                    pendingFrames.clear()
                }
                waitingForKeyFrame = false
                pendingFrames.addLast(PendingFrame(data, true, nowNs))
            } else {
                if (waitingForKeyFrame) {
                    droppedCount++
                    shouldRequestIdr = true
                } else {
                    val head = pendingFrames.peekFirst()
                    val headAgeNs = if (head != null) (nowNs - head.enqueuedNs) else 0L
                    val genuineStall = pendingFrames.size > HARD_RESYNC_MAX_FRAMES || headAgeNs > HARD_RESYNC_AGE_NS
                    if (genuineStall) {
                        // Genuine stall (> 8 frames or > 350ms): NEVER drop P-frames mid-GOP and keep decoding;
                        // clear queue cleanly, lock waitingForKeyFrame = true, and request a fresh IDR.
                        droppedCount += pendingFrames.size + 1
                        pendingFrames.clear()
                        waitingForKeyFrame = true
                        shouldRequestIdr = true
                    } else {
                        // Normal Wi-Fi burst (up to 5-8 frames): let MediaCodec drain every P-frame in order
                        // so reference frames are NEVER broken (zero rainbow datamosh!).
                        pendingFrames.addLast(PendingFrame(data, false, nowNs))
                    }
                }
            }

            if (!shouldRequestIdr && !needsSpsReconfigure && !reconfiguring.get()) {
                val mc = codec ?: return
                drainPendingToInputBuffersLocked(mc)
            }
        }

        if (shouldRequestIdr) {
            maybeRequestIdr(nowNs)
            return
        }

        if (needsSpsReconfigure) {
            attemptInPlaceRecoveryOrFail("inline SPS changed", keepPendingKeyFrame = true)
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

                    // Use real monotonic arrival timestamp (microseconds) instead of fixed 16_666us
                    // fake PTS so MediaTek c2.mtk never mispredicts cadence at 30fps or 60fps.
                    val nowNs = System.nanoTime()
                    val rawPtsUs = frame.enqueuedNs / 1_000L
                    val ptsUs = if (rawPtsUs > lastPtsUs) rawPtsUs else (lastPtsUs + 1L)
                    lastPtsUs = ptsUs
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
                attemptInPlaceRecoveryOrFail("queueInputBuffer: ${t.message}")
                return
            }
        }
    }

    private fun maybeEmitStats(nowNs: Long) {
        if (decodedCount == 0) return
        val elapsedNs = nowNs - windowStartNs
        if (elapsedNs <= 0L) return
        if (!emittedFirstStats) {
            // Emit first stats callback fast (>= 1.0s OR >= 15 decoded frames) so Mini Live HUD
            // populates immediately instead of staying stuck on "-- FPS".
            if (elapsedNs < FIRST_STATS_WINDOW_NS && decodedCount < FIRST_STATS_MIN_FRAMES) return
            emittedFirstStats = true
        } else if (elapsedNs < STATS_WINDOW_NS) {
            return
        }

        val elapsedSec = maxOf(elapsedNs / 1_000_000_000.0, 0.05)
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

        val qDepth = synchronized(queueLock) { pendingFrames.size }
        val rxBytes = rxBytesWindow.getAndSet(0L)
        onStats?.invoke(
            mapOf(
                "decodedFps" to Math.round(fps * 10.0) / 10.0,
                "avgDecodeMs" to Math.round(avgDecodeMs * 10.0) / 10.0,
                "avgQueueMs" to Math.round(avgQueueMs * 10.0) / 10.0,
                "droppedFrames" to dropped,
                "queueDepth" to qDepth,
                "rxBytes" to rxBytes,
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
        val surfaceToClear = activeSurface
        activeSurface = null
        if (surfaceToClear != null) {
            applySurfaceFrameRate(surfaceToClear, 0f)
        }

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

    /**
     * Extracts the raw SPS NAL payload (type 7) from an Annex-B Access Unit if present,
     * used to detect inline encoder/stream profile switches without dropping the Surface.
     */
    private fun extractSpsNal(bytes: ByteArray): ByteArray? {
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
                    if (nalType == 7) {
                        var end = bytes.size
                        var j = nalOffset + 1
                        while (j <= limit) {
                            if (bytes[j].toInt() == 0 && bytes[j + 1].toInt() == 0 &&
                                (bytes[j + 2].toInt() == 1 || (j + 3 < bytes.size && bytes[j + 2].toInt() == 0 && bytes[j + 3].toInt() == 1))
                            ) {
                                end = j
                                break
                            }
                            j++
                        }
                        if (end > nalOffset) {
                            return bytes.copyOfRange(nalOffset, end)
                        }
                    }
                    i = nalOffset
                    continue
                }
            }
            i++
        }
        return null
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
