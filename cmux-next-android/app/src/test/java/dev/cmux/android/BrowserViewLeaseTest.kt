package dev.cmux.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BrowserViewLeaseTest {
    @Test
    fun destroyedWebViewCannotBeReusedByStaleCallbacks() {
        val lease = BrowserViewLease<Any>()
        val destroyed = Any()
        val replacement = Any()

        lease.attach(destroyed)
        assertTrue(lease.isCurrent(destroyed))
        lease.release(destroyed)

        assertFalse(lease.isCurrent(destroyed))
        lease.attach(replacement)
        // A delayed release of the old node cannot invalidate its replacement.
        lease.release(destroyed)
        assertFalse(lease.isCurrent(destroyed))
        assertTrue(lease.isCurrent(replacement))
    }
}
