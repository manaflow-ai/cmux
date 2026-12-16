package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RustMobileApiTest {
    @Test
    fun operationNames_match_sharedRustExports() {
        assertEquals("screenJson", RustMobileApi.Operation.SCREEN.functionName)
        assertEquals("feedPushJson", RustMobileApi.Operation.FEED_PUSH.functionName)
        assertEquals("installAuthJson", RustMobileApi.Operation.INSTALL_AUTH.functionName)
    }

    @Test
    fun status_is_safe_before_the_ffi_artifact_exists() {
        val status = RustMobileApi.status()
        assertTrue(status.generatedBindingLoaded.not() || status.generatedClass != null)
    }
}

