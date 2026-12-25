package dev.cmux.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

/** The device records live across sign-out. Session and PKCE records do not. */
internal class IdentityVault(context: Context) {
    private val storage = context.getSharedPreferences("cmux.identity.v1", Context.MODE_PRIVATE)
    private val alias = "cmux.identity.v1." + BuildConfig.IDENTITY_PROJECT

    private fun key(): SecretKey {
        val existing = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.getKey(alias, null)
        if (existing != null) return existing as SecretKey
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(
                KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setKeySize(256)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build()
            )
            generateKey()
        }
    }

    fun get(record: String): JSONObject? {
        val label = "$alias/$record"
        val blob = storage.getString(label, null) ?: return null
        val bytes = Base64.getDecoder().decode(blob)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(label.toByteArray())
        return JSONObject(String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8))
    }

    fun put(record: String, value: JSONObject?, vararg forget: String) {
        val label = "$alias/$record"
        val edit = storage.edit()
        for (name in forget) edit.remove("$alias/$name")
        if (value == null) {
            edit.remove(label)
        } else {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key())
            check(cipher.iv.size == 12)
            cipher.updateAAD(label.toByteArray())
            val encrypted = cipher.iv + cipher.doFinal(value.toString().toByteArray())
            edit.putString(label, Base64.getEncoder().encodeToString(encrypted))
        }
        if (!edit.commit()) throw IdentityError("Couldn’t save this change securely. Try again.")
    }
}
