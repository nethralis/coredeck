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
 * Low-latency Phone-as-Mic (48kHz native mono PCM16) & Nara Hands-Free (16kHz mono PCM16)
 * capture using Android AudioRecord.
 * Uses VOICE_COMMUNICATION + hardware AcousticEchoCanceler & NoiseSuppressor, emits true unboosted
 * normalized RMS (0.0..1.0 -> accurate dBFS) and per-frame Zero-Crossing Rate (ZCR) for vocal
 * discrimination, and maintains a 750ms circular 16kHz pre-roll PCM16 buffer so Hands-Free onset
 * never clips the first syllable. When capturing at 48kHz, automatically provides a clean 3:1
 * box-filter downsampled 16kHz PCM16 stream to [secondaryPcmTap] (KWS / Nara) and pre-roll.
 */
class PhoneMicStreamer(
    private val onPcmChunk: (ByteArray) -> Unit,
    private val onLevel: ((Float) -> Unit)? = null,
    private val onVoiceMetrics: ((Float, Float) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckPhoneMic"
        const val SAMPLE_RATE = 16000
        const val HIGH_QUALITY_SAMPLE_RATE = 48000
        private const val CHUNK_SAMPLES_16K = 640 // 40 ms @ 16 kHz = 1280 bytes
        private const val CHUNK_SAMPLES_48K = 960 // 20 ms @ 48 kHz = 1920 bytes (3:1 -> 320 samples @ 16kHz)
        private const val PRE_ROLL_BYTES = SAMPLE_RATE * 2 * 750 / 1000 // 750 ms @ 16kHz = 24,000 bytes

        /**
         * Clean 3:1 box-filter downsampler from 48kHz mono PCM16 LE to 16kHz mono PCM16 LE.
         */
        fun downsample48kTo16kPcm16(pcm48k: ByteArray, length: Int = pcm48k.size): ByteArray {
            val safeLen = minOf(length, pcm48k.size)
            val totalSamples = safeLen / 2
            val outSamples = totalSamples / 3
            if (outSamples <= 0) return ByteArray(0)
            val out = ByteArray(outSamples * 2)
            var inByte = 0
            var outByte = 0
            for (i in 0 until outSamples) {
                val s0 = ((pcm48k[inByte + 1].toInt() shl 8) or (pcm48k[inByte].toInt() and 0xFF)).toShort().toInt()
                val s1 = ((pcm48k[inByte + 3].toInt() shl 8) or (pcm48k[inByte + 2].toInt() and 0xFF)).toShort().toInt()
                val s2 = ((pcm48k[inByte + 5].toInt() shl 8) or (pcm48k[inByte + 4].toInt() and 0xFF)).toShort().toInt()
                val avg = ((s0 + s1 + s2) / 3).coerceIn(-32768, 32767)
                out[outByte] = (avg and 0xFF).toByte()
                out[outByte + 1] = ((avg shr 8) and 0xFF).toByte()
                inByte += 6
                outByte += 2
            }
            return out
        }
    }

    private val running = AtomicBoolean(false)
    @Volatile
    private var activeRate: Int = SAMPLE_RATE
    @Volatile
    private var recorder: AudioRecord? = null
    @Volatile
    private var workerThread: Thread? = null
    @Volatile
    private var secondaryPcmTap: ((ByteArray) -> Unit)? = null
    private var noiseSuppressor: NoiseSuppressor? = null
    private var echoCanceler: AcousticEchoCanceler? = null

    fun activeSampleRate(): Int = activeRate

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
    fun start(sampleRate: Int = SAMPLE_RATE): Boolean {
        if (running.get()) return true

        val requestedRate = if (sampleRate >= 40000) HIGH_QUALITY_SAMPLE_RATE else SAMPLE_RATE
        val candidateRates = if (requestedRate == HIGH_QUALITY_SAMPLE_RATE) {
            intArrayOf(HIGH_QUALITY_SAMPLE_RATE, SAMPLE_RATE)
        } else {
            intArrayOf(SAMPLE_RATE)
        }

        val preferredSources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
        var rec: AudioRecord? = null
        var selectedSource = -1
        var selectedRate = SAMPLE_RATE
        for (rate in candidateRates) {
            val minBuf = AudioRecord.getMinBufferSize(
                rate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            if (minBuf <= 0) continue
            val chunkSamples = if (rate >= HIGH_QUALITY_SAMPLE_RATE) CHUNK_SAMPLES_48K else CHUNK_SAMPLES_16K
            val bufSize = maxOf(minBuf * 2, chunkSamples * 4)

            for (src in preferredSources) {
                val candidate = try {
                    AudioRecord(
                        src,
                        rate,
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
                    selectedRate = rate
                    break
                }
                try { candidate?.release() } catch (_: Exception) {}
            }
            if (rec != null) break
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
            "Started PhoneMicStreamer rate=${selectedRate}Hz source=$selectedSource (VOICE_COMM=${MediaRecorder.AudioSource.VOICE_COMMUNICATION}) " +
                "session=${rec.audioSessionId} aecAvail=${AcousticEchoCanceler.isAvailable()} aecEnabled=$aecActive " +
                "nsAvail=${NoiseSuppressor.isAvailable()} nsEnabled=$nsActive",
        )

        synchronized(preRollLock) {
            preRollWritePos = 0
            preRollFilled = 0
        }

        activeRate = selectedRate
        recorder = rec
        running.set(true)

        try {
            rec.startRecording()
        } catch (_: Exception) {
            stop()
            return false
        }

        val chunkSamples = if (selectedRate >= HIGH_QUALITY_SAMPLE_RATE) CHUNK_SAMPLES_48K else CHUNK_SAMPLES_16K
        val is48k = selectedRate >= HIGH_QUALITY_SAMPLE_RATE
        val t = Thread({
            val buf = ByteArray(chunkSamples * 2)
            while (running.get()) {
                val r = recorder ?: break
                val read = try {
                    r.read(buf, 0, buf.size)
                } catch (_: Exception) {
                    -1
                }
                if (read > 0) {
                    val alignedRead = read and -2
                    if (alignedRead <= 0) continue
                    val out = if (alignedRead == buf.size) buf.copyOf() else buf.copyOf(alignedRead)
                    val pcm16k = if (is48k) downsample48kTo16kPcm16(out, alignedRead) else out
                    if (pcm16k.isNotEmpty()) {
                        pushPreRoll(pcm16k)
                        secondaryPcmTap?.invoke(pcm16k)
                    }
                    onPcmChunk(out)

                    if (onLevel != null || onVoiceMetrics != null) {
                        val metricBytes = if (pcm16k.isNotEmpty()) pcm16k else out
                        val metricLen = metricBytes.size
                        var sumSq = 0.0
                        var zeroCrossings = 0
                        var prevSample = 0
                        val count = metricLen / 2
                        var i = 0
                        while (i + 1 < metricLen) {
                            val sample = ((metricBytes[i + 1].toInt() shl 8) or (metricBytes[i].toInt() and 0xFF)).toShort().toInt()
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
