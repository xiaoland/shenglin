package local.shenglin.microphone

import android.media.AudioDeviceInfo
import org.junit.Assert.*
import org.junit.Test

class InputSelectionTest {
    private val bottom = InputPort(22, AudioDeviceInfo.TYPE_BUILTIN_MIC, "bottom", "Phone")
    private val back = bottom.copy(id = 24, address = "back")
    private val usb = InputPort(31, AudioDeviceInfo.TYPE_USB_DEVICE, "card=1", "USB")

    @Test fun allInputsFollowHotplugButExplicitSelectionsNeverExpand() {
        val (a, b, c) = inputIDs(listOf(bottom, back, usb))
        val all: Set<String>? = null
        assertTrue(listOf(a, b, c).all { all.allows(it) })
        val selected = setOf(b, c)
        assertEquals(listOf(c, b), listOf(c, a, b).filter { selected.allows(it) })
        assertFalse(selected.allows(a))
        assertFalse(emptySet<String>().allows(a))
    }

    @Test fun builtInRoutesStayDistinctWhenReorderedOrUnplugged() {
        assertEquals(listOf("android.back", "android.builtin"), inputIDs(listOf(back, bottom)))
        assertEquals(listOf("android.back"), inputIDs(listOf(back)))
        assertEquals(listOf("android.builtin"), inputIDs(listOf(bottom)))
    }

    @Test fun externalSelectionTracksAddressAndNeverBecomesTheBuiltInInput() {
        val selected = inputIDs(listOf(bottom, usb)).last()
        assertEquals(selected, inputIDs(listOf(usb.copy(id = 42), bottom)).first())
        assertFalse(selected in inputIDs(listOf(bottom, usb.copy(address = "card=2"))))
        assertEquals(2, inputIDs(listOf(usb, usb.copy(id = 43))).distinct().size)
    }
}
