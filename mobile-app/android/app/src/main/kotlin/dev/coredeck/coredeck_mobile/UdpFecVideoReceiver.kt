package dev.coredeck.coredeck_mobile

import android.os.Process
import android.util.Log
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketTimeoutException
import java.util.LinkedHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

/**
 * Moonlight-style LAN UDP + XOR FEC receiver for H.264 Annex-B Access Units.
 *
 * Wire protocol (20-byte Little-Endian header, matching Windows `UdpVideoTransport.cs`):
 * - byte[0..1]   = magic 0x43, 0x44 ("CD")
 * - byte[2]      = flags (bit 0 = isKeyFrame, bit 1 = isParity)
 * - byte[3]      = version (1)
 * - byte[4..7]   = uint32 LE sessionToken
 * - byte[8..11]  = uint32 LE frameSeq (monotonic per frame)
 * - byte[12]     = uint8 shardIndex (0..totalDataShards-1 for data, totalDataShards for XOR parity)
 * - byte[13]     = uint8 totalDataShards (1..240)
 * - byte[14..15] = uint16 LE payloadLen (max 1360)
 * - byte[16..19] = uint32 LE frameTotalBytes
 *
 * Hello punch (8 bytes, Android -> PC):
 * - [0x55, 0x44, 0x50, 0x48, sessionToken(4B LE)] ("UDPH" + token)
 *
 * UDP Ping/Pong heartbeat (20 bytes, port 51821 — immune to TCP head-of-line blocking):
 * - Ping (Android -> PC): ["UDPP", sessionToken(4B LE), pingSeq(4B LE), clientTimestampNs(8B LE)]
 * - Pong (PC -> Android): ["UDPR", sessionToken(4B LE), pingSeq(4B LE), clientTimestampNs(8B LE)]
 */
