package dev.coredeck.coredeck_mobile

import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.BlockingQueue
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.abs

/**
 * Dual-mode PCM16 AudioTrack player:
 * - Music / PC Audio Routing (`speechMode = false`, `allowDrop = true`):
 *   48kHz stereo, ultra-tight bounded drop-oldest queue (6 chunks, ~60-100ms max) +
 *   low-latency AudioTrack (`PERFORMANCE_MODE_LOW_LATENCY` with safe fallback) to keep
 *   A/V sync razor-tight during ADB Turbo 60fps & Wi-Fi Eco, plus smooth gain ducking (`setVolume`).
 * - Nara Voice Speech (`speechMode = true`, `allowDrop = false`):
 *   Strictly 24kHz MONO PCM16, unbounded LinkedBlockingQueue (0 chunk drops),
 *   ~240ms AudioTrack buffer (no low-latency underrun glitches), odd-byte carry alignment
 *   so 16-bit PCM samples NEVER misalign into crackling static, ~80ms (3840 bytes)
 *   pre-buffering before starting playback, and clean transient AudioFocus management
 *   (`AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK`) without killing `musicAudioPlayer`.
 */
class PcmAudioPlayer(
    private val useTransientAudioFocus: Boolean = false,
) {
    companion object {
        // Ultra-tight PC audio queue: 6 chunks (~60-100ms max) with drop-oldest prevents
        // hundreds of ms of audio drift behind video during ADB Turbo 60fps.
        const val PC_AUDIO_QUEUE_CAPACITY = 6
        private const val SPEECH_SAMPLE_RATE = 24000
        private const val SPEECH_BYTES_PER_SAMPLE = 2
        private const val SPEECH_BUFFER_MS = 240
        private const val SPEECH_PREBUFFER_BYTES = 3840 // ~80ms at 24kHz mono PCM16
        private const val SPEECH_PREBUFFER_WAIT_MS = 45L
        private const val SPEECH_IDLE_REARM_MS = 320L
        private const val VOLUME_STEP_MS = 18L
    }

    private val running = AtomicBoolean(false)
    private val flushGeneration = AtomicInteger(0)
    private val volumeGeneration = AtomicInteger(0)
    private val hasAudioFocus = AtomicBoolean(false)
    private val carryLock = Any()
    private val focusLock = Any()
    private var hasCarryByte: Boolean = false
    private var carryByte: Byte = 0

    @Volatile
    private var audioManager: AudioManager? = null
    @Volatile
    private var activeFocusRequest: AudioFocusRequest? = null

    @Volatile
    private var currentVolume: Float = 1.0f
    @Volatile
    private var isSpeechMode: Boolean = false
    @Volatile
    private var allowDrop: Boolean = true
    @Volatile
    private var frameBytes: Int = 4
    @Volatile
    private var activeEncoding: String = "pcm16"
    @Volatile
    private var opusDecoder: OpusAudioDecoder? = null
    @Volatile
    private var queue: BlockingQueue<ByteArray> = ArrayBlockingQueue(PC_AUDIO_QUEUE_CAPACITY)
    @Volatile
    private var audioTrack: AudioTrack? = null
    @Volatile
    private var playbackThread: Thread? = null
    @Volatile
    private var volumeFadeThread: Thread? = null

    private val focusChangeListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        // Never leave Nara permanently muted or kill musicAudioPlayer on transient duck/loss
        when (focusChange) {
            AudioManager.AUDIOFOCUS_GAIN -> {
                if (isSpeechMode) {
                    currentVolume = 1.0f
                    applyTrackVolume(audioTrack, 1.0f)
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                if (isSpeechMode) {
                    applyTrackVolume(audioTrack, 0.35f)
                }
            }
        }
    }

    fun attachAudioManager(manager: AudioManager?) {
        audioManager = manager
    }

    fun isAlive(): Boolean {
        val track = audioTrack
        val thread = playbackThread
        return running.get() &&
            track != null &&
            track.state == AudioTrack.STATE_INITIALIZED &&
            thread != null &&
            thread.isAlive
    }

    private fun buildSpeechAudioAttributes(): AudioAttributes {
        return AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ASSISTANT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
    }

    private fun requestTransientFocus() {
        if (!useTransientAudioFocus) return
        val am = audioManager ?: return
        synchronized(focusLock) {
            if (hasAudioFocus.get()) return
            try {
                val res = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                        .setAudioAttributes(buildSpeechAudioAttributes())
                        .setAcceptsDelayedFocusGain(false)
                        .setWillPauseWhenDucked(false)
                        .setOnAudioFocusChangeListener(focusChangeListener)
                        .build()
                    activeFocusRequest = req
                    am.requestAudioFocus(req)
                } else {
                    @Suppress("DEPRECATION")
                    am.requestAudioFocus(
                        focusChangeListener,
                        AudioManager.STREAM_MUSIC,
                        AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                    )
                }
                if (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    hasAudioFocus.set(true)
                }
            } catch (_: Exception) {}
        }
    }

    private fun abandonTransientFocus() {
        if (!useTransientAudioFocus) return
        val am = audioManager ?: return
        synchronized(focusLock) {
            val req = activeFocusRequest
            activeFocusRequest = null
            if (!hasAudioFocus.getAndSet(false) && req == null) return
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    if (req != null) {
                        am.abandonAudioFocusRequest(req)
                    }
                } else {
                    @Suppress("DEPRECATION")
                    am.abandonAudioFocus(focusChangeListener)
                }
            } catch (_: Exception) {}
        }
    }

    /**
     * Smoothly ramps AudioTrack gain to [gain] in `[0.0f, 1.0f]` over [rampMs] milliseconds
     * so ducking/unducking laptop speaker audio during Nara mic/speech has zero clicks or pops.
     */
    fun setVolume(gain: Float, rampMs: Int = 120) {
        val target = gain.coerceIn(0.0f, 1.0f)
        val gen = volumeGeneration.incrementAndGet()
        volumeFadeThread?.interrupt()
        volumeFadeThread = null

        val startVol = currentVolume
        val track = audioTrack
        if (track == null || rampMs <= 0 || abs(target - startVol) < 0.01f) {
            currentVolume = target
            applyTrackVolume(track, target)
            return
        }

        val steps = (rampMs / VOLUME_STEP_MS.toInt()).coerceIn(2, 16)
        val thread = Thread({
            for (i in 1..steps) {
                if (volumeGeneration.get() != gen) return@Thread
                val frac = i.toFloat() / steps.toFloat()
                // Ease-out curve for crisp initial duck and silky smooth restore
                val eased = 1.0f - (1.0f - frac) * (1.0f - frac)
                val v = (startVol + (target - startVol) * eased).coerceIn(0.0f, 1.0f)
                currentVolume = v
                applyTrackVolume(audioTrack, v)
                if (i < steps) {
                    try {
                        Thread.sleep(VOLUME_STEP_MS)
                    } catch (_: InterruptedException) {
                        return@Thread
                    }
                }
            }
            if (volumeGeneration.get() == gen) {
                currentVolume = target
                applyTrackVolume(audioTrack, target)
            }
        }, "CoreDeck-AudioDuckRamp")
        thread.isDaemon = true
        volumeFadeThread = thread
        thread.start()
    }

    private fun applyTrackVolume(track: AudioTrack?, gain: Float) {
        if (track == null) return
        try {
            if (track.state == AudioTrack.STATE_INITIALIZED) {
                track.setVolume(gain.coerceIn(0.0f, 1.0f))
            }
        } catch (_: Exception) {}
    }

    @Synchronized
    fun start(
        sampleRate: Int = 48000,
        channels: Int = 2,
        speechMode: Boolean = false,
        encoding: String = "pcm16",
    ): Boolean {
        stop()

        val effectiveRate = if (speechMode) {
            SPEECH_SAMPLE_RATE
        } else {
            sampleRate.coerceIn(8000, 96000)
        }
        val effectiveChannels = if (speechMode) 1 else (if (channels <= 1) 1 else 2)
        val wantOpus = !speechMode && encoding.trim().equals("opus", ignoreCase = true)
        if (wantOpus) {
            val dec = OpusAudioDecoder()
            if (!dec.start(effectiveRate, effectiveChannels)) {
                return false
            }
            opusDecoder = dec
            activeEncoding = "opus"
        } else {
            activeEncoding = "pcm16"
        }
        val channelMask = if (effectiveChannels == 1) {
            AudioFormat.CHANNEL_OUT_MONO
        } else {
            AudioFormat.CHANNEL_OUT_STEREO
        }

        val minBuf = AudioTrack.getMinBufferSize(
            effectiveRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false

        val bytesPerFrame = effectiveChannels * SPEECH_BYTES_PER_SAMPLE
        frameBytes = bytesPerFrame
        val bufferBytes = if (speechMode) {
            val target240ms = (SPEECH_SAMPLE_RATE * bytesPerFrame * SPEECH_BUFFER_MS) / 1000
            val raw = maxOf(minBuf * 2, target240ms)
            // Ensure buffer size is a multiple of frame size (even for mono PCM16)
            ((raw + bytesPerFrame - 1) / bytesPerFrame) * bytesPerFrame
        } else {
            val target40ms = (effectiveRate * bytesPerFrame * 40) / 1000
            maxOf(minBuf, target40ms)
        }

        val attrs = if (speechMode) {
            buildSpeechAudioAttributes()
        } else {
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_UNKNOWN)
                .build()
        }

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(effectiveRate)
            .setChannelMask(channelMask)
            .build()

        val builder = AudioTrack.Builder()
            .setAudioAttributes(attrs)
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)

        if (!speechMode && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }

        val track = try {
            builder.build()
        } catch (_: Exception) {
            try {
                AudioTrack.Builder()
                    .setAudioAttributes(attrs)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(bufferBytes)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
            } catch (_: Exception) {
                return false
            }
        }

        if (track.state != AudioTrack.STATE_INITIALIZED) {
            try { track.release() } catch (_: Exception) {}
            return false
        }

        // Clean slate reset so Nara speech NEVER starts muted or misaligned
        flushGeneration.set(0)
        resetCarryByte()
        if (speechMode) {
            currentVolume = 1.0f
        }
        isSpeechMode = speechMode
        allowDrop = !speechMode
        val activeQueue: BlockingQueue<ByteArray> = if (speechMode) {
            LinkedBlockingQueue()
        } else {
            ArrayBlockingQueue(PC_AUDIO_QUEUE_CAPACITY)
        }
        queue = activeQueue
        audioTrack = track
        applyTrackVolume(track, currentVolume)
        running.set(true)

        if (!speechMode) {
            try {
                track.play()
            } catch (_: Exception) {
                stop()
                return false
            }
        }

        val thread = Thread({
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
            if (speechMode) {
                runSpeechPlaybackLoop(activeQueue)
            } else {
                runMusicPlaybackLoop(activeQueue)
            }
        }, if (speechMode) "CoreDeck-NaraSpeechTrack" else "CoreDeck-AudioTrack")
        thread.isDaemon = true
        playbackThread = thread
        thread.start()
        return true
    }

    private fun runMusicPlaybackLoop(activeQueue: BlockingQueue<ByteArray>) {
        while (running.get()) {
            val chunk = try {
                activeQueue.take()
            } catch (_: InterruptedException) {
                break
            }
            if (!running.get() || chunk.isEmpty()) break
            val t = audioTrack ?: break
            val gen = flushGeneration.get()
            if (!writeFully(t, chunk, gen)) break
        }
    }

    private fun runSpeechPlaybackLoop(activeQueue: BlockingQueue<ByteArray>) {
        var needsPrebuffer = true
        try {
            while (running.get()) {
                if (needsPrebuffer) {
                    val first = try {
                        activeQueue.take()
                    } catch (_: InterruptedException) {
                        break
                    }
                    if (!running.get()) break
                    if (first.isEmpty()) continue

                    val gen = flushGeneration.get()
                    val pending = ArrayList<ByteArray>(8)
                    pending.add(first)
                    var bufferedBytes = first.size

                    // Pre-buffer ~80ms (3840 bytes) before starting AudioTrack playback to prevent underruns
                    while (running.get() &&
                        flushGeneration.get() == gen &&
                        bufferedBytes < SPEECH_PREBUFFER_BYTES
                    ) {
                        val next = try {
                            activeQueue.poll(SPEECH_PREBUFFER_WAIT_MS, TimeUnit.MILLISECONDS)
                        } catch (_: InterruptedException) {
                            return
                        } ?: break
                        if (next.isNotEmpty()) {
                            pending.add(next)
                            bufferedBytes += next.size
                        }
                    }

                    if (!running.get()) break
                    if (flushGeneration.get() != gen) continue

                    val t = audioTrack ?: break
                    requestTransientFocus()
                    currentVolume = 1.0f
                    applyTrackVolume(t, 1.0f)
                    try {
                        if (t.playState != AudioTrack.PLAYSTATE_PLAYING) {
                            t.play()
                        }
                    } catch (_: Exception) {
                        break
                    }

                    var writeOk = true
                    for (buf in pending) {
                        if (!running.get() || flushGeneration.get() != gen) {
                            writeOk = false
                            break
                        }
                        if (!writeFully(t, buf, gen)) {
                            if (flushGeneration.get() != gen) {
                                writeOk = false
                                break
                            }
                            return
                        }
                    }
                    if (writeOk && flushGeneration.get() == gen) {
                        needsPrebuffer = false
                    }
                } else {
                    val gen = flushGeneration.get()
                    val chunk = try {
                        activeQueue.poll(SPEECH_IDLE_REARM_MS, TimeUnit.MILLISECONDS)
                    } catch (_: InterruptedException) {
                        break
                    }
                    if (!running.get()) break
                    if (flushGeneration.get() != gen) {
                        abandonTransientFocus()
                        needsPrebuffer = true
                        continue
                    }
                    if (chunk == null) {
                        // End of speech burst / turn silence: release transient focus & re-arm pre-buffer
                        abandonTransientFocus()
                        needsPrebuffer = true
                        continue
                    }
                    if (chunk.isEmpty()) continue
                    val t = audioTrack ?: break
                    if (t.playState != AudioTrack.PLAYSTATE_PLAYING) {
                        requestTransientFocus()
                        applyTrackVolume(t, 1.0f)
                        try { t.play() } catch (_: Exception) { break }
                    }
                    if (!writeFully(t, chunk, gen)) {
                        if (flushGeneration.get() != gen) {
                            needsPrebuffer = true
                            continue
                        }
                        break
                    }
                }
            }
        } finally {
            abandonTransientFocus()
        }
    }

    private fun writeFully(track: AudioTrack, data: ByteArray, expectedFlushGen: Int): Boolean {
        val align = frameBytes.coerceAtLeast(2)
        var offset = 0
        val total = data.size
        while (offset < total && running.get()) {
            if (flushGeneration.get() != expectedFlushGen) {
                return false
            }
            val remaining = total - offset
            if (remaining < align) {
                // Drop misaligned trailing bytes so AudioTrack.write NEVER returns 0 / ERROR_BAD_VALUE (-2)
                // and kills runMusicPlaybackLoop permanently.
                break
            }
            val toWrite = (remaining / align) * align
            if (toWrite <= 0) break
            val written = try {
                track.write(data, offset, toWrite, AudioTrack.WRITE_BLOCKING)
            } catch (_: Exception) {
                return false
            }
            if (written <= 0) {
                return false
            }
            offset += written
        }
        return true
    }

    private fun alignPcm16Mono(bytes: ByteArray): ByteArray? {
        synchronized(carryLock) {
            val hasCarry = hasCarryByte
            val totalLen = (if (hasCarry) 1 else 0) + bytes.size
            if (totalLen < 2) {
                if (!hasCarry && bytes.isNotEmpty()) {
                    carryByte = bytes[0]
                    hasCarryByte = true
                }
                return null
            }
            val evenLen = totalLen and -2
            val out = ByteArray(evenLen)
            var outIdx = 0
            if (hasCarry) {
                out[0] = carryByte
                outIdx = 1
            }
            val copyFromBytes = evenLen - outIdx
            if (copyFromBytes > 0) {
                System.arraycopy(bytes, 0, out, outIdx, copyFromBytes)
            }
            if (totalLen > evenLen) {
                carryByte = bytes[bytes.size - 1]
                hasCarryByte = true
            } else {
                hasCarryByte = false
                carryByte = 0
            }
            return out
        }
    }

    private fun resetCarryByte() {
        synchronized(carryLock) {
            hasCarryByte = false
            carryByte = 0
        }
    }

    fun enqueuePcm(bytes: ByteArray) {
        if (!running.get() || bytes.isEmpty()) return
        val pcmBytes = if (activeEncoding == "opus") {
            val decoded = opusDecoder?.decode(bytes) ?: return
            if (decoded.isEmpty()) return
            decoded
        } else {
            bytes
        }
        val payload = if (isSpeechMode) {
            alignPcm16Mono(pcmBytes) ?: return
        } else {
            // Enforce strict PCM16 frame alignment (multiple of effectiveChannels * 2, e.g. 4 bytes for stereo)
            // so misaligned trailing bytes never poison AudioTrack.write.
            val align = frameBytes.coerceAtLeast(2)
            val alignedLen = (pcmBytes.size / align) * align
            if (alignedLen <= 0) return
            if (alignedLen == pcmBytes.size) pcmBytes else pcmBytes.copyOf(alignedLen)
        }
        val q = queue
        if (allowDrop) {
            // Music routing: drop-oldest when saturated for razor-low latency
            while (!q.offer(payload)) {
                q.poll()
            }
        } else {
            // Nara speech mode: NEVER drop chunks so 0 words ever skip
            q.offer(payload)
        }
    }

    @Synchronized
    fun flush() {
        flushGeneration.incrementAndGet()
        resetCarryByte()
        opusDecoder?.flush()
        queue.clear()
        val track = audioTrack
        if (track != null) {
            try {
                track.pause()
                track.flush()
                if (running.get() && !isSpeechMode) {
                    track.play()
                }
            } catch (_: Exception) {}
        }
        if (isSpeechMode) {
            currentVolume = 1.0f
            applyTrackVolume(track, 1.0f)
            abandonTransientFocus()
        }
    }

    @Synchronized
    fun stop() {
        running.set(false)
        flushGeneration.incrementAndGet()
        volumeGeneration.incrementAndGet()
        volumeFadeThread?.interrupt()
        volumeFadeThread = null
        resetCarryByte()
        opusDecoder?.stop()
        opusDecoder = null
        activeEncoding = "pcm16"
        queue.clear()

        val prevThread = playbackThread
        playbackThread = null
        prevThread?.interrupt()

        val track = audioTrack
        audioTrack = null
        if (track != null) {
            try { track.pause() } catch (_: Exception) {}
            try { track.flush() } catch (_: Exception) {}
            try { track.stop() } catch (_: Exception) {}
            try { track.release() } catch (_: Exception) {}
        }

        if (prevThread != null && prevThread !== Thread.currentThread()) {
            try { prevThread.join(120) } catch (_: InterruptedException) {}
        }

        abandonTransientFocus()
        flushGeneration.set(0)
        currentVolume = 1.0f
    }
}
