package dev.cmux.android

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.ECFieldFp
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** PushCrypto.swift and cmux-mobile-host/seal.rs use the same versioned P-256 box. */
internal object PushSeal {
    private const val MAX_BOX = 16_384
    private const val HEADER = 1 + 65 + 12
    private const val TAG = 16
    private val curve by lazy {
        AlgorithmParameters.getInstance("EC").apply {
            init(ECGenParameterSpec("secp256r1"))
        }.getParameterSpec(ECParameterSpec::class.java)
    }

    fun pushContext(mac: String, phone: String, eventId: String, encoder: ApprovalEncoder = ::rustApprovalBytes) =
        approvalFields("cmux-mobile-push-seal-v1", mac, phone, eventId).encode(encoder)

    fun replyContext(mac: String, phone: String, replyId: String, encoder: ApprovalEncoder = ::rustApprovalBytes) =
        approvalFields("cmux-mobile-reply-seal-v1", mac, phone, replyId).encode(encoder)

    private fun bytes(hex: String, size: Int): ByteArray {
        require(hex.length == size * 2 && hex.all { it in "0123456789abcdefABCDEF" })
        return ByteArray(size) { i -> hex.substring(2 * i, 2 * i + 2).toInt(16).toByte() }
    }

    fun publicKey(hex: String): PublicKey {
        val raw = bytes(hex, 65)
        require(raw[0] == 4.toByte())
        val x = BigInteger(1, raw.copyOfRange(1, 33))
        val y = BigInteger(1, raw.copyOfRange(33, 65))
        // Providers differ in when they validate imported points. P-256 has cofactor one.
        val c = curve.curve
        val p = (c.field as ECFieldFp).p
        require(x < p && y < p && (y * y).mod(p) == (x * x * x + c.a * x + c.b).mod(p))
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), curve))
    }

    fun verify(key: String, signature: String, message: ByteArray): Boolean = try {
        val raw = bytes(signature, 64)
        for (offset in listOf(0, 32)) {
            val value = BigInteger(1, raw.copyOfRange(offset, offset + 32))
            require(value.signum() > 0 && value < curve.order)
        }
        Signature.getInstance("SHA256withECDSA").run {
            initVerify(publicKey(key))
            update(message)
            verify(PairProof.derSignature(raw))
        }
    } catch (_: Exception) {
        false
    }

    // HKDF-SHA256 with one expansion block. The recipient's private key may be non-exportable.
    private fun derive(ours: PrivateKey, peer: PublicKey, salt: ByteArray, context: ByteArray): SecretKeySpec {
        val shared = KeyAgreement.getInstance("ECDH").run {
            init(ours)
            doPhase(peer, true)
            generateSecret()
        }
        val hmac = Mac.getInstance("HmacSHA256")
        val prk = try {
            hmac.init(SecretKeySpec(salt, "HmacSHA256"))
            hmac.doFinal(shared)
        } finally { shared.fill(0) }
        val okm = try {
            hmac.init(SecretKeySpec(prk, "HmacSHA256"))
            hmac.update(context)
            hmac.doFinal(byteArrayOf(1))
        } finally { prk.fill(0) }
        return try { SecretKeySpec(okm, "AES") } finally { okm.fill(0) }
    }

    fun open(box: String, recipient: KeyPair, context: ByteArray): ByteArray {
        require(box.length in 1..MAX_BOX && context.size in 1..4096)
        val wire = Base64.getUrlDecoder().decode(box)
        require(wire.size >= HEADER + TAG && wire[0] == 1.toByte())
        val ephemeral = wire.copyOfRange(1, 66)
        val salt = ephemeral + bytes(PairProof.point(recipient), 65)
        val key = derive(recipient.private, publicKey(PairProof.hex(ephemeral)), salt, context)
        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, wire, 66, 12))
            updateAAD(context)
            doFinal(wire, HEADER, wire.size - HEADER)
        }
    }

    fun seal(plaintext: ByteArray, to: String, context: ByteArray): String {
        require(plaintext.size <= MAX_BOX / 4 * 3 - HEADER - TAG && context.size in 1..4096)
        val peer = publicKey(to)
        val ephemeral = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        val point = bytes(PairProof.point(ephemeral), 65)
        val nonce = ByteArray(12).also(SecureRandom()::nextBytes)
        val key = derive(ephemeral.private, peer, point + bytes(to, 65), context)
        val ciphertext = Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
            updateAAD(context)
            doFinal(plaintext)
        }
        return Base64.getUrlEncoder().withoutPadding().encodeToString(byteArrayOf(1) + point + nonce + ciphertext)
    }
}
