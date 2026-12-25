package dev.cmux.android

import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import java.util.UUID
import org.json.JSONObject

/** The signing key never leaves AndroidKeyStore. Agreement keys use its native ECDH
 * support from Android 12. Earlier releases wrap the agreement key in IdentityVault. */
internal class StreamHubIdentityKeys private constructor(
    val id: String,
    val signing: KeyPair,
    val agreement: PublicKey,
) {
    companion object {
        private const val PROVIDER = "AndroidKeyStore"

        fun scope(userId: String): String {
            val partition = listOf(BuildConfig.IDENTITY_PROJECT, IdentityHttp.buildSpace.orEmpty(), userId)
            return "hub." + PairProof.hex(
                MessageDigest.getInstance("SHA-256").digest(partition.joinToString("\u0000").toByteArray())
            )
        }

        private fun store() = KeyStore.getInstance(PROVIDER).apply { load(null) }

        private fun key(store: KeyStore, alias: String, purpose: Int, create: Boolean): KeyPair {
            val entry = store.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
            val pair = if (entry == null) {
                if (!create) throw StreamHubError("identity")
                val spec = KeyGenParameterSpec.Builder(alias, purpose)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                if (purpose == KeyProperties.PURPOSE_SIGN) spec.setDigests(KeyProperties.DIGEST_SHA256)
                KeyPairGenerator.getInstance("EC", PROVIDER).run {
                    initialize(spec.build())
                    generateKeyPair()
                }
            } else KeyPair(entry.certificate.publicKey, entry.privateKey)
            if (!BuildConfig.DEBUG) {
                val info = KeyFactory.getInstance("EC", PROVIDER).getKeySpec(pair.private, KeyInfo::class.java)
                @Suppress("DEPRECATION")
                val secure = if (Build.VERSION.SDK_INT >= 31) {
                    info.securityLevel == KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT ||
                        info.securityLevel == KeyProperties.SECURITY_LEVEL_STRONGBOX
                } else info.isInsideSecureHardware
                if (!secure) throw StreamHubError("identity")
            }
            return pair
        }

        private fun material(vault: IdentityVault, scope: String, id: String, create: Boolean): StreamHubIdentityKeys {
            val store = store()
            val signing = key(store, "$scope.$id.sign", KeyProperties.PURPOSE_SIGN, create)
            val alias = "$scope.$id.agree"
            // Preserve an existing wrapped key across OS upgrades. Its public point must
            // keep matching any relay credentials already sealed to this viewer.
            val wrapped = vault.get(alias)
            val agreement = when {
                wrapped != null -> StreamHubAgreement.publicKey(wrapped)
                Build.VERSION.SDK_INT >= 31 -> key(store, alias, KeyProperties.PURPOSE_AGREE_KEY, create).public
                create -> StreamHubAgreement.generate { vault.put(alias, it) }
                else -> throw StreamHubError("identity")
            }
            return StreamHubIdentityKeys(id, signing, agreement)
        }

        @Synchronized
        fun load(vault: IdentityVault, scope: String, rejectedId: String? = null): StreamHubIdentityKeys {
            val old = vault.get(scope)?.text("id")
            if (old != null && old != rejectedId) return material(vault, scope, old, create = true)
            if (old != null) forget(vault, scope)
            val id = UUID.randomUUID().toString()
            vault.put(scope, JSONObject().put("id", id))
            return material(vault, scope, id, create = true)
        }

        @Synchronized
        fun registered(vault: IdentityVault, scope: String, id: String) {
            val record = vault.get(scope)
            if (record == null || record.text("id") != id) throw StreamHubError("identity")
            vault.put(scope, record.put("registered", true))
        }

        @Synchronized
        fun existing(vault: IdentityVault, scope: String): StreamHubIdentityKeys? {
            val record = vault.get(scope) ?: return null
            if (!record.optBoolean("registered")) return null
            return material(vault, scope, record.getString("id"), create = false)
        }

        @Synchronized
        fun forget(vault: IdentityVault, scope: String) {
            val id = vault.get(scope)?.text("id") ?: return
            val store = store()
            store.deleteEntry("$scope.$id.sign")
            store.deleteEntry("$scope.$id.agree")
            vault.put(scope, null, "$scope.$id.agree")
        }
    }
}

/** Pre-Android 12 only. The callback seals the PKCS#8 representation synchronously
 * with IdentityVault's AES-GCM key and per-account, per-device associated data.
 * Device registration only needs the public point, so it never restores the scalar. */
internal object StreamHubAgreement {
    fun generate(seal: (JSONObject) -> Unit): PublicKey {
        val pair = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        val encoded = pair.private.encoded
        try {
            val encoder = Base64.getEncoder()
            seal(JSONObject().put("public", encoder.encodeToString(pair.public.encoded))
                .put("private", encoder.encodeToString(encoded)))
            return pair.public
        } finally {
            encoded.fill(0)
        }
    }

    fun publicKey(record: JSONObject): PublicKey {
        val bytes = Base64.getDecoder().decode(record.getString("public"))
        return KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(bytes))
    }
}
