package local.shenglin.transport

import java.net.InetAddress
import org.junit.Assert.*
import org.junit.Test

class AudioBindingTest {
    @Test fun supportedAudioAndLegacyGrantKeys() {
        assertEquals(listOf("microphoneShared", "speakerShared"), audioKinds("mac").map { it.grantKey })
        for (platform in listOf("android", "ipad", "windows")) {
            assertEquals(listOf(AudioKind.MICROPHONE), audioKinds(platform))
        }
    }

    private val peer = AudioPeer("id", "Mac", ByteArray(32), "responder", null)
    private val lan = InetAddress.getByName("192.0.2.2")

    @Test fun assignsFreeEvenPortsWithoutReusingSavedPairs() {
        assertEquals(42470, nextAudioPort(setOf(42472)))
        assertEquals(42474, nextAudioPort(setOf(42470, 42472)))
        assertNull(nextAudioPort((42470..49150 step 2).toSet()))
    }

    @Test fun featureGrantControlsBothRoutes() {
        for (kind in AudioKind.entries) {
            assertTrue(kind.bindings(null, listOf(peer)).isEmpty())
            assertEquals(setOf(AudioBinding("id", lan, 0)), kind.bindings(lan, listOf(peer)).keys)
            val granted = listOf(peer.copy(directAudioPort = 42470))
            val direct = AudioBinding("id", null, if (kind == AudioKind.MICROPHONE) 42470 else 42471)
            assertEquals(setOf(direct), kind.bindings(null, granted).keys)
            assertEquals(setOf(direct, AudioBinding("id", lan, 0)), kind.bindings(lan, granted).keys)
            assertTrue(kind.bindings(lan, emptyList()).isEmpty())
            assertTrue(kind.bindings(null, emptyList()).isEmpty())
        }
    }
}
