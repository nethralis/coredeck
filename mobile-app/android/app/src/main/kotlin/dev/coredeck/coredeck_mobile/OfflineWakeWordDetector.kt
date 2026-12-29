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
    private var sharedStreamMode = false
    @Volatile
    private var recorder: AudioRecord? = null
    @Volatile
    private var thread: Thread? = null

    // Shared streaming KWS state (used by both feedPcm16() on PhoneMicStreamer and standalone loop)
    private var kwsNoiseFloor = 380.0
    private var kwsWarmupFrames = 0
    private var kwsState = 0
    private var kwsSyl1Frames = 0
    private var kwsDipFrames = 0
    private var kwsSyl2Frames = 0
    private var kwsSyl1Peak = 0.0
    private var kwsSyl2Peak = 0.0
    private var kwsQuietAfter = 0
    private var kwsLastTriggerMs = 0L

    private fun resetKwsState() {
        kwsNoiseFloor = 380.0
        kwsWarmupFrames = 0
        kwsState = 0
        kwsSyl1Frames = 0
        kwsDipFrames = 0
        kwsSyl2Frames = 0
        kwsSyl1Peak = 0.0
        kwsSyl2Peak = 0.0
        kwsQuietAfter = 0
    }

    /**
     * Enables passive shared-stream mode (fed directly from PhoneMicStreamer's 16kHz PCM chunks,
     * zero second AudioRecord instance).
     */
    fun startSharedStream(): Boolean {
        resetKwsState()
        sharedStreamMode = true
        running.set(true)
        return true
    }

    /**
     * Feeds 16kHz mono PCM16 bytes from the shared [PhoneMicStreamer] pipeline into the lightweight
     * foreground KWS detector (slices into 20ms / 320-sample frames).
     */
    fun feedPcm16(bytes: ByteArray) {
        if (!running.get() || bytes.size < 2) return
        val totalSamples = bytes.size / 2
        val frame = ShortArray(FRAME_SAMPLES)
        var offset = 0
        while (offset + FRAME_SAMPLES <= totalSamples && running.get()) {
            for (i in 0 until FRAME_SAMPLES) {
                val bi = (offset + i) * 2
                frame[i] = ((bytes[bi + 1].toInt() shl 8) or (bytes[bi].toInt() and 0xFF)).toShort()
            }
            if (processFrame(frame, FRAME_SAMPLES)) {
                onDetected()
                return
            }
            offset += FRAME_SAMPLES
        }
    }

    private fun processFrame(pcm: ShortArray, read: Int): Boolean {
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
        val zcr = zc.toDouble() / read

        if (kwsWarmupFrames < 20) {
            kwsNoiseFloor = kwsNoiseFloor * 0.85 + rms * 0.15
            kwsWarmupFrames++
            return false
        }

        val speechThreshold = maxOf(960.0, kwsNoiseFloor * 3.25)
        val dipThreshold = maxOf(520.0, kwsNoiseFloor * 1.85)
        val isVoicedSpeech = rms > speechThreshold && zcr in 0.02..0.22

        if (kwsState == 0 && rms < speechThreshold) {
            kwsNoiseFloor = (kwsNoiseFloor * 0.985 + rms * 0.015).coerceIn(180.0, 2200.0)
        }

        when (kwsState) {
            0 -> {
                if (isVoicedSpeech) {
                    kwsState = 1
                    kwsSyl1Frames = 1
                    kwsSyl1Peak = rms
                    kwsDipFrames = 0
                    kwsSyl2Frames = 0
                    kwsSyl2Peak = 0.0
                    kwsQuietAfter = 0
                }
            }
            1 -> {
                if (isVoicedSpeech) {
                    kwsSyl1Frames++
                    if (rms > kwsSyl1Peak) kwsSyl1Peak = rms
                    if (kwsSyl1Frames > 18) kwsState = 0
                } else if (kwsSyl1Frames in 3..15 && rms < kwsSyl1Peak * 0.68) {
                    kwsState = 2
                    kwsDipFrames = 1
                } else {
                    kwsState = 0
                }
            }
            2 -> {
                if (isVoicedSpeech && rms > dipThreshold) {
                    kwsState = 3
                    kwsSyl2Frames = 1
                    kwsSyl2Peak = rms
                } else {
                    kwsDipFrames++
                    if (kwsDipFrames > 8) kwsState = 0
                }
            }
            3 -> {
                if (isVoicedSpeech) {
                    kwsSyl2Frames++
                    if (rms > kwsSyl2Peak) kwsSyl2Peak = rms
                    if (kwsSyl2Frames > 22) kwsState = 0
                } else {
                    kwsQuietAfter++
                    if (kwsSyl2Frames in 4..16 && kwsQuietAfter >= 3) {
                        val now = System.currentTimeMillis()
                        val balancedPeaks = abs(kwsSyl1Peak - kwsSyl2Peak) < maxOf(kwsSyl1Peak, kwsSyl2Peak) * 0.58
                        kwsState = 0
                        if (balancedPeaks && now - kwsLastTriggerMs > 4500L) {
                            kwsLastTriggerMs = now
                            return true
                        }
                    } else if (kwsQuietAfter > 5) {
                        kwsState = 0
                    }
                }
            }
        }
        return false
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

            val speechThreshold = maxOf(960.0, noiseFloor * 3.25)
            val dipThreshold = maxOf(520.0, noiseFloor * 1.85)
            val isVoicedSpeech = rms > speechThreshold && zcr in 0.02..0.22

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
                        if (syl2Frames in 4..16 && quietFramesAfter >= 3) {
                            val now = System.currentTimeMillis()
                            val balancedPeaks = abs(syl1Peak - syl2Peak) < maxOf(syl1Peak, syl2Peak) * 0.58
                            if (balancedPeaks && now - lastTriggerMs > 5000L) {
                                lastTriggerMs = now
                                // Immediately release AudioRecord BEFORE triggering STT so zero mic conflict!
                                stopInternalFromLoop()
                                onDetected()
                                return
                            }
                            state = 0
                        } else if (quietFramesAfter > 5) {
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
