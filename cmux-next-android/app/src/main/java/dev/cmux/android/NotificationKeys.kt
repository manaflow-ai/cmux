package dev.cmux.android

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import org.json.JSONObject

/** The Mac's ECDH point is separate from its pinned signing point. Verify the binding
 * on receipt and again whenever it is used to seal an outgoing reply. */
internal class NotificationBox(val key: String, val signature: String) {
    fun verify(mac: String, identity: String, encoder: ApprovalEncoder = ::rustApprovalBytes): Boolean = try {
        PushSeal.publicKey(key)
        PushSeal.verify(identity, signature,
            approvalFields("cmux-mobile-mac-box-v1", mac.lowercase(), key).encode(encoder))
    } catch (_: Exception) {
        false
    }

    companion object {
        fun verified(
            frame: JSONObject, mac: String, identity: String, encoder: ApprovalEncoder = ::rustApprovalBytes,
        ): NotificationBox? {
            val key = frame.text("macBoxKey")?.lowercase() ?: return null
            val signature = frame.text("macBoxSignature") ?: return null
            return NotificationBox(key, signature).takeIf { it.verify(mac, identity, encoder) }
        }
    }
}

internal fun notificationProof(
    phoneKey: String, identity: KeyPair, mac: String, phone: String, encoder: ApprovalEncoder = ::rustApprovalBytes,
): Map<String, String> {
    val message = approvalFields("cmux-mobile-push-key-v1", mac, phone, phoneKey).encode(encoder)
    return mapOf("pushKey" to phoneKey, "pushKeySignature" to PairProof.hex(PairProof.sign(identity, message)))
}

/** Called under IdentityProof's pairing lock. Only authenticated pairing creates keys.
 * An older phone can keep using its live link without advertising sealed delivery. */
internal class NotificationKeys(context: Context, prefix: String) {
    private val alias = "$prefix.push"
    private val trust = context.getSharedPreferences(alias, Context.MODE_PRIVATE)
    private val vault = IdentityVault(context)
    private val softwareRecord = "push.key." + prefix.substringAfterLast('.')

    /** Android 9/10 do not reliably expose EC agreement through AndroidKeyStore.
     * Keep the recipient private key encrypted by the vault's Keystore AES key instead
     * of silently disabling sealed notifications on those supported API levels. */
    private fun software(create: Boolean): KeyPair? {
        val saved = runCatching { vault.get(softwareRecord) }.getOrNull()
        if (saved != null) return runCatching {
            val factory = KeyFactory.getInstance("EC")
            KeyPair(
                factory.generatePublic(X509EncodedKeySpec(java.util.Base64.getDecoder().decode(saved.getString("public")))),
                factory.generatePrivate(PKCS8EncodedKeySpec(java.util.Base64.getDecoder().decode(saved.getString("private"))))
            )
        }.getOrNull()
        if (!create) return null
        val generated = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        vault.put(softwareRecord, JSONObject()
            .put("public", java.util.Base64.getEncoder().encodeToString(generated.public.encoded))
            .put("private", java.util.Base64.getEncoder().encodeToString(generated.private.encoded)))
        return generated
    }

    @Suppress("DEPRECATION")
    private fun pair(create: Boolean): KeyPair? {
        if (Build.VERSION.SDK_INT < 31) return software(create)
        val provider = "AndroidKeyStore"
        val store = KeyStore.getInstance(provider).apply { load(null) }
        val entry = store.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
        val pair = when {
            entry != null -> KeyPair(entry.certificate.publicKey, entry.privateKey)
            !create -> return null
            else -> KeyPairGenerator.getInstance("EC", provider).run {
                initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_AGREE_KEY)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1")).build())
                generateKeyPair()
            }
        }
        if (!BuildConfig.DEBUG) {
            val info = KeyFactory.getInstance("EC", provider).getKeySpec(pair.private, KeyInfo::class.java)
            if (!info.isInsideSecureHardware) return null
        }
        return pair
    }

    fun prepare(): String? = try {
        pair(create = true)?.let { PairProof.point(it) }
    } catch (_: Exception) {
        null
    }

    fun remember(mac: String, phone: String, identity: String, sent: String?, box: NotificationBox?) {
        if (sent == null || box == null) return
        // A key reset or a racing second pairing must not restore a removed binding.
        val current = pair(create = false) ?: return
        if (PairProof.point(current) != sent) return
        val value = JSONObject().put("phone", phone).put("pushKey", sent).put("identity", identity)
            .put("macBoxKey", box.key).put("macBoxSignature", box.signature)
        trust.edit().putString(mac.lowercase(), value.toString()).apply()
    }

    fun current(mac: String, phone: String, identity: String): NotificationTrust? {
        val value = JSONObject(trust.getString(mac.lowercase(), null) ?: return null)
        if (value.text("phone") != phone || value.text("identity") != identity) return null
        val box = NotificationBox.verified(value, mac, identity) ?: return null
        val recipient = pair(create = false) ?: return null
        if (value.text("pushKey") != PairProof.point(recipient)) return null
        return NotificationTrust(mac, phone, identity, box, recipient)
    }

    fun forget(mac: String) {
        trust.edit().remove(mac.lowercase()).apply()
    }

    fun reset(store: KeyStore) {
        trust.edit().clear().apply()
        if (Build.VERSION.SDK_INT >= 31) store.deleteEntry(alias)
        vault.put(softwareRecord, null)
    }
}