class UdpFecVideoReceiver(
    private val host: String,
    private val udpPort: Int,
    private val sessionToken: Long,
    private val onFrame: (ByteArray) -> Unit,
    private val onFallbackTcp: (String) -> Unit,
    private val onRequestIdr: (() -> Unit)? = null,
    private val onUdpPingRtt: ((rttMs: Int, pingSeq: Long) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckUdpFec"
        const val HEADER_SIZE = 20
        const val PING_PACKET_SIZE = 20
        const val MAX_SHARD_PAYLOAD = 1360
        const val MAX_DATA_SHARDS = 240
        const val MAX_UDP_FRAME_BYTES = MAX_DATA_SHARDS * MAX_SHARD_PAYLOAD
        const val MAGIC_0 = 0x43
        const val MAGIC_1 = 0x44
        const val PROTOCOL_VERSION = 1
        const val FLAG_KEY_FRAME = 0x01
        const val FLAG_PARITY = 0x02

        private const val SOCKET_SO_TIMEOUT_MS = 250
        private const val HELLO_PUNCH_COUNT = 3
        private const val HELLO_PUNCH_INTERVAL_MS = 40L
        private const val HELLO_TIMEOUT_MS = 1500L
        private const val SILENCE_TIMEOUT_MS = 3500L
        private const val UDP_PING_INTERVAL_MS = 1000L
        private const val REORDER_GRACE_MS = 16L
        private const val IDR_REQUEST_COOLDOWN_MS = 500L
        private const val FRAME_WINDOW_SIZE = 6
    }

    private class FrameBucket(
        val frameSeq: Long,
        val totalDataShards: Int,
        val frameTotalBytes: Int,
        val isKeyFrame: Boolean,
        val createdMs: Long,
    ) {
        val dataShards: Array<ByteArray?> = arrayOfNulls(totalDataShards)
        var receivedDataCount: Int = 0
        var parityShard: ByteArray? = null
        var assembledBytes: ByteArray? = null
        var completedMs: Long = 0L
        var delivered: Boolean = false
    }

    private val running = AtomicBoolean(false)
    private val fallbackNotified = AtomicBoolean(false)
    private val paused = AtomicBoolean(false)

    @Volatile
    private var socket: DatagramSocket? = null
    @Volatile
    private var recvThread: Thread? = null
    @Volatile
    private var lastPacketMs: Long = 0L
    @Volatile
    var lastUdpRttMs: Int = -1
        private set

    private val buckets = LinkedHashMap<Long, FrameBucket>(12)
    private var hasHighestSeen = false
    private var highestSeenSeq: Long = 0L
    private var hasLastDelivered = false
    private var lastDeliveredSeq: Long = 0L
    private var waitingForKeyFrame = false
    private var lastIdrRequestMs: Long = 0L
    private var pingSeqCounter: Long = 0L
    private var lastPingSentMs: Long = 0L

    fun start(): Boolean {
        if (!running.compareAndSet(false, true)) return false
        val thread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
            runLoop()
        }, "CoreDeck-UdpFecRx")
        thread.isDaemon = true
        recvThread = thread
        thread.start()
        return true
    }

    fun setPaused(isPaused: Boolean) {
        paused.set(isPaused)
        if (!isPaused) {
            lastPacketMs = nowMs()
        }
    }

    fun stop() {
        if (!running.getAndSet(false)) {
            closeSocketQuietly()
            return
        }
        closeSocketQuietly()
        try { recvThread?.interrupt() } catch (_: Throwable) {}
        recvThread = null
    }

    private fun closeSocketQuietly() {
        val sock = socket
        socket = null
        try { sock?.close() } catch (_: Throwable) {}
    }

    private fun triggerFallbackOnce(reason: String) {
        running.set(false)
        closeSocketQuietly()
        if (fallbackNotified.compareAndSet(false, true)) {
            Log.w(TAG, "videoTransport=ws_tcp reason=$reason (UDP video falling back to TCP)")
            try {
                onFallbackTcp(reason)
            } catch (_: Throwable) {}
        }
    }

    private fun runLoop() {
        val sock: DatagramSocket
        val remoteAddr: InetAddress
        try {
            remoteAddr = InetAddress.getByName(host)
            sock = DatagramSocket()
            sock.receiveBufferSize = 512 * 1024
            sock.soTimeout = SOCKET_SO_TIMEOUT_MS
            socket = sock
        } catch (t: Throwable) {
            if (running.get()) {
                triggerFallbackOnce("socket_init:${t.message}")
            }
            return
        }

        // Send 3 "UDPH" hello punches to punch NAT/firewall & register client endpoint on PC.
        val helloBytes = buildHelloPacket(sessionToken)
        try {
            val helloPacket = DatagramPacket(helloBytes, helloBytes.size, remoteAddr, udpPort)
            for (i in 0 until HELLO_PUNCH_COUNT) {
                if (!running.get()) return
                sock.send(helloPacket)
                if (i + 1 < HELLO_PUNCH_COUNT) {
                    try { Thread.sleep(HELLO_PUNCH_INTERVAL_MS) } catch (_: InterruptedException) { break }
                }
            }
            Log.i(TAG, "Sent $HELLO_PUNCH_COUNT UDPH hello punches to $host:$udpPort")
        } catch (t: Throwable) {
            if (running.get()) {
                triggerFallbackOnce("hello_send:${t.message}")
            }
            return
        }

        val startedMs = nowMs()
        lastPacketMs = startedMs
        lastPingSentMs = 0L
        var receivedAnyPacket = false
        val rxBuf = ByteArray(HEADER_SIZE + MAX_SHARD_PAYLOAD + 64)
        val packet = DatagramPacket(rxBuf, rxBuf.size)

        try {
            while (running.get()) {
                try {
                    packet.length = rxBuf.size
                    sock.receive(packet)
                    val len = packet.length
                    val currentMs = nowMs()
                    if (handleDatagram(rxBuf, len, currentMs)) {
                        if (!receivedAnyPacket) {
                            receivedAnyPacket = true
                            Log.i(TAG, "videoTransport=udp_fec port=$udpPort host=$host (UDP+XOR FEC active)")
                            maybeSendUdpPing(sock, remoteAddr, currentMs, force = true)
                        }
                        lastPacketMs = currentMs
                    }
                    if (receivedAnyPacket && !paused.get()) {
                        maybeSendUdpPing(sock, remoteAddr, currentMs, force = false)
                    }
                    checkReorderGapTimeout(currentMs)
                } catch (_: SocketTimeoutException) {
                    if (!running.get()) break
                    val currentMs = nowMs()
                    if (!receivedAnyPacket && (currentMs - startedMs) >= HELLO_TIMEOUT_MS) {
                        triggerFallbackOnce("hello_timeout_${HELLO_TIMEOUT_MS}ms")
                        return
                    }
                    if (receivedAnyPacket && !paused.get() && (currentMs - lastPacketMs) >= SILENCE_TIMEOUT_MS) {
                        triggerFallbackOnce("udp_silence_${SILENCE_TIMEOUT_MS}ms")
                        return
                    }
                    if (receivedAnyPacket && !paused.get()) {
                        maybeSendUdpPing(sock, remoteAddr, currentMs, force = false)
                    }
                    checkReorderGapTimeout(currentMs)
                }
            }
        } catch (t: Throwable) {
            if (running.get()) {
                triggerFallbackOnce("recv_error:${t.message}")
            }
        } finally {
            buckets.clear()
            closeSocketQuietly()
        }
    }

    private fun maybeSendUdpPing(sock: DatagramSocket, remoteAddr: InetAddress, currentMs: Long, force: Boolean) {
        if (!force && (currentMs - lastPingSentMs) < UDP_PING_INTERVAL_MS) return
        lastPingSentMs = currentMs
        val seq = (++pingSeqCounter) and 0xFFFFFFFFL
        val pingBytes = buildPingPacket(sessionToken, seq, System.nanoTime())
        try {
            sock.send(DatagramPacket(pingBytes, pingBytes.size, remoteAddr, udpPort))
        } catch (_: Throwable) {
            // Non-fatal; silence timeout handles true path failure cleanly.
        }
    }

    private fun handleDatagram(buf: ByteArray, len: Int, currentMs: Long): Boolean {
        if (len >= PING_PACKET_SIZE &&
            (buf[0].toInt() and 0xFF) == 0x55 && // 'U'
            (buf[1].toInt() and 0xFF) == 0x44 && // 'D'
            (buf[2].toInt() and 0xFF) == 0x50 && // 'P'
            (buf[3].toInt() and 0xFF) == 0x52    // 'R'
        ) {
            val token = readUInt32LE(buf, 4)
            if (token != (sessionToken and 0xFFFFFFFFL)) {
                return false
            }
            val pingSeq = readUInt32LE(buf, 8)
            val sentTsNs = readInt64LE(buf, 12)
            val elapsedNs = System.nanoTime() - sentTsNs
            if (elapsedNs >= 0L) {
                val rttMs = (elapsedNs / 1_000_000.0).roundToInt().coerceIn(0, 60_000)
                lastUdpRttMs = rttMs
                try {
                    onUdpPingRtt?.invoke(rttMs, pingSeq)
                } catch (_: Throwable) {}
            }
            return true
        }

        if (len < HEADER_SIZE) return false
        if ((buf[0].toInt() and 0xFF) != MAGIC_0 ||
            (buf[1].toInt() and 0xFF) != MAGIC_1 ||
            (buf[3].toInt() and 0xFF) != PROTOCOL_VERSION
        ) {
            return false
        }

        val token = readUInt32LE(buf, 4)
        if (token != (sessionToken and 0xFFFFFFFFL)) {
            return false
        }

        val flags = buf[2].toInt() and 0xFF
        val isKeyFrame = (flags and FLAG_KEY_FRAME) != 0
        val isParity = (flags and FLAG_PARITY) != 0
        val frameSeq = readUInt32LE(buf, 8)
        val shardIndex = buf[12].toInt() and 0xFF
        val totalDataShards = buf[13].toInt() and 0xFF
        val payloadLen = readUInt16LE(buf, 14)
        val frameTotalBytes = readUInt32LE(buf, 16).toInt()

        if (totalDataShards < 1 || totalDataShards > MAX_DATA_SHARDS) return false
        if (payloadLen < 1 || payloadLen > MAX_SHARD_PAYLOAD || HEADER_SIZE + payloadLen > len) return false
        if (frameTotalBytes <= 0 || frameTotalBytes > MAX_UDP_FRAME_BYTES) return false

        if (isParity) {
            if (shardIndex != totalDataShards) return false
        } else {
            if (shardIndex >= totalDataShards) return false
        }

        // Drop packets belonging to already-delivered or superseded frames.
        if (hasLastDelivered && compareSeq(frameSeq, lastDeliveredSeq) <= 0) {
            return true
        }

        // While waiting for a fresh IDR after unrecoverable loss, ignore P-frames cleanly.
        if (waitingForKeyFrame && !isKeyFrame) {
            return true
        }

        if (!hasHighestSeen || compareSeq(frameSeq, highestSeenSeq) > 0) {
            highestSeenSeq = frameSeq
            hasHighestSeen = true
            evictStaleBuckets(currentMs)
        }

        var bucket = buckets[frameSeq]
        if (bucket == null) {
            bucket = FrameBucket(frameSeq, totalDataShards, frameTotalBytes, isKeyFrame, currentMs)
            buckets[frameSeq] = bucket
        } else if (bucket.delivered ||
            bucket.assembledBytes != null ||
            bucket.totalDataShards != totalDataShards ||
            bucket.frameTotalBytes != frameTotalBytes
        ) {
            return true
        }

        val payload = buf.copyOfRange(HEADER_SIZE, HEADER_SIZE + payloadLen)
        if (isParity) {
            if (bucket.parityShard == null) {
                bucket.parityShard = payload
            }
        } else {
            if (bucket.dataShards[shardIndex] == null) {
                bucket.dataShards[shardIndex] = payload
                bucket.receivedDataCount++
            }
        }

        // Attempt assembly (either all K data shards arrived, or K-1 data shards + XOR parity shard).
        var assembled: ByteArray? = null
        if (bucket.receivedDataCount == bucket.totalDataShards) {
            assembled = assembleBucket(bucket)
        } else if (bucket.receivedDataCount == bucket.totalDataShards - 1 && bucket.parityShard != null) {
            if (tryRecoverSingleMissingShard(bucket)) {
                assembled = assembleBucket(bucket)
            }
        }

        if (assembled != null) {
            bucket.assembledBytes = assembled
            bucket.completedMs = currentMs
            onBucketCompleted(bucket)
        }

        return true
    }

    private fun onBucketCompleted(bucket: FrameBucket) {
        val bytes = bucket.assembledBytes ?: return
        if (bucket.isKeyFrame) {
            // Fresh IDR resets GOP state cleanly and discards any older incomplete frames.
            waitingForKeyFrame = false
            removeBucketsOlderThan(bucket.frameSeq)
            deliverBucket(bucket, bytes)
            drainConsecutiveReadyBuckets()
            return
        }

        if (waitingForKeyFrame) {
            buckets.remove(bucket.frameSeq)
            return
        }

        if (!hasLastDelivered || seqDiff(bucket.frameSeq, lastDeliveredSeq) == 1) {
            deliverBucket(bucket, bytes)
            drainConsecutiveReadyBuckets()
        }
        // Otherwise: a newer P-frame arrived slightly before an earlier frame; keep it briefly
        // in `buckets` until either the earlier frame completes or `checkReorderGapTimeout` triggers IDR.
    }

    private fun deliverBucket(bucket: FrameBucket, bytes: ByteArray) {
        bucket.delivered = true
        buckets.remove(bucket.frameSeq)
        lastDeliveredSeq = bucket.frameSeq
        hasLastDelivered = true
        onFrame(bytes)
    }

    private fun drainConsecutiveReadyBuckets() {
        while (hasLastDelivered) {
            val nextSeq = (lastDeliveredSeq + 1L) and 0xFFFFFFFFL
            val next = buckets[nextSeq] ?: break
            val bytes = next.assembledBytes ?: break
            if (waitingForKeyFrame && !next.isKeyFrame) {
                buckets.remove(nextSeq)
                break
            }
            deliverBucket(next, bytes)
        }
    }

    private fun evictStaleBuckets(currentMs: Long) {
        var lostFrame = false
        val iter = buckets.entries.iterator()
        while (iter.hasNext()) {
            val entry = iter.next()
            val ageFrames = seqDiff(highestSeenSeq, entry.key)
            if (ageFrames >= FRAME_WINDOW_SIZE) {
                if (!entry.value.delivered) {
                    lostFrame = true
                }
                iter.remove()
            }
        }
        if (lostFrame) {
            enterIdrRecovery(currentMs)
        }
    }

    private fun checkReorderGapTimeout(currentMs: Long) {
        if (!hasLastDelivered || waitingForKeyFrame || buckets.isEmpty()) return
        var hasTimedOutNewerComplete = false
        for (bucket in buckets.values) {
            if (bucket.assembledBytes != null &&
                seqDiff(bucket.frameSeq, lastDeliveredSeq) > 1 &&
                (currentMs - bucket.completedMs) >= REORDER_GRACE_MS
            ) {
                hasTimedOutNewerComplete = true
                break
            }
        }
        if (hasTimedOutNewerComplete) {
            enterIdrRecovery(currentMs)
        }
    }

    private fun enterIdrRecovery(currentMs: Long) {
        waitingForKeyFrame = true
        // Purge non-keyframe buckets from the broken GOP so no orphan P-frame is ever fed to MediaCodec.
        val iter = buckets.entries.iterator()
        while (iter.hasNext()) {
            val b = iter.next().value
            if (!b.isKeyFrame) {
                iter.remove()
            }
        }
        if ((currentMs - lastIdrRequestMs) >= IDR_REQUEST_COOLDOWN_MS) {
            lastIdrRequestMs = currentMs
            try { onRequestIdr?.invoke() } catch (_: Throwable) {}
        }
    }

    private fun removeBucketsOlderThan(refSeq: Long) {
        val iter = buckets.entries.iterator()
        while (iter.hasNext()) {
            if (compareSeq(iter.next().key, refSeq) < 0) {
                iter.remove()
            }
        }
    }

    private fun tryRecoverSingleMissingShard(bucket: FrameBucket): Boolean {
        var missingIdx = -1
        for (i in 0 until bucket.totalDataShards) {
            if (bucket.dataShards[i] == null) {
                if (missingIdx >= 0) return false
                missingIdx = i
            }
        }
        val parity = bucket.parityShard ?: return false
        if (missingIdx < 0) return false

        val remaining = bucket.frameTotalBytes - (missingIdx * MAX_SHARD_PAYLOAD)
        val expectedLen = minOf(MAX_SHARD_PAYLOAD, remaining)
        if (expectedLen <= 0 || parity.size < expectedLen) return false

        val recovered = ByteArray(expectedLen)
        System.arraycopy(parity, 0, recovered, 0, expectedLen)

        for (i in 0 until bucket.totalDataShards) {
            if (i == missingIdx) continue
            val shard = bucket.dataShards[i] ?: return false
            val xorLen = minOf(expectedLen, shard.size)
            for (b in 0 until xorLen) {
                recovered[b] = (recovered[b].toInt() xor shard[b].toInt()).toByte()
            }
        }

        bucket.dataShards[missingIdx] = recovered
        bucket.receivedDataCount++
        return true
    }

    private fun assembleBucket(bucket: FrameBucket): ByteArray? {
        val output = ByteArray(bucket.frameTotalBytes)
        var offset = 0
        for (i in 0 until bucket.totalDataShards) {
            val shard = bucket.dataShards[i] ?: return null
            val copyLen = minOf(shard.size, output.size - offset)
            if (copyLen < 0) return null
            System.arraycopy(shard, 0, output, offset, copyLen)
            offset += copyLen
        }
        return if (offset == bucket.frameTotalBytes) output else null
    }

    private fun buildHelloPacket(token: Long): ByteArray {
        val t = token and 0xFFFFFFFFL
        return byteArrayOf(
            0x55.toByte(), // 'U'
            0x44.toByte(), // 'D'
            0x50.toByte(), // 'P'
            0x48.toByte(), // 'H'
            (t and 0xFFL).toByte(),
            ((t ushr 8) and 0xFFL).toByte(),
            ((t ushr 16) and 0xFFL).toByte(),
            ((t ushr 24) and 0xFFL).toByte(),
        )
    }

    private fun buildPingPacket(token: Long, pingSeq: Long, timestampNs: Long): ByteArray {
        val out = ByteArray(PING_PACKET_SIZE)
        val t = token and 0xFFFFFFFFL
        val s = pingSeq and 0xFFFFFFFFL
        out[0] = 0x55.toByte() // 'U'
        out[1] = 0x44.toByte() // 'D'
        out[2] = 0x50.toByte() // 'P'
        out[3] = 0x50.toByte() // 'P'
        out[4] = (t and 0xFFL).toByte()
        out[5] = ((t ushr 8) and 0xFFL).toByte()
        out[6] = ((t ushr 16) and 0xFFL).toByte()
        out[7] = ((t ushr 24) and 0xFFL).toByte()
        out[8] = (s and 0xFFL).toByte()
        out[9] = ((s ushr 8) and 0xFFL).toByte()
        out[10] = ((s ushr 16) and 0xFFL).toByte()
        out[11] = ((s ushr 24) and 0xFFL).toByte()
        for (i in 0 until 8) {
            out[12 + i] = ((timestampNs ushr (i * 8)) and 0xFFL).toByte()
        }
        return out
    }

    private fun readInt64LE(buf: ByteArray, offset: Int): Long {
        var result = 0L
        for (i in 0 until 8) {
            result = result or ((buf[offset + i].toLong() and 0xFFL) shl (i * 8))
        }
        return result
    }

    private fun readUInt16LE(buf: ByteArray, offset: Int): Int {
        return (buf[offset].toInt() and 0xFF) or
            ((buf[offset + 1].toInt() and 0xFF) shl 8)
    }

    private fun readUInt32LE(buf: ByteArray, offset: Int): Long {
        return ((buf[offset].toLong() and 0xFFL)) or
            ((buf[offset + 1].toLong() and 0xFFL) shl 8) or
            ((buf[offset + 2].toLong() and 0xFFL) shl 16) or
            ((buf[offset + 3].toLong() and 0xFFL) shl 24)
    }

    private fun compareSeq(a: Long, b: Long): Int = ((a - b).toInt())

    private fun seqDiff(a: Long, b: Long): Int = ((a - b).toInt())

    private fun nowMs(): Long = System.nanoTime() / 1_000_000L
}
