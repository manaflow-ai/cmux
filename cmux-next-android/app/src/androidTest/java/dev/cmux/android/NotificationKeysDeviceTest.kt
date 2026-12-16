package dev.cmux.android

import android.os.Build
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class NotificationKeysDeviceTest {
    @Test fun opensAPinnedSignedBoxAndForgetsItOnReset() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefix = "cmux.test.push.${UUID.randomUUID()}"
        val keys = NotificationKeys(app, prefix)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        try {
            val recipient = keys.prepare()
            if (Build.VERSION.SDK_INT < 31) {
                assertNull(recipient)
                return
            }
            checkNotNull(recipient)
            val generator = KeyPairGenerator.getInstance("EC").apply {
                initialize(ECGenParameterSpec("secp256r1"))
            }
            val identity = generator.generateKeyPair()
            val pin = PairProof.point(identity)
            val macBox = PairProof.point(generator.generateKeyPair())
            val mac = "mac-1"
            val phone = "phone-1"
            val event = "e1"
            val statement = approvalFields("cmux-mobile-mac-box-v1", mac, macBox).encode()
            val box = NotificationBox(macBox, PairProof.hex(PairProof.sign(identity, statement)))
            keys.remember(mac, phone, pin, recipient, box)
            val trust = checkNotNull(keys.current(mac, phone, pin))
            assertNull(keys.current(mac, "other", pin))
            assertNull(keys.current(mac, phone, macBox))
            val content = JSONObject().put("mac", mac).put("v", 2).put("eventId", event)
                .put("kind", "chief").put("conversationId", "thread").put("body", "Done")
            val sealed = PushSeal.seal(content.toString().toByteArray(), recipient, PushSeal.pushContext(mac, phone, event))
            val signed = approvalFields("cmux-mobile-push-v1", mac, phone, event, sealed).encode()
            val outer = JSONObject().put("mac", mac).put("v", 3).put("eventId", event).put("kind", "chief")
                .put("box", sealed).put("sig", PairProof.hex(PairProof.sign(identity, signed)))
            val opened = checkNotNull(trust.open(JSONObject().put("cmuxMobile", outer)))
            assertEquals("conversation" to "thread", opened.target)
            assertEquals("Done", opened.body)
            keys.forget(mac)
            assertNull(keys.current(mac, phone, pin))
            keys.remember(mac, phone, pin, recipient, box)
            keys.reset(store)
            assertNull(keys.current(mac, phone, pin))
            assertFalse(store.containsAlias("$prefix.push"))
        } finally {
            keys.reset(store)
            app.deleteSharedPreferences("$prefix.push")
        }
    }
}
