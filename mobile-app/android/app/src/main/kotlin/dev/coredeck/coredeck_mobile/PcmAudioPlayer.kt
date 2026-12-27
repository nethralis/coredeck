package dev.coredeck.coredeck_mobile

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Ultra-low-latency PCM16 stereo AudioTrack player fed from CoreDeck's /ws/audio WebSocket.
 * Uses a bounded drop-oldest queue on a dedicated playback thread so network jitter never
 * accumulates multi-second audio latency and never blocks the Android UI thread.
 */
class PcmAudioPlayer {
    private val running = AtomicBoolean(false)
    private val queue = ArrayBlockingQueue<ByteArray>(48)
    @Volatile
    private var audioTrack: AudioTrack? = null
    @Volatile
    private var playbackThread: Thread? = null

    @Synchronized
    fun start(sampleRate: Int = 48000, channels: Int = 2): Boolean {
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

        // Target ~40ms low-latency buffer (smooth playback without crackle)
        val bytesPerFrame = (if (channels <= 1) 1 else 2) * 2
        val target40msBytes = (safeRate * bytesPerFrame * 40) / 1000
        val bufferBytes = maxOf(minBuf, target40msBytes)

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_UNKNOWN)
            .build()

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

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }

        val track = try {
            builder.build()
        } catch (_: Exception) {
            // Fallback without LOW_LATENCY flag on rare devices that reject it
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

        queue.clear()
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
                    queue.take()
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
        }, "CoreDeck-AudioTrack")
        thread.isDaemon = true
        playbackThread = thread
        thread.start()
        return true
    }

    fun enqueuePcm(bytes: ByteArray) {
        if (!running.get() || bytes.isEmpty()) return
        // Drop-oldest when saturated to guarantee razor-low latency
        while (!queue.offer(bytes)) {
            queue.poll()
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
