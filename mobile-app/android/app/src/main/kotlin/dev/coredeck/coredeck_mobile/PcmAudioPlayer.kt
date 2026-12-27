package dev.coredeck.coredeck_mobile

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.BlockingQueue
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dual-mode PCM16 AudioTrack player:
 * - Music / PC Audio Routing (`speechMode = false`, `allowDrop = true`):
 *   Bounded drop-oldest queue (48 chunks) + ~40ms buffer for razor-low latency.
 * - Nara Voice Speech (`speechMode = true`, `allowDrop = false`):
 *   Unbounded LinkedBlockingQueue + ~120ms AudioTrack buffer so Gemini Live 24kHz PCM bursts
 *   NEVER drop middle words or skip syllables.
 */
class PcmAudioPlayer {
    private val running = AtomicBoolean(false)
    @Volatile
    private var allowDrop: Boolean = true
    @Volatile
    private var queue: BlockingQueue<ByteArray> = ArrayBlockingQueue(48)
    @Volatile
    private var audioTrack: AudioTrack? = null
    @Volatile
    private var playbackThread: Thread? = null

    @Synchronized
    fun start(sampleRate: Int = 48000, channels: Int = 2, speechMode: Boolean = false): Boolean {
        stop()

        val safeRate = sampleRate.coerceIn(8000, 96000)
        val channelMask = if (channels <= 1) {
            AudioFormat.CHANNEL_OUT_MONO
        } else {
            AudioFormat.CHANNEL_OUT_STEREO
        }

        val minBuf = AudioTrack.getMinBufferSize(
            safeRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false

        val bytesPerFrame = (if (channels <= 1) 1 else 2) * 2
        val targetMs = if (speechMode) 120 else 40
        val targetBytes = (safeRate * bytesPerFrame * targetMs) / 1000
        val bufferBytes = maxOf(minBuf, targetBytes)

        val attrs = if (speechMode) {
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()
        } else {
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_UNKNOWN)
                .build()
        }

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(safeRate)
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

        allowDrop = !speechMode
        val activeQueue: BlockingQueue<ByteArray> = if (speechMode) {
            LinkedBlockingQueue()
        } else {
            ArrayBlockingQueue(48)
        }
        queue = activeQueue
        audioTrack = track
        running.set(true)
        try {
            track.play()
        } catch (_: Exception) {
            stop()
            return false
        }

        val thread = Thread({
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
            while (running.get()) {
                val chunk = try {
                    activeQueue.take()
                } catch (_: InterruptedException) {
                    break
                }
                if (!running.get() || chunk.isEmpty()) break
                val t = audioTrack ?: break
                try {
                    t.write(chunk, 0, chunk.size, AudioTrack.WRITE_BLOCKING)
                } catch (_: Exception) {
                    break
                }
            }
        }, if (speechMode) "CoreDeck-NaraSpeechTrack" else "CoreDeck-AudioTrack")
        thread.isDaemon = true
        playbackThread = thread
        thread.start()
        return true
    }

    fun enqueuePcm(bytes: ByteArray) {
        if (!running.get() || bytes.isEmpty()) return
        val q = queue
        if (allowDrop) {
            // Music routing: drop-oldest when saturated for razor-low latency
            while (!q.offer(bytes)) {
                q.poll()
            }
        } else {
            // Nara speech mode: NEVER drop chunks so 0 words ever skip
            q.offer(bytes)
        }
    }

    @Synchronized
    fun flush() {
        queue.clear()
        val track = audioTrack ?: return
        try {
            track.pause()
            track.flush()
            if (running.get()) {
                track.play()
            }
        } catch (_: Exception) {}
    }

    @Synchronized
    fun stop() {
        running.set(false)
        queue.clear()
        playbackThread?.interrupt()
        playbackThread = null

        val track = audioTrack
        audioTrack = null
        if (track != null) {
            try { track.pause() } catch (_: Exception) {}
            try { track.flush() } catch (_: Exception) {}
            try { track.stop() } catch (_: Exception) {}
            try { track.release() } catch (_: Exception) {}
        }
    }
}
