package local.shenglin.transport

import org.json.JSONObject
import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.nio.channels.SocketChannel
import java.util.concurrent.TimeUnit
import uniffi.shenglin_core.AudioSession
import uniffi.shenglin_core.SessionService
import uniffi.shenglin_core.decodeAudioRequest

/** 与桌面端共用 v1 协议；所有网络操作有总时限，慢客户端不能积压录音。 */
internal class PeerAudioWire(private val channel: SocketChannel, private val kind: AudioKind = AudioKind.MICROPHONE) : Closeable {
    private val selector = Selector.open()
    private lateinit var session: AudioSession
    val isOpen get() = channel.isOpen
    init { channel.configureBlocking(false); channel.socket().tcpNoDelay = true; channel.register(selector, 0) }

    fun authenticate(key: ByteArray, role: String) {
        session = AudioSession.server(SessionService.Audio(kind), key, role)
        writeLine(session.firstLine())
        writeLine(checkNotNull(session.finish(readLine())))
    }
    fun next(): ByteArray {
        val deadline = deadline(3000)
        val size = ByteBuffer.wrap(read(4, deadline)).int
        require(size in 17..16400) { "Invalid audio frame length" }
        return session.open(read(size, deadline))
    }
    fun request() = decodeAudioRequest(kind, next())
    fun respond(value: JSONObject) = send(byteArrayOf(1) + value.toString().toByteArray(Charsets.UTF_8))
    fun send(body: ByteArray) = transfer(ByteBuffer.wrap(session.seal(body)), true, deadline(300))
    private fun writeLine(value: String) = transfer(ByteBuffer.wrap((value + "\n").toByteArray()), true, deadline(3000))
    private fun readLine(): String {
        val bytes = ByteArray(1024)
        val deadline = deadline(3000)
        for (index in 0..bytes.size) {
            val byte = read(1, deadline)[0]
            if (byte == 10.toByte()) return bytes.decodeToString(0, index, throwOnInvalidSequence = true)
            require(index < bytes.size) { "Audio authentication message too long" }
            bytes[index] = byte
        }
        throw IOException("Invalid audio authentication message")
    }
    private fun read(size: Int, deadline: Long) = ByteBuffer.allocate(size).also { transfer(it, false, deadline) }.array()
    private fun transfer(buffer: ByteBuffer, writing: Boolean, deadline: Long) {
        channel.keyFor(selector).interestOps(if (writing) SelectionKey.OP_WRITE else SelectionKey.OP_READ)
        while (buffer.hasRemaining()) {
            val remaining = deadline - System.nanoTime()
            if (remaining <= 0) throw IOException("Audio network timed out")
            val count = if (writing) channel.write(buffer) else channel.read(buffer)
            if (count < 0) throw EOFException("Audio connection closed")
            if (count == 0) { selector.select(maxOf(1, TimeUnit.NANOSECONDS.toMillis(remaining))); selector.selectedKeys().clear() }
        }
    }
    private fun deadline(ms: Long) = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(ms)
    override fun close() {
        if (::session.isInitialized) session.close()
        channel.close()
        selector.close()
    }
}
