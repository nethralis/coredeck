package dev.coredeck.coredeck_mobile

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.sqrt

/**
 * Low-latency Phone-as-Mic & Nara Hands-Free PCM16 16kHz mono capture using Android AudioRecord.
 * Uses VOICE_COMMUNICATION + hardware AcousticEchoCanceler & NoiseSuppressor, emits true unboosted
 * normalized RMS (0.0..1.0 -> accurate dBFS) and per-frame Zero-Crossing Rate (ZCR) for vocal
 * discrimination, and maintains a 400ms circular pre-roll PCM16 buffer so Hands-Free onset never
 * clips the first syllable. Zero work when stopped.
 */
class PhoneMicStreamer(
    private val onPcmChunk: (ByteArray) -> Unit,
    private val onLevel: ((Float) -> Unit)? = null,
    private val onVoiceMetrics: ((Float, Float) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckPhoneMic"
        const val SAMPLE_RATE = 16000
        private const val CHUNK_SAMPLES = 640 // 40 ms @ 16 kHz = 1280 bytes
        private const val PRE_ROLL_BYTES = SAMPLE_RATE * 2 * 400 / 1000 // 400 ms = 12,800 bytes
    }

    private val running = AtomicBoolean(false)
    @Volatile
    private var recorder: AudioRecord? = null
    @Volatile
    private var workerThread: Thread? = null
    @Volatile
    private var secondaryPcmTap: ((ByteArray) -> Unit)? = null
    private var noiseSuppressor: NoiseSuppressor? = null
    private var echoCanceler: AcousticEchoCanceler? = null

    /**
     * Attaches an in-process 16kHz PCM tap (e.g. foreground Wake-Word KWS) to share the EXACT
     * same AudioRecord stream with zero hardware contention.
     */
    fun setSecondaryPcmTap(tap: ((ByteArray) -> Unit)?) {
        secondaryPcmTap = tap
    }

    private val preRollLock = Any()
    private val preRollBuf = ByteArray(PRE_ROLL_BYTES)
    private var preRollWritePos = 0
    private var preRollFilled = 0

    private fun pushPreRoll(chunk: ByteArray) {
        if (chunk.isEmpty()) return
        synchronized(preRollLock) {
            var offset = 0
            var remaining = chunk.size
            if (remaining >= PRE_ROLL_BYTES) {
                offset = remaining - PRE_ROLL_BYTES
                remaining = PRE_ROLL_BYTES
                preRollWritePos = 0
                preRollFilled = 0
            }
            while (remaining > 0) {
                val space = PRE_ROLL_BYTES - preRollWritePos
                val toCopy = minOf(remaining, space)
                System.arraycopy(chunk, offset, preRollBuf, preRollWritePos, toCopy)
                preRollWritePos = (preRollWritePos + toCopy) % PRE_ROLL_BYTES
                preRollFilled = minOf(PRE_ROLL_BYTES, preRollFilled + toCopy)
                offset += toCopy
                remaining -= toCopy
            }
        }
    }

    /**
     * Returns an ordered snapshot of the last ~400ms of 16kHz mono PCM16 audio
     * and clears the pre-roll ring so duplicate audio is never replayed.
     */
    fun drainPreRoll(): ByteArray {
        synchronized(preRollLock) {
            if (preRollFilled <= 0) return ByteArray(0)
            val out = ByteArray(preRollFilled)
            val start = (preRollWritePos - preRollFilled + PRE_ROLL_BYTES) % PRE_ROLL_BYTES
            val firstPart = minOf(preRollFilled, PRE_ROLL_BYTES - start)
            System.arraycopy(preRollBuf, start, out, 0, firstPart)
            if (preRollFilled > firstPart) {
                System.arraycopy(preRollBuf, 0, out, firstPart, preRollFilled - firstPart)
            }
            preRollWritePos = 0
            preRollFilled = 0
            return out
        }
    }

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false

        val bufSize = maxOf(minBuf * 2, CHUNK_SAMPLES * 4)
        val preferredSources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
        var rec: AudioRecord? = null
        var selectedSource = -1
        for (src in preferredSources) {
            val candidate = try {
                AudioRecord(
                    src,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufSize,
                )
            } catch (_: Exception) {
                null
            }
            if (candidate != null && candidate.state == AudioRecord.STATE_INITIALIZED) {
                rec = candidate
                selectedSource = src
                break
            }
            try { candidate?.release() } catch (_: Exception) {}
        }

        if (rec == null || rec.state != AudioRecord.STATE_INITIALIZED) {
            try { rec?.release() } catch (_: Exception) {}
            return false
        }

        var aecActive = false
        var nsActive = false
        try {
            if (AcousticEchoCanceler.isAvailable()) {
                echoCanceler = AcousticEchoCanceler.create(rec.audioSessionId)?.apply {
                    enabled = true
                }
                aecActive = echoCanceler?.enabled == true
            }
            if (NoiseSuppressor.isAvailable()) {
                noiseSuppressor = NoiseSuppressor.create(rec.audioSessionId)?.apply {
                    enabled = true
                }
                nsActive = noiseSuppressor?.enabled == true
            }
        } catch (e: Exception) {
            Log.w(TAG, "AudioEffect setup warning: ${e.message}")
        }
        Log.i(
            TAG,
            "Started PhoneMicStreamer source=$selectedSource (VOICE_COMM=${MediaRecorder.AudioSource.VOICE_COMMUNICATION}) " +
                "session=${rec.audioSessionId} aecAvail=${AcousticEchoCanceler.isAvailable()} aecEnabled=$aecActive " +
                "nsAvail=${NoiseSuppressor.isAvailable()} nsEnabled=$nsActive",
        )

        synchronized(preRollLock) {
            preRollWritePos = 0
            preRollFilled = 0
        }

        recorder = rec
        running.set(true)

        try {
            rec.startRecording()
        } catch (_: Exception) {
            stop()
            return false
        }

        val t = Thread({
            val buf = ByteArray(CHUNK_SAMPLES * 2)
            while (running.get()) {
                val r = recorder ?: break
                val read = try {
                    r.read(buf, 0, buf.size)
                } catch (_: Exception) {
                    -1
                }
                if (read > 0) {
                    val out = if (read == buf.size) buf.copyOf() else buf.copyOf(read)
                    pushPreRoll(out)
                    secondaryPcmTap?.invoke(out)
                    onPcmChunk(out)

                    if (onLevel != null || onVoiceMetrics != null) {
                        var sumSq = 0.0
                        var zeroCrossings = 0
                        var prevSample = 0
                        val count = read / 2
                        var i = 0
                        while (i + 1 < read) {
                            val sample = ((out[i + 1].toInt() shl 8) or (out[i].toInt() and 0xFF)).toShort().toInt()
                            val d = sample.toDouble()
                            sumSq += d * d
                            if (i > 0 && ((sample >= 0 && prevSample < 0) || (sample < 0 && prevSample >= 0))) {
                                zeroCrossings++
                            }
                            prevSample = sample
                            i += 2
                        }
                        // True unboosted normalized RMS (0.0..1.0) -> accurate dBFS without artificial +16.3 dB gain
                        val rms = (if (count > 0) sqrt(sumSq / count) / 32768.0 else 0.0).toFloat().coerceIn(0f, 1f)
                        val zcr = (if (count > 1) zeroCrossings.toFloat() / (count - 1).toFloat() else 0f).coerceIn(0f, 1f)
                        onLevel?.invoke(rms)
                        onVoiceMetrics?.invoke(rms, zcr)
                    }
                } else if (read < 0) {
                    break
                }
            }
        }, "CoreDeck-PhoneMic")
        t.priority = Thread.MAX_PRIORITY - 1
        t.start()
        workerThread = t
        return true
    }

    fun stop() {
        if (!running.getAndSet(false) && recorder == null) return
        val r = recorder
        recorder = null
        try { r?.stop() } catch (_: Exception) {}
        try { workerThread?.join(250) } catch (_: Exception) {}
        workerThread = null
        try { noiseSuppressor?.release() } catch (_: Exception) {}
        noiseSuppressor = null
        try { echoCanceler?.release() } catch (_: Exception) {}
        echoCanceler = null
        try { r?.release() } catch (_: Exception) {}
        synchronized(preRollLock) {
            preRollWritePos = 0
            preRollFilled = 0
        }
    }

    fun isRunning(): Boolean = running.get()
}
