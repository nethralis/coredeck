package dev.coredeck.coredeck_mobile

import android.os.Process
import android.util.Base64
import android.util.Log
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.security.SecureRandom
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLSocketFactory
import org.json.JSONObject

/**
 * Zero-dependency, ultra-low-latency native Kotlin RFC 6455 WebSocket client for `/ws/display/stream`.
 *
 * Key properties:
 * - Connects with `TCP_NODELAY = true` and 256 KB socket receive buffer.
 * - Reads binary H.264 Annex-B frames on a dedicated `URGENT_DISPLAY` thread and feeds them
 *   DIRECTLY into `H264SurfaceDecoder.enqueueFrame(bytes)` — completely bypassing the Dart VM
 *   and Flutter Main UI thread so animations/gestures NEVER stall video decoding.
 * - Forwards lightweight JSON text messages and JPEG fallback frames to Flutter.
 * - Sends client touch/cursor/IDR JSON messages on a single background writer thread with `TCP_NODELAY`.
 */
class NativeDisplayWsClient(
    private val wsUrl: String,
    private val headers: Map<String, String>,
    private val onH264Frame: (ByteArray) -> Unit,
    private val onJpegFrame: (ByteArray) -> Unit,
    private val onTextFrame: (String) -> Unit,
    private val onClosed: (String) -> Unit,
    private val onRumble: ((largeMotor: Int, smallMotor: Int, flags: Int) -> Unit)? = null,
) {
    companion object {
        private const val TAG = "CoreDeckNativeWS"
        private const val CONNECT_TIMEOUT_MS = 5000
        private const val HANDSHAKE_TIMEOUT_MS = 5000
        private const val MAX_FRAME_BYTES = 8 * 1024 * 1024 // 8 MB safety ceiling
    }

    private val running = AtomicBoolean(false)
    private val closedNotified = AtomicBoolean(false)
    private val writeLock = Any()
    private val random = SecureRandom()
    private val sendExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "CoreDeck-NativeWsTx").apply { isDaemon = true }
    }
    private val pendingGamepadPacket = AtomicReference<ByteArray?>(null)
    private val gamepadFlushScheduled = AtomicBoolean(false)
    private val pendingGyroDx = AtomicInteger(0)
    private val pendingGyroDy = AtomicInteger(0)
    private val gyroFlushScheduled = AtomicBoolean(false)

    @Volatile
    private var socket: Socket? = null
    @Volatile
    private var output: OutputStream? = null
    @Volatile
    private var readThread: Thread? = null
    @Volatile
    private var connectedHost: String? = null
    @Volatile
    private var udpEligible: Boolean = false
    @Volatile
    private var udpReceiver: UdpFecVideoReceiver? = null
    @Volatile
    private var lastUdpRttMs: Int = -1

    /**
     * Returns the latest UDP Ping RTT in milliseconds when UDP+FEC is active, or -1 on TCP/USB
     * so callers automatically fall back to WebSocket ping.
     */
    fun getActiveUdpPingMs(): Int = if (udpReceiver != null) lastUdpRttMs else -1

    /**
     * Synchronously performs the TCP + RFC 6455 HTTP/1.1 Upgrade handshake on a background thread
     * and starts the `URGENT_DISPLAY` reader loop. Returns `true` only after HTTP 101 succeeds.
     */
    fun connect(): Boolean {
        if (!running.compareAndSet(false, true)) return false
        return try {
            val uri = URI(wsUrl)
            val isSecure = uri.scheme.equals("wss", ignoreCase = true)
            val host = uri.host ?: throw IllegalArgumentException("Missing host")
            val port = if (uri.port > 0) uri.port else (if (isSecure) 443 else 80)
            val rawPath = (uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/") +
                (uri.rawQuery?.let { "?$it" } ?: "")
            connectedHost = host
            udpEligible = isUdpLanEligible(host, uri.rawQuery)

            val sock: Socket = if (isSecure) {
                val base = Socket()
                base.tcpNoDelay = true
                base.receiveBufferSize = 256 * 1024
                base.connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
                (SSLSocketFactory.getDefault() as SSLSocketFactory).createSocket(base, host, port, true)
            } else {
                Socket().apply {
                    tcpNoDelay = true
                    receiveBufferSize = 256 * 1024
                    connect(InetSocketAddress(host, port), CONNECT_TIMEOUT_MS)
                }
            }
            sock.tcpNoDelay = true
            sock.soTimeout = HANDSHAKE_TIMEOUT_MS
            socket = sock

            val out = sock.getOutputStream()
            val bis = BufferedInputStream(sock.getInputStream(), 65536)
            output = out

            val keyBytes = ByteArray(16)
            random.nextBytes(keyBytes)
            val wsKey = Base64.encodeToString(keyBytes, Base64.NO_WRAP)

            val req = StringBuilder(512)
            req.append("GET ").append(rawPath).append(" HTTP/1.1\r\n")
            req.append("Host: ").append(host).append(':').append(port).append("\r\n")
            req.append("Upgrade: websocket\r\n")
            req.append("Connection: Upgrade\r\n")
            req.append("Sec-WebSocket-Key: ").append(wsKey).append("\r\n")
            req.append("Sec-WebSocket-Version: 13\r\n")
            for ((k, v) in headers) {
                val cleanK = k.replace("\r", "").replace("\n", "")
                val cleanV = v.replace("\r", "").replace("\n", "")
                if (cleanK.isNotEmpty()) {
                    req.append(cleanK).append(": ").append(cleanV).append("\r\n")
                }
            }
            req.append("\r\n")
            out.write(req.toString().toByteArray(Charsets.UTF_8))
            out.flush()

            val statusLine = readHttpLine(bis) ?: throw EOFException("Empty handshake response")
            if (!statusLine.contains(" 101 ")) {
                throw IllegalStateException("WebSocket upgrade rejected: $statusLine")
            }
            while (true) {
                val line = readHttpLine(bis) ?: throw EOFException("Truncated handshake headers")
                if (line.isEmpty()) break
            }

            // Switch to blocking indefinite read for streaming frames
            sock.soTimeout = 0

            val reader = Thread({
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
                runReadLoop(DataInputStream(bis))
            }, "CoreDeck-NativeDisplayWS")
            reader.isDaemon = true
            readThread = reader
            reader.start()

            Log.i(TAG, "Connected native TCP_NODELAY H.264 stream to $host:$port")
            if (!udpEligible) {
                Log.i(TAG, "videoTransport=ws_tcp reason=usb_or_loopback host=$host:$port")
            }
            true
        } catch (t: Throwable) {
            Log.w(TAG, "Native display WS connect failed: ${t.message}")
            stop(notify = false)
            false
        }
    }

    fun sendText(text: String): Boolean {
        if (!running.get()) return false
        return try {
            sendExecutor.execute {
                if (!running.get()) return@execute
                sendFrameLocked(opcode = 0x1, payload = text.toByteArray(Charsets.UTF_8))
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * Sends a 13-byte binary gamepad state packet `[0x47, ...]` with latest-state coalescing
     * on the background `sendExecutor` (0% Dart hop, zero analog backlog during Wi-Fi jitter).
     */
    fun sendGamepadState(payload: ByteArray): Boolean {
        if (!running.get() || payload.size != GamepadInputHandler.PACKET_SIZE) return false
        pendingGamepadPacket.set(payload)
        scheduleGamepadDrain()
        return true
    }

    /**
     * Sends a raw binary packet on the background TCP_NODELAY writer thread.
     * Supports 4-byte `0x4B` direct key/mouse packets, 5-byte `0x4D` camera/mouse deltas,
     * and 13-byte `0x47` gamepad packets (coalesced via [sendGamepadState]).
     */
    fun sendRawBinary(payload: ByteArray): Boolean {
        if (!running.get() || payload.isEmpty()) return false
        if (payload.size == GamepadInputHandler.PACKET_SIZE && payload[0] == 0x47.toByte()) {
            return sendGamepadState(payload)
        }
        val copy = payload.copyOf()
        return try {
            sendExecutor.execute {
                if (!running.get()) return@execute
                sendFrameLocked(opcode = 0x2, payload = copy)
            }
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun scheduleGamepadDrain() {
        if (!gamepadFlushScheduled.compareAndSet(false, true)) return
        try {
            sendExecutor.execute {
                try {
                    while (running.get()) {
                        val latest = pendingGamepadPacket.getAndSet(null) ?: break
                        sendFrameLocked(opcode = 0x2, payload = latest)
                    }
                } finally {
                    gamepadFlushScheduled.set(false)
                    if (running.get() && pendingGamepadPacket.get() != null) {
                        scheduleGamepadDrain()
                    }
                }
            }
        } catch (_: Throwable) {
            gamepadFlushScheduled.set(false)
        }
    }

    /**
     * Sends a 5-byte binary gyro mouse delta packet `[0x4D, dx_lo, dx_hi, dy_lo, dy_hi]`
     * on the background `sendExecutor` (0% Dart hop), accumulating deltas if congested.
     */
    fun sendGyroDelta(dx: Int, dy: Int): Boolean {
        if (!running.get() || (dx == 0 && dy == 0)) return false
        pendingGyroDx.addAndGet(dx)
        pendingGyroDy.addAndGet(dy)
        scheduleGyroDrain()
        return true
    }

    private fun scheduleGyroDrain() {
        if (!gyroFlushScheduled.compareAndSet(false, true)) return
        try {
            sendExecutor.execute {
                try {
                    while (running.get()) {
                        val dx = pendingGyroDx.getAndSet(0)
                        val dy = pendingGyroDy.getAndSet(0)
                        if (dx == 0 && dy == 0) break
                        val cdx = dx.coerceIn(-32768, 32767)
                        val cdy = dy.coerceIn(-32768, 32767)
                        val payload = byteArrayOf(
                            0x4D.toByte(),
                            (cdx and 0xFF).toByte(),
                            ((cdx ushr 8) and 0xFF).toByte(),
                            (cdy and 0xFF).toByte(),
                            ((cdy ushr 8) and 0xFF).toByte(),
                        )
                        sendFrameLocked(opcode = 0x2, payload = payload)
                    }
                } finally {
                    gyroFlushScheduled.set(false)
                    if (running.get() && (pendingGyroDx.get() != 0 || pendingGyroDy.get() != 0)) {
                        scheduleGyroDrain()
                    }
                }
            }
        } catch (_: Throwable) {
            gyroFlushScheduled.set(false)
        }
    }

    fun stop(notify: Boolean = false) {
        val wasRunning = running.getAndSet(false)
        stopUdpReceiver()
        val sock = socket
        socket = null
        output = null
        if (wasRunning && sock != null) {
            try {
                // Best-effort close frame
                sendFrameDirect(sock.getOutputStream(), opcode = 0x8, payload = ByteArray(0))
            } catch (_: Throwable) {}
        }
        try { sock?.close() } catch (_: Throwable) {}
        try { readThread?.interrupt() } catch (_: Throwable) {}
        readThread = null
        try { sendExecutor.shutdownNow() } catch (_: Throwable) {}
        if (notify) {
            notifyClosedOnce("stopped")
        }
    }

    private fun runReadLoop(din: DataInputStream) {
        var fragOpcode = -1
        val fragBuffer = ByteArrayOutputStream(65536)
        try {
            while (running.get()) {
                val b0 = din.readUnsignedByte()
                val b1 = din.readUnsignedByte()

                val fin = (b0 and 0x80) != 0
                val opcode = b0 and 0x0F
                val masked = (b1 and 0x80) != 0
                var len = (b1 and 0x7F).toLong()

                if (len == 126L) {
                    len = din.readUnsignedShort().toLong()
                } else if (len == 127L) {
                    len = din.readLong()
                }
                if (len < 0 || len > MAX_FRAME_BYTES) {
                    throw IllegalStateException("Oversized WS frame: $len")
                }

                var maskKey: ByteArray? = null
                if (masked) {
                    maskKey = ByteArray(4)
                    din.readFully(maskKey)
                }

                val payload = ByteArray(len.toInt())
                if (payload.isNotEmpty()) {
                    din.readFully(payload)
                    if (maskKey != null) {
                        for (i in payload.indices) {
                            payload[i] = (payload[i].toInt() xor maskKey[i and 3].toInt()).toByte()
                        }
                    }
                }

                when (opcode) {
                    0x8 -> { // Close
                        notifyClosedOnce("server_close")
                        break
                    }
                    0x9 -> { // Ping -> immediately reply Pong
                        sendFrameLocked(opcode = 0xA, payload = payload)
                    }
                    0xA -> { // Pong
                        // no-op
                    }
                    0x1, 0x2 -> {
                        if (fin) {
                            fragOpcode = -1
                            fragBuffer.reset()
                            dispatchMessage(opcode, payload)
                        } else {
                            fragOpcode = opcode
                            fragBuffer.reset()
                            fragBuffer.write(payload)
                        }
                    }
                    0x0 -> { // Continuation
                        if (fragOpcode != -1) {
                            if (fragBuffer.size() + payload.size <= MAX_FRAME_BYTES) {
                                fragBuffer.write(payload)
                            }
                            if (fin) {
                                val full = fragBuffer.toByteArray()
                                val op = fragOpcode
                                fragOpcode = -1
                                fragBuffer.reset()
                                dispatchMessage(op, full)
                            }
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            if (running.get()) {
                Log.w(TAG, "Native display WS read loop ended: ${t.message}")
                notifyClosedOnce(t.message ?: "eof")
            }
        } finally {
            running.set(false)
            stopUdpReceiver()
            try { socket?.close() } catch (_: Throwable) {}
            socket = null
            output = null
        }
    }

    private fun dispatchMessage(opcode: Int, payload: ByteArray) {
        if (opcode == 0x2) {
            // Intercept 4-byte binary Rumble feedback `[0x52, large, small, flags]` BEFORE H.264/JPEG!
            if (payload.size == 4 && payload[0] == 0x52.toByte()) {
                val large = payload[1].toInt() and 0xFF
                val small = payload[2].toInt() and 0xFF
                val flags = payload[3].toInt() and 0xFF
                onRumble?.invoke(large, small, flags)
                return
            }
            if (payload.size < 4) return
            val isJpeg = (payload[0].toInt() and 0xFF) == 0xFF && (payload[1].toInt() and 0xFF) == 0xD8
            if (isJpeg) {
                onJpegFrame(payload)
            } else {
                onH264Frame(payload)
            }
        } else if (opcode == 0x1) {
            val text = String(payload, Charsets.UTF_8)
            handleControlTextForUdp(text)
            onTextFrame(text)
        }
    }

    private fun isUdpLanEligible(host: String, rawQuery: String?): Boolean {
        val cleanHost = host.trim().lowercase()
        if (cleanHost.isEmpty() ||
            cleanHost == "127.0.0.1" ||
            cleanHost == "localhost" ||
            cleanHost == "::1" ||
            cleanHost == "[::1]"
        ) {
            return false
        }
        if (!rawQuery.isNullOrEmpty()) {
            for (pair in rawQuery.split('&')) {
                val eq = pair.indexOf('=')
                if (eq > 0) {
                    val key = pair.substring(0, eq).trim().lowercase()
                    val value = pair.substring(eq + 1).trim().lowercase()
                    if (key == "transport" && value == "usb") {
                        return false
                    }
                }
            }
        }
        return true
    }

    private fun handleControlTextForUdp(text: String) {
        if (!text.contains("display_udp_offer") &&
            !text.contains("display_udp_active") &&
            !text.contains("display_udp_fallback") &&
            !text.contains("display_paused") &&
            !text.contains("display_resumed")
        ) {
            return
        }
        try {
            val json = JSONObject(text)
            when (json.optString("type")) {
                "display_udp_offer" -> {
                    val host = connectedHost
                    if (!udpEligible || host.isNullOrEmpty() || !running.get()) {
                        Log.i(TAG, "videoTransport=ws_tcp reason=usb_or_loopback")
                        return
                    }
                    val udpPort = json.optInt("udpPort", 0)
                    val sessionToken = json.optLong("sessionToken", -1L)
                    if (udpPort !in 1..65535 || sessionToken <= 0L) {
                        Log.i(TAG, "videoTransport=ws_tcp reason=udp_offer_disabled")
                        return
                    }

                    stopUdpReceiver()
                    var receiverRef: UdpFecVideoReceiver? = null
                    val receiver = UdpFecVideoReceiver(
                        host = host,
                        udpPort = udpPort,
                        sessionToken = sessionToken,
                        onFrame = onH264Frame,
                        onFallbackTcp = { rawReason ->
                            if (udpReceiver === receiverRef) {
                                udpReceiver = null
                                lastUdpRttMs = -1
                            }
                            val mappedReason = if (rawReason.startsWith("hello_timeout") || rawReason.startsWith("udp_silence")) {
                                "udp_timeout"
                            } else {
                                "udp_fallback_tcp"
                            }
                            Log.i(TAG, "videoTransport=ws_tcp reason=$mappedReason detail=$rawReason")
                            sendText("""{"type":"udp_fallback_tcp","reason":"$mappedReason"}""")
                            onTextFrame("""{"type":"udp_rtt","pingMs":-1,"source":"ws_fallback"}""")
                        },
                        onRequestIdr = {
                            sendText("""{"type":"request_idr"}""")
                        },
                        onUdpPingRtt = { rttMs, pingSeq ->
                            if (udpReceiver === receiverRef && running.get()) {
                                lastUdpRttMs = rttMs
                                if (pingSeq == 1L || pingSeq % 10L == 0L) {
                                    Log.i(TAG, "udpPingRtt=${rttMs}ms seq=$pingSeq")
                                }
                                onTextFrame("""{"type":"udp_rtt","pingMs":$rttMs,"seq":$pingSeq,"source":"udp_ping"}""")
                            }
                        },
                    )
                    receiverRef = receiver
                    udpReceiver = receiver
                    receiver.start()
                }
                "display_udp_active" -> {
                    val port = json.optInt("udpPort", 0)
                    Log.i(TAG, "videoTransport=udp_fec port=$port")
                }
                "display_udp_fallback" -> {
                    val reason = json.optString("reason", "udp_fallback_tcp")
                    lastUdpRttMs = -1
                    Log.i(TAG, "videoTransport=ws_tcp reason=$reason")
                    onTextFrame("""{"type":"udp_rtt","pingMs":-1,"source":"ws_fallback"}""")
                }
                "display_paused" -> {
                    udpReceiver?.setPaused(true)
                }
                "display_resumed" -> {
                    udpReceiver?.setPaused(false)
                }
            }
        } catch (_: Throwable) {
            // Ignore malformed JSON; WS stream continues cleanly over TCP.
        }
    }

    private fun stopUdpReceiver() {
        val rx = udpReceiver
        udpReceiver = null
        lastUdpRttMs = -1
        try { rx?.stop() } catch (_: Throwable) {}
    }

    private fun sendFrameLocked(opcode: Int, payload: ByteArray) {
        synchronized(writeLock) {
            val out = output ?: return
            try {
                sendFrameDirect(out, opcode, payload)
            } catch (_: Throwable) {}
        }
    }

    private fun sendFrameDirect(out: OutputStream, opcode: Int, payload: ByteArray) {
        val len = payload.size
        val headerSize = when {
            len <= 125 -> 2
            len <= 65535 -> 4
            else -> 10
        }
        val frame = ByteArray(headerSize + 4 + len)
        frame[0] = (0x80 or (opcode and 0x0F)).toByte()
        var pos = 2
        when {
            len <= 125 -> {
                frame[1] = (0x80 or len).toByte()
            }
            len <= 65535 -> {
                frame[1] = (0x80 or 126).toByte()
                frame[2] = ((len ushr 8) and 0xFF).toByte()
                frame[3] = (len and 0xFF).toByte()
                pos = 4
            }
            else -> {
                frame[1] = (0x80 or 127).toByte()
                val l = len.toLong()
                for (i in 0 until 8) {
                    frame[2 + i] = ((l ushr (56 - i * 8)) and 0xFF).toByte()
                }
                pos = 10
            }
        }
        val mask = ByteArray(4)
        random.nextBytes(mask)
        System.arraycopy(mask, 0, frame, pos, 4)
        pos += 4
        for (i in 0 until len) {
            frame[pos + i] = (payload[i].toInt() xor mask[i and 3].toInt()).toByte()
        }
        out.write(frame)
        out.flush()
    }

    private fun readHttpLine(input: BufferedInputStream): String? {
        val buf = ByteArrayOutputStream(128)
        while (true) {
            val b = input.read()
            if (b == -1) return if (buf.size() == 0) null else buf.toString("UTF-8")
            if (b == '\n'.code) break
            if (b != '\r'.code) buf.write(b)
        }
        return buf.toString("UTF-8")
    }

    private fun notifyClosedOnce(reason: String) {
        if (closedNotified.compareAndSet(false, true)) {
            onClosed(reason)
        }
    }
}
