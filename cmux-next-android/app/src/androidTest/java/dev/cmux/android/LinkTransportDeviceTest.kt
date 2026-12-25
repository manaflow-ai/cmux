package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.CmuxMobileException
import uniffi.cmux_mobile_link_ffi.DialCancel
import uniffi.cmux_mobile_link_ffi.LinkOpenSide
import uniffi.cmux_mobile_link_ffi.WorkspacesListException
import uniffi.cmux_mobile_link_ffi.WorkspacesListStore
import uniffi.cmux_mobile_link_ffi.cmuxMobileVersion
import uniffi.cmux_mobile_link_ffi.linkOpenSide

@RunWith(AndroidJUnit4::class)
class LinkTransportDeviceTest {
    @Test fun rustContextInitializationAndCancellationAreIdempotent() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        repeat(2) { LinkTransport.init(app) }
        assertTrue(cmuxMobileVersion().isNotBlank())
        val dial = DialCancel()
        try {
            assertFalse(dial.isCancelled())
            repeat(2) { dial.cancel() }
            assertTrue(dial.isCancelled())
        } finally {
            dial.close()
        }
    }

    @Test fun theSharedClassifierSelectsTheDeviceThatCanResolveALink() {
        assertEquals(LinkOpenSide.PHONE, linkOpenSide("https://cmux.com/docs"))
        assertEquals(LinkOpenSide.MAC, linkOpenSide("https://example.org@127.0.0.1:8080"))
        assertEquals(LinkOpenSide.MAC, linkOpenSide("http://:3000/"))
        assertEquals(LinkOpenSide.NOT_WEB, linkOpenSide("file:///tmp/readme"))
    }

    @Test fun diskErrorsPreserveTheRustPayloadWithoutShadowingThrowable() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val file = File.createTempFile("link-store", ".tmp", app.cacheDir)
        try {
            WorkspacesListStore.open(file.absolutePath).close()
            throw AssertionError("A regular file cannot be a workspace directory")
        } catch (error: WorkspacesListException.Disk) {
            assertTrue(error.detail.isNotBlank())
            assertTrue(error.message.contains(error.detail))
        } finally {
            file.delete()
        }
    }

    @Test fun peerErrorsStayOutOfUserMessages() {
        assertTrue(LinkFailure("unauthorized").unauthorized)
        assertTrue(LinkFailure("unknown_service").unknownService)
        assertTrue(LinkFailure("unpaired").unpaired)
        assertEquals("not_granted", LinkFailure("not_granted").folderCode)
        assertEquals("no_surface_host", LinkFailure("no_surface_host").cloudDesktopCode)
        val unknown = LinkFailure("untrusted-peer-response")
        assertFalse(unknown.toString().contains("untrusted-peer-response"))
        assertTrue(unknown.folderCode == null)
        assertTrue(unknown.cloudDesktopCode == null)
        assertFalse(unknown.unauthorized)
        assertFalse(unknown.unknownService)
    }

    @Test fun tailnetFallbackRequiresOptInAndRustClassifiedUnavailability() {
        for (detail in listOf("tailscale_off_phone", "tailscale_off_mac", "tailscale_unreachable",
                "tailscale_no_answer", "unknown payload kind")) {
            val source = CmuxMobileException.Transport("test-peer: $detail")
            assertFalse(source.linkFailure(false).allowsFallback(true))
            val failure = source.linkFailure(true)
            assertFalse(failure.toString().contains("test-peer"))
            assertFalse(failure.allowsFallback(false))
            assertTrue(failure.allowsFallback(true))
        }
        assertTrue(CmuxMobileException.Signaling("tailscale_no_answer").linkFailure(true).allowsFallback(true))
        assertTrue(CmuxMobileException.Refused("unknown_service", "unknown payload kind")
            .linkFailure(true).allowsFallback(true))
        for (code in listOf("unpaired", "unauthorized")) {
            assertFalse(CmuxMobileException.Refused(code, "tailscale_no_answer")
                .linkFailure(true).allowsFallback(true))
        }
        assertFalse(CmuxMobileException.Transport("unclassified").linkFailure(true).allowsFallback(true))
        assertFalse(CmuxMobileException.Closed("tailscale_no_answer").linkFailure(true).allowsFallback(true))
        assertFalse(CmuxMobileException.Timeout().linkFailure(true).allowsFallback(true))
    }
}
