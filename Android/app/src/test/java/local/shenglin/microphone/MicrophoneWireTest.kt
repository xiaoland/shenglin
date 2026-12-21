package local.shenglin.microphone

import local.shenglin.transport.AudioKind
import local.shenglin.transport.PeerAudioWire
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.channels.ServerSocketChannel
import java.nio.channels.SocketChannel
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import uniffi.shenglin_core.audioOpen
import uniffi.shenglin_core.audioSeal
import uniffi.shenglin_core.audioSessionKey
import uniffi.shenglin_core.authenticationMatches
import uniffi.shenglin_core.authenticationSign
import uniffi.shenglin_core.randomBytes

class MicrophoneWireTest {
    private val key = ByteArray(32) { it.toByte() }
    private fun exchange(
        server: (PeerAudioWire) -> Unit,
        client: (DataInputStream, DataOutputStream) -> Unit,
        kind: AudioKind = AudioKind.MICROPHONE,
    ): Throwable? {
        val executor = Executors.newSingleThreadExecutor()
        try {
            ServerSocketChannel.open().use { listener ->
                listener.bind(InetSocketAddress(InetAddress.getLoopbackAddress(), 0))
                SocketChannel.open().use { socket ->
                    // Bound the advertised receive window before connecting, so a stalled client
                    // cannot absorb seconds of audio into a large OS buffer.
                    socket.socket().receiveBufferSize = 1024
                    socket.connect(listener.localAddress)
                    socket.socket().soTimeout = 5000
                    listener.accept().use { accepted ->
                        accepted.socket().sendBufferSize = 1024
                        val result = executor.submit<Throwable?> {
                            try { PeerAudioWire(accepted, kind).use(server); null } catch (error: Exception) { error }
                        }
                        client(DataInputStream(socket.socket().getInputStream()), DataOutputStream(socket.socket().getOutputStream()))
                        return result.get(5, TimeUnit.SECONDS)
                    }
                }
            }
        } finally { executor.shutdownNow() }
    }
    private fun line(input: DataInputStream): JSONObject {
        val bytes = mutableListOf<Byte>()
        while (true) { val byte = input.readByte(); if (byte == 10.toByte()) break; bytes.add(byte) }
        return JSONObject(String(bytes.toByteArray(), Charsets.UTF_8))
    }
    private fun authenticate(input: DataInputStream, output: DataOutputStream, valid: Boolean = true, protocol: String = "microphone", expectReady: Boolean = valid): Pair<ByteArray, ByteArray> {
        val hello = line(input)
        assertEquals(1, hello.getInt("version"))
        val server = Base64.getDecoder().decode(hello.getString("nonce"))
        val client = randomBytes(32u)
        val tx = audioSessionKey(key, server, client, "initiator")
        val rx = audioSessionKey(key, server, client, "responder")
        val proof = if (valid) authenticationSign("$protocol-open|1", tx) else authenticationSign("microphone-open|1", ByteArray(32))
        output.writeBytes(JSONObject().put("nonce", Base64.getEncoder().encodeToString(client)).put("proof", proof).toString() + "\n")
        if (expectReady) assertTrue(authenticationMatches(line(input).getString("proof"), authenticationSign("$protocol-ready|1", rx)))
        return tx to rx
    }
    @Test fun desktopCompatibleRequestAndResponse() {
        assertNull(exchange({ wire ->
            wire.authenticate(key, "responder")
            assertEquals(uniffi.shenglin_core.AudioRequest.List, wire.request())
            wire.respond(JSONObject().put("sources", org.json.JSONArray()))
        }, { input, output ->
            val (tx, rx) = authenticate(input, output)
            val body = audioSeal(tx, 0u, byteArrayOf(1) + "{\"operation\":\"list\"}".toByteArray())
            output.writeInt(body.size); output.write(body)
            val encrypted = ByteArray(input.readInt()); input.readFully(encrypted)
            val response = audioOpen(rx, 0u, encrypted)
            assertEquals(1.toByte(), response[0])
            assertEquals(0, JSONObject(String(response.drop(1).toByteArray())).getJSONArray("sources").length())
        }))
    }
    @Test fun unauthenticatedPeerCannotSendRequests() {
        assertNotNull(exchange({ it.authenticate(key, "responder"); fail("必须拒绝错误密钥") }, { input, output ->
            authenticate(input, output, false)
            assertEquals(-1, input.read())
        }))
    }
    @Test fun microphoneProofDoesNotAuthorizeSpeaker() {
        assertNotNull(exchange(
            { it.authenticate(key, "responder"); fail("扬声器不得接受麦克风认证") },
            { input, output -> authenticate(input, output, expectReady = false); assertEquals(-1, input.read()) },
            AudioKind.SPEAKER,
        ))
    }

    @Test fun rejectsOversizedRecordBeforeAllocatingBody() {
        assertNotNull(exchange({ it.authenticate(key, "responder"); it.request(); fail("必须拒绝超长记录") }, { input, output ->
            authenticate(input, output); output.writeInt(Int.MAX_VALUE)
            assertEquals(-1, input.read())
        }))
    }
    @Test fun modifiedCiphertextIsRejected() {
        assertNotNull(exchange({ it.authenticate(key, "responder"); it.request(); fail("必须拒绝篡改记录") }, { input, output ->
            val (tx, _) = authenticate(input, output)
            val body = audioSeal(tx, 0u, byteArrayOf(1) + "{}".toByteArray())
            body[body.lastIndex] = (body.last().toInt() xor 1).toByte()
            output.writeInt(body.size); output.write(body); assertEquals(-1, input.read())
        }))
    }
    @Test fun stalledReceiverCannotBlockAudioWorker() {
        val started = System.nanoTime()
        val failure = exchange({ wire ->
            wire.authenticate(key, "responder")
            repeat(10000) { wire.send(ByteArray(3841) { 2 }) }
            fail("慢接收端必须超时")
        }, { input, output -> authenticate(input, output) })
        assertEquals("Audio network timed out", failure?.message)
        assertTrue("超时必须有界", TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started) < 4000)
    }
}
