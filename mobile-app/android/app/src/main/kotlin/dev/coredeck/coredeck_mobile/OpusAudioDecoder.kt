package dev.coredeck.coredeck_mobile

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Hardware/platform Opus audio decoder using Android's built-in `MediaCodec("audio/opus")` (API 29+).
 *
 * Configures RFC 7845 OpusHead CSD-0 plus Android's required 8-byte little-endian
 * pre-skip (CSD-1) and seek-preroll (CSD-2) buffers, decoding 20ms Opus frames into
 * raw PCM16 chunks ready for `PcmAudioPlayer`'s low-latency `AudioTrack`.
 */
class OpusAudioDecoder {
    companion object {
        private const val TAG = "CoreDeckOpusDec"
        private const val DEFAULT_PRE_SKIP_SAMPLES = 312 // Standard libopus/Concentus 48kHz lookahead
        private const val SEEK_PREROLL_NS = 80_000_000L // 80ms RFC 7845 / Android MediaCodec requirement

        fun isSupported(): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
            return try {
                val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
                codec.release()
                true
            } catch (_: Throwable) {
                false
            }
        }

        /**
         * Builds the 19-byte RFC 7845 OpusHead identification header required as MediaCodec CSD-0.
         */
        fun buildOpusHead(sampleRate: Int, channels: Int, preSkipSamples: Int = DEFAULT_PRE_SKIP_SAMPLES): ByteArray {
            val buf = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN)
            buf.put('O'.code.toByte())
            buf.put('p'.code.toByte())
            buf.put('u'.code.toByte())
            buf.put('s'.code.toByte())
            buf.put('H'.code.toByte())
            buf.put('e'.code.toByte())
            buf.put('a'.code.toByte())
            buf.put('d'.code.toByte())
            buf.put(1.toByte()) // Version 1
            buf.put(channels.coerceIn(1, 2).toByte()) // Channel count
            buf.putShort(preSkipSamples.toShort()) // Pre-skip (uint16 LE)
            buf.putInt(sampleRate) // Original input sample rate (uint32 LE)
            buf.putShort(0.toShort()) // Output gain (int16 LE)
            buf.put(0.toByte()) // Channel mapping family 0 (RTP mono/stereo)
            return buf.array()
        }

        private fun longToLittleEndianBytes(value: Long): ByteArray {
            return ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(value).array()
        }
    }

    private val lock = Any()
    private var codec: MediaCodec? = null
    private var ptsUs: Long = 0L
    private val bufferInfo = MediaCodec.BufferInfo()

    fun start(sampleRate: Int = 48000, channels: Int = 2): Boolean {
        stop()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false

        synchronized(lock) {
            return try {
                val safeRate = if (sampleRate > 0) sampleRate else 48000
                val safeChannels = channels.coerceIn(1, 2)
                val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
                val format = MediaFormat.createAudioFormat(
                    MediaFormat.MIMETYPE_AUDIO_OPUS,
                    safeRate,
                    safeChannels,
                )
                val preSkipNs = (DEFAULT_PRE_SKIP_SAMPLES.toLong() * 1_000_000_000L) / 48000L
                format.setByteBuffer("csd-0", ByteBuffer.wrap(buildOpusHead(safeRate, safeChannels)))
                format.setByteBuffer("csd-1", ByteBuffer.wrap(longToLittleEndianBytes(preSkipNs)))
                format.setByteBuffer("csd-2", ByteBuffer.wrap(longToLittleEndianBytes(SEEK_PREROLL_NS)))
                format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 4096)

                mc.configure(format, null, null, 0)
                mc.start()
                codec = mc
                ptsUs = 0L
                Log.i(TAG, "Started Android MediaCodec Opus decoder (${safeRate}Hz ${safeChannels}ch)")
                true
            } catch (t: Throwable) {
                Log.w(TAG, "Opus MediaCodec init failed, falling back to PCM16: ${t.message}")
                stopLocked()
                false
            }
        }
    }

    fun decode(opusPacket: ByteArray): ByteArray? {
        if (opusPacket.isEmpty()) return null
        synchronized(lock) {
            val mc = codec ?: return null
            return try {
                val inIdx = mc.dequeueInputBuffer(8_000L)
                if (inIdx >= 0) {
                    val inBuf = mc.getInputBuffer(inIdx)
                    if (inBuf != null && inBuf.capacity() >= opusPacket.size) {
                        inBuf.clear()
                        inBuf.put(opusPacket)
                        mc.queueInputBuffer(inIdx, 0, opusPacket.size, ptsUs, 0)
                        ptsUs += 20_000L
                    } else {
                        mc.queueInputBuffer(inIdx, 0, 0, ptsUs, 0)
                    }
                }

                var outStream: ByteArrayOutputStream? = null
                var firstResult: ByteArray? = null
                var timeoutUs = 6_000L

                while (true) {
                    val outIdx = mc.dequeueOutputBuffer(bufferInfo, timeoutUs)
                    if (outIdx >= 0) {
                        timeoutUs = 0L
                        val outBuf = mc.getOutputBuffer(outIdx)
                        if (outBuf != null && bufferInfo.size > 0) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            val chunk = ByteArray(bufferInfo.size)
                            outBuf.get(chunk)
                            if (firstResult == null) {
                                firstResult = chunk
                            } else {
                                if (outStream == null) {
                                    outStream = ByteArrayOutputStream(firstResult.size + chunk.size)
                                    outStream.write(firstResult)
                                }
                                outStream.write(chunk)
                            }
                        }
                        mc.releaseOutputBuffer(outIdx, false)
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        timeoutUs = 2_000L
                    } else {
                        break
                    }
                }

                outStream?.toByteArray() ?: firstResult
            } catch (t: Throwable) {
                Log.w(TAG, "Opus decode frame error: ${t.message}")
                null
            }
        }
    }

    fun flush() {
        synchronized(lock) {
            try {
                codec?.flush()
                ptsUs = 0L
            } catch (_: Throwable) {}
        }
    }

    fun stop() {
        synchronized(lock) {
            stopLocked()
        }
    }

    private fun stopLocked() {
        val mc = codec
        codec = null
        ptsUs = 0L
        if (mc != null) {
            try { mc.stop() } catch (_: Throwable) {}
            try { mc.release() } catch (_: Throwable) {}
        }
    }
}
