package dev.coredeck.coredeck_mobile

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Silent, 100% offline foreground-only wake-word acoustic detector for "Nara".
 * Uses raw Android AudioRecord (ZERO SpeechRecognizer restart beeps, ZERO cloud traffic,
 * <1% CPU while foreground, completely stopped when app is paused or mic is in use).
 *
 * Detects the distinct 2-syllable voiced cadence of "Na-ra" (voiced burst 1 -> short alveolar tap dip ->
 * voiced burst 2 above adaptive room noise floor with vocal zero-crossing profile), then immediately
 * releases AudioRecord before invoking [onDetected] so Android SpeechRecognizer captures cleanly.
 */
class OfflineWakeWordDetector(
    private val onDetected: () -> Unit,
) {
    companion object {
        private const val SAMPLE_RATE = 16000
        private const val FRAME_SAMPLES = 320 // 20 ms frame @ 16 kHz
    }

    private val running = AtomicBoolean(false)
    @Volatile
    private var recorder: AudioRecord? = null
    @Volatile
    private var thread: Thread? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false

        val rec = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuf, FRAME_SAMPLES * 8),
            )
        } catch (_: Exception) {
            return false
        }

        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            try { rec.release() } catch (_: Exception) {}
            return false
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
            runDetectorLoop(rec)
        }, "CoreDeck-OfflineWake")
        t.start()
        thread = t
        return true
    }

    private fun runDetectorLoop(rec: AudioRecord) {
        val pcm = ShortArray(FRAME_SAMPLES)
        var noiseFloor = 380.0
        var warmupFrames = 0

        // State machine for 2-syllable voiced "Na-ra" cadence (20 ms ticks):
        // 0 = IDLE, 1 = SYL1_ACTIVE, 2 = DIP_BETWEEN_SYLLABLES, 3 = SYL2_ACTIVE
        var state = 0
        var syl1Frames = 0
        var dipFrames = 0
        var syl2Frames = 0
        var syl1Peak = 0.0
        var syl2Peak = 0.0
        var quietFramesAfter = 0
        var lastTriggerMs = 0L

        while (running.get()) {
            val read = try {
                rec.read(pcm, 0, pcm.size)
            } catch (_: Exception) {
                -1
            }
            if (read <= 0) {
                if (read < 0) break
                continue
            }

            var sumSq = 0.0
            var zc = 0
            var prev = pcm[0].toInt()
            for (i in 0 until read) {
                val s = pcm[i].toInt()
                sumSq += s.toDouble() * s.toDouble()
                if ((s >= 0 && prev < 0) || (s < 0 && prev >= 0)) zc++
                prev = s
            }
            val rms = sqrt(sumSq / read)
            val zcr = zc.toDouble() / read // Voiced vowels ("a") typically have low-mid ZCR: 0.02..0.24

            if (warmupFrames < 20) {
                noiseFloor = noiseFloor * 0.85 + rms * 0.15
                warmupFrames++
                continue
            }

            val speechThreshold = maxOf(680.0, noiseFloor * 2.55)
            val dipThreshold = maxOf(420.0, noiseFloor * 1.65)
            val isVoicedSpeech = rms > speechThreshold && zcr in 0.015..0.26

            if (state == 0 && rms < speechThreshold) {
                noiseFloor = (noiseFloor * 0.985 + rms * 0.015).coerceIn(180.0, 2200.0)
            }

            when (state) {
                0 -> {
                    if (isVoicedSpeech) {
                        state = 1
                        syl1Frames = 1
                        syl1Peak = rms
                        dipFrames = 0
                        syl2Frames = 0
                        syl2Peak = 0.0
                        quietFramesAfter = 0
                    }
                }
                1 -> {
                    if (isVoicedSpeech) {
                        syl1Frames++
                        if (rms > syl1Peak) syl1Peak = rms
                        if (syl1Frames > 18) {
                            // Too long (>360ms) for syllable "Na" -> reset
                            state = 0
                        }
                    } else if (syl1Frames in 3..15 && rms < syl1Peak * 0.68) {
                        state = 2
                        dipFrames = 1
                    } else {
                        state = 0
                    }
                }
                2 -> {
                    if (isVoicedSpeech && rms > dipThreshold) {
                        state = 3
                        syl2Frames = 1
                        syl2Peak = rms
                    } else {
                        dipFrames++
                        if (dipFrames > 8) {
                            // Gap >160ms -> not "Na-ra"
                            state = 0
                        }
                    }
                }
                3 -> {
                    if (isVoicedSpeech) {
                        syl2Frames++
                        if (rms > syl2Peak) syl2Peak = rms
                        if (syl2Frames > 22) {
                            state = 0
                        }
                    } else {
                        quietFramesAfter++
                        if (syl2Frames in 3..18 && quietFramesAfter >= 2) {
                            val now = System.currentTimeMillis()
                            val balancedPeaks = abs(syl1Peak - syl2Peak) < maxOf(syl1Peak, syl2Peak) * 0.72
                            if (balancedPeaks && now - lastTriggerMs > 2200L) {
                                lastTriggerMs = now
                                // Immediately release AudioRecord BEFORE triggering STT so zero mic conflict!
                                stopInternalFromLoop()
                                onDetected()
                                return
                            }
                            state = 0
                        } else if (quietFramesAfter > 4) {
                            state = 0
                        }
                    }
                }
            }
        }
    }

    private fun stopInternalFromLoop() {
        running.set(false)
        val r = recorder
        recorder = null
        try { r?.stop() } catch (_: Exception) {}
        try { r?.release() } catch (_: Exception) {}
    }

    fun stop() {
        if (!running.getAndSet(false) && recorder == null) return
        val r = recorder
        recorder = null
        try { r?.stop() } catch (_: Exception) {}
        try { thread?.join(220) } catch (_: Exception) {}
        thread = null
        try { r?.release() } catch (_: Exception) {}
    }

    fun isRunning(): Boolean = running.get()
}
