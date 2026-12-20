package local.shenglin.core

import org.json.JSONObject
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.Assert.assertEquals
import uniffi.shenglin_core.*

class WireTest {
    @Test fun malformedRemotePayloadsRespectTransportRejectionBoundary() {
        for (payload in listOf("{}", "{\"revision\":[],\"origin\":false,\"version\":{}}")) {
            assertThrows(CoreException.InvalidMessage::class.java) { decodePairing(payload) }
            assertThrows(CoreException.InvalidMessage::class.java) { decodeName(payload) }
            assertThrows(CoreException.InvalidMessage::class.java) { decodeUpdate(payload) }
            assertThrows(CoreException.InvalidMessage::class.java) { decodeAck(payload) }
        }
    }

    @Test fun authenticatedStateFramesRequireBothProofsAndPreserveUnsignedRevisions() {
        val key = ByteArray(32)
        StateSession(key, "initiator", "responder", "wifi").use { a ->
            StateSession(key, "responder", "initiator", "wifi").use { b ->
                val update = signUpdate("initiator", ULong.MAX_VALUE, true, true, 120, null, key)
                val line = """{"kind":"update","update":${encodeUpdate(update)}}"""
                assertThrows(CoreException.InvalidMessage::class.java) { b.receive(line, 100, 0) }
                val proofA = a.receive(b.challenge(), 100, 0) as StateEvent.Reply
                val proofB = b.receive(a.challenge(), 100, 0) as StateEvent.Reply
                val readyA = a.receive(proofB.line, 100, 0) as StateEvent.Reply
                val readyB = b.receive(proofA.line, 100, 0) as StateEvent.Reply
                assertEquals(StateEvent.Connected(true), a.receive(readyB.line, 100, 0))
                assertEquals(StateEvent.Connected(true), b.receive(readyA.line, 100, 0))
                val lines = a.publish("Mac", update, 0)
                assertEquals(StateEvent.Name("Mac"), b.receive(lines.first(), 100, 0))
                assertEquals(StateEvent.Update(update), b.receive(lines.last(), 100, 0))
                assertTrue(a.publish("Mac", null, 1).isEmpty())
                assertEquals(StateAction.Wait(1), a.nextAction(4999))
                assertEquals(StateAction.Renew(5000), a.nextAction(5000))
                assertEquals(StateAction.Disconnect, a.nextAction(20000))
                assertThrows(CoreException.Expired::class.java) { a.publish("Mac", update, 20000) }
                assertThrows(CoreException.InvalidMessage::class.java) { b.receive(line, 120, 0) }
            }
        }
    }

    @Test fun oversizedSignedTargetsCannotBecomeValidThroughIntegerTruncation() {
        val key = ByteArray(32)
        val update = signUpdate("initiator", 1u, true, true, 120, 100, key)
        val ack = signAck("responder", 1u, true, "applied", 100, key)
        for (target in listOf(-1L, 501L, 4294967396L, Long.MAX_VALUE)) {
            assertThrows(CoreException.InvalidMessage::class.java) { decodeUpdate(JSONObject(encodeUpdate(update)).put("targetMilli", target).toString()) }
            assertThrows(CoreException.InvalidMessage::class.java) { decodeAck(JSONObject(encodeAck(ack)).put("targetMilli", target).toString()) }
        }
    }
}
