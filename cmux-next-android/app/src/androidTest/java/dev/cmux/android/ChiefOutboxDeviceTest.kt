package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.ChiefOrder
import uniffi.cmux_mobile_link_ffi.OutboxRow
import uniffi.cmux_mobile_link_ffi.SendOutbox
import uniffi.cmux_mobile_link_ffi.SendFailure
import uniffi.cmux_mobile_link_ffi.Step

@RunWith(AndroidJUnit4::class)
class ChiefOutboxDeviceTest {
    @Test fun droppedLinkWaitsAndRestoresOriginalClientExactlyOnce() {
        val box = SendOutbox()
        try {
            box.connected(true, 1uL)
            box.sending("original", 2uL)
            box.connected(false, 3uL)
            assertTrue(box.row("original") is OutboxRow.Waiting)
            box.failed("original", SendFailure("link", "closed", "Waiting for Mac"), 4uL)
            assertTrue(box.row("original") is OutboxRow.Waiting)
            assertEquals(listOf("original"), box.connected(true, 10uL).send)
            assertTrue(box.connected(true, 11uL).send.isEmpty())
            box.delivered("original")
            assertNull(box.row("original"))
            box.sending("refused", 12uL)
            box.failed("refused", SendFailure("backend", "-32000", "Not Delivered"), 13uL)
            assertTrue(box.row("refused") is OutboxRow.Refused)
            box.connected(false, 14uL)
            assertTrue(box.connected(true, 15uL).send.isEmpty())
            box.sending("refused", 16uL)
            assertTrue(box.row("refused") is OutboxRow.Sending)
        } finally {
            box.close()
        }
    }

    @Test fun gapResyncsDuplicateDropsAndHeldRevisionsReleaseInOrder() {
        val order = ChiefOrder()
        try {
            assertEquals(Step.DROP, order.offer(8uL, false, 8uL, 0uL))
            assertEquals(Step.RESYNC, order.offer(8uL, false, 10uL, 1uL))
            assertEquals(Step.HOLD, order.offer(8uL, true, 10uL, 2uL))
            assertEquals(Step.APPLY, order.offer(8uL, false, 9uL, 3uL))
            assertEquals(10uL, order.next(9uL, 4uL))
            assertNull(order.next(10uL, 5uL))
        } finally {
            order.close()
        }
    }
}
