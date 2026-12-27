package dev.coredeck.coredeck_mobile

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.sqrt

/**
 * Low-latency Phone-as-Mic PCM16 16kHz mono capture using Android AudioRecord.
 * Streams raw PCM16 chunks + lightweight RMS level callback. Zero work when stopped.
 */
class PhoneMicStreamer(
    private val onPcmChunk: (ByteArray) -> Unit,
    private val onLevel: ((Float) -> Unit)? = null,
) {
    companion object {
        const val SAMPLE_RATE = 16000
        private const val CHUNK_SAMPLES = 640 // 40 ms @ 16 kHz = 1280 bytes
    }

    private val running = AtomicBoolean(false)
    @Volatile
    private var recorder: AudioRecord? = null
    @Volatile
    private var workerThread: Thread? = null
    private var noiseSuppressor: NoiseSuppressor? = null
    private var echoCanceler: AcousticEchoCanceler? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false

        var rec = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuf * 2, CHUNK_SAMPLES * 4),
            )
        } catch (_: Exception) {
            null
        }

        if (rec == null || rec.state != AudioRecord.STATE_INITIALIZED) {
            try { rec?.release() } catch (_: Exception) {}
            rec = try {
                AudioRecord(
                    MediaRecorder.AudioSource.MIC,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(minBuf * 2, CHUNK_SAMPLES * 4),
                )
            } catch (_: Exception) {
                return false
            }
        }

        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            try { rec.release() } catch (_: Exception) {}
            return false
        }

        try {
            if (NoiseSuppressor.isAvailable()) {
                noiseSuppressor = NoiseSuppressor.create(rec.audioSessionId)
                noiseSuppressor?.enabled = true
            }
            if (AcousticEchoCanceler.isAvailable()) {
                echoCanceler = AcousticEchoCanceler.create(rec.audioSessionId)
                echoCanceler?.enabled = true
            }
        } catch (_: Exception) {}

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
            var levelTick = 0
            while (running.get()) {
                val r = recorder ?: break
                val read = try {
                    r.read(buf, 0, buf.size)
                } catch (_: Exception) {
                    -1
                }
                if (read > 0) {
                    val out = if (read == buf.size) buf.copyOf() else buf.copyOf(read)
                    onPcmChunk(out)

                    levelTick++
                    if (onLevel != null && levelTick % 2 == 0) {
                        var sumSq = 0.0
                        val count = read / 2
                        var i = 0
                        while (i + 1 < read) {
                            val sample = ((out[i + 1].toInt() shl 8) or (out[i].toInt() and 0xFF)).toShort().toDouble()
                            sumSq += sample * sample
                            i += 2
                        }
                        val rms = if (count > 0) sqrt(sumSq / count) / 32768.0 else 0.0
                        onLevel.invoke((rms * 6.5).toFloat().coerceIn(0f, 1f))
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
    }

    fun isRunning(): Boolean = running.get()
}
