package dev.cmux.android

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** The Android counterpart of PhoneKeys and MacPins. Sign-out keeps this account's keys. */
internal class IdentityProof(context: Context, userId: String, private val phoneId: String, private val macId: String) {
    private companion object {
        val lock = Any()
        const val PROVIDER = "AndroidKeyStore"
    }

    private val prefix = "cmux.phone." + PairProof.hex(
        MessageDigest.getInstance("SHA-256").digest((BuildConfig.IDENTITY_PROJECT + "\u0000" + userId).toByteArray())
    )
    // Only public Mac points are kept here. Private keys never leave AndroidKeyStore.
    private val pins = context.getSharedPreferences(prefix, Context.MODE_PRIVATE)
    private val pinName = macId.lowercase()
    private val notificationKeys = NotificationKeys(context, prefix)

    fun notificationTrust(): NotificationTrust? = synchronized(lock) {
        if (!wasPaired()) return@synchronized null
        val pinned = pins.getString(pinName, null) ?: return@synchronized null
        notificationKeys.current(macId, phoneId, pinned)
    }

    fun chiefMailboxBinding(login: String): ChiefMailboxBinding? = synchronized(lock) {
        val trust = notificationTrust() ?: return@synchronized null
        ChiefMailboxBinding(login, macId, phoneId, trust.identity, trust.box.key, PairProof.point(key("identity", create = false)))
    }

    /** Construct the typed message here. No caller can supply a signing function, approval
     * bytes, an alternate digest implementation, a terminal target or a permission. */
    fun sealChiefMailbox(
        expected: ChiefMailboxBinding, thread: String, text: String, createdAt: Long,
    ): ChiefMailboxDelivery = synchronized(lock) {
        val trust = checkNotNull(notificationTrust())
        val signer = key("identity", create = false)
        check(expected.matches(macId, phoneId, trust.identity, trust.box.key, PairProof.point(signer)))
        require(noticeReplyText(text) == text)
        val reply = NotificationMailbox(macId, phoneId, "chief", text, conversationId = thread, createdAt = createdAt)
        val sealed = reply.sealed(trust.box, trust.identity, sign = { PairProof.sign(signer, it) })
        ChiefMailboxDelivery(reply, trust.identity, sealed)
    }

    private fun store() = KeyStore.getInstance(PROVIDER).apply { load(null) }

    @Suppress("DEPRECATION")
    private fun key(kind: String, create: Boolean = true): KeyPair = synchronized(lock) {
        val alias = "$prefix.$kind"
        val entry = store().getEntry(alias, null)
        val pair = if (entry == null) {
            check(create)
            KeyPairGenerator.getInstance("EC", PROVIDER).run {
                initialize(
                    KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                        .setDigests(KeyProperties.DIGEST_SHA256)
                        .build()
                )
                generateKeyPair()
            }
        } else {
            val existing = entry as KeyStore.PrivateKeyEntry
            KeyPair(existing.certificate.publicKey, existing.privateKey)
        }
        // Match PhoneKeys' debug/simulator fallback. A shipping device needs secure hardware.
        if (!BuildConfig.DEBUG) {
            val info = KeyFactory.getInstance("EC", PROVIDER).getKeySpec(pair.private, KeyInfo::class.java)
            if (!info.isInsideSecureHardware) throw IdentityError("This phone can’t create secure approval keys.")
        }
        pair
    }

    /** A reset retains the Mac's pin. Checking for a prior pairing must never create new keys. */
    fun wasPaired(): Boolean = synchronized(lock) {
        if (!pins.contains(pinName)) return@synchronized false
        val keys = store()
        keys.isKeyEntry("$prefix.identity") && keys.isKeyEntry("$prefix.approval")
    }

    fun forget(): Unit = synchronized(lock) {
        notificationKeys.forget(macId)
        if (!pins.edit().remove(pinName).commit()) throw IdentityError("Couldn’t forget the Mac. Try again.")
    }

    fun resetKeys() = synchronized(lock) {
        val keys = store()
        keys.deleteEntry("$prefix.identity")
        keys.deleteEntry("$prefix.approval")
        notificationKeys.reset(keys)
    }

    fun forgetKeys(): Unit = synchronized(lock) {
        resetKeys()
        if (!pins.edit().clear().commit()) throw IdentityError("Couldn’t forget the paired Macs. Try again.")
    }

    fun signApproval(message: ByteArray): ByteArray = try {
        synchronized(lock) {
            // A removal racing the user's tap must never recreate the removed approval key.
            if (!wasPaired()) throw IdentityError("Reconnect to the Mac to approve this request.")
            PairProof.sign(key("approval"), message)
        }
    } catch (_: Exception) {
        throw IdentityError("Couldn’t sign this approval on this phone.")
    }

    /** The standby helper verifies this proof against the already-paired identity key. */
    suspend fun signWake(message: ByteArray): ByteArray = identityIO {
        val bytes = message.copyOf()
        if (!PairProof.isWake(bytes, macId, phoneId)) throw IdentityError("Couldn’t verify the wake request.")
        synchronized(lock) {
            if (!wasPaired()) throw IdentityError("Pair this phone with the Mac first.")
            PairProof.sign(key("identity"), bytes)
        }
    }

    /** Send the authenticated removal request only on an existing, pinned link.
     * Forgetting this phone keeps the pins so a replacement Mac cannot impersonate it. */
    suspend fun unpair(open: suspend (Map<String, String>) -> IdentityChannel) = identityIO {
        val pin = synchronized(lock) { pins.getString(pinName, null) }
            ?: throw IdentityError("This Mac isn’t paired.")
        PairProof(macId, phoneId, key("identity"), key("approval"), pin, removing = true)
            .exchange("", {}, open = open)
    }

    suspend fun authenticate(
        onWaiting: (Boolean) -> Unit = {},
        open: suspend (Map<String, String>) -> IdentityChannel,
    ): Unit = identityIO {
        val identity = key("identity")
        val approval = key("approval")
        val pin = synchronized(lock) { pins.getString(pinName, null) }
        val pushKey = synchronized(lock) { notificationKeys.prepare() }
        val challenge = PairProof(macId, phoneId, identity, approval, pin, pushKey = pushKey)
        challenge.exchange(Build.MODEL.take(64).ifBlank { "Android" }, onWaiting, androidPairingBundleId(), open)
        currentCoroutineContext().ensureActive()
        synchronized(lock) {
            val proven = challenge.provenKey ?: throw IdentityError("Couldn’t verify the Mac.")
            val current = pins.getString(pinName, null)
            if (current != pin && current != proven) throw IdentityError("The Mac’s identity changed during pairing.", IdentityIssue.CHANGED_KEY)
            if (current == null && !pins.edit().putString(pinName, proven).commit()) {
                throw IdentityError("Couldn’t save the Mac’s identity. Try again.")
            }
            // Optional push support cannot invalidate successful Mac authentication.
            try {
                notificationKeys.remember(macId, phoneId, proven, pushKey, challenge.notificationBox)
            } catch (_: Exception) {
                // A missing binding makes sealed delivery unavailable.
            }
            Unit
        }
    }
}

/** The host's dev auto-approve understands the Android package as a native identity.
 * Only tagged DEBUG packages carry this claim. The untagged debug package and every
 * release build still take the ordinary approval path. */
internal fun androidPairingBundleId(
    applicationId: String = BuildConfig.APPLICATION_ID,
    debug: Boolean = BuildConfig.DEBUG,
): String? {
    if (!debug) return null
    val match = Regex("dev[.]cmux[.]android[.]t([a-z0-9]+(?:_[a-z0-9]+)*)").matchEntire(applicationId)
        ?: return null
    val tag = match.groupValues[1].replace('_', '-')
    if (tag.length !in 1..64 || tag in setOf("default", "dev", "demo", "prod", "android-parity")) return null
    return applicationId
}

/** One auth exchange. The Mac proves its key before the phone signs, and only a final
 * acknowledgement after our signature may establish trust. */
internal class PairProof(
    private val mac: String,
    private val phone: String,
    private val identity: KeyPair,
    private val approval: KeyPair,
    private val pinned: String?,
    private val removing: Boolean = false,
    private val bytes: ApprovalEncoder = ::rustApprovalBytes,
    private val pushKey: String? = null,
) {
    private val action = if (removing) "unpair" else "pair"
    private val nonce = hex(ByteArray(16).also(SecureRandom()::nextBytes))
    private val identityKey = point(identity)
    private val approvalKey = point(approval)
    var notificationBox: NotificationBox? = null
        private set
    var provenKey: String? = null
        private set

    suspend fun exchange(
        name: String,
        onWaiting: (Boolean) -> Unit,
        bundleId: String? = null,
        open: suspend (Map<String, String>) -> IdentityChannel,
    ) {
        val push = if (pushKey == null || removing) emptyMap() else try {
            notificationProof(pushKey, identity, mac, phone, bytes)
        } catch (_: Exception) {
            emptyMap()
        }
        var receivedBox: NotificationBox? = null
        val args = mapOf(
            "identityKey" to identityKey, "approvalKey" to approvalKey, "macNonce" to nonce,
            "name" to name, "action" to action, "kind" to "phone"
        ) + push + (bundleId?.let { mapOf("bundleId" to it) } ?: emptyMap())
        var opened: IdentityChannel? = null
        try {
            val first = withTimeoutOrNull(15_000) {
                val channel = open(args)
                opened = channel
                val frame = channel.frame()
                val key = verifyMac(frame)
                if (push.isNotEmpty()) receivedBox = NotificationBox.verified(frame, mac, key, bytes)
                val proof = phoneMessage(mac, phone, frame.getString("challenge"), identityKey, approvalKey, action, bytes)
                val response = JSONObject().put("signature", hex(sign(identity, proof)))
                channel.send(response.toString().toByteArray())
                Triple(channel, key, channel.frame())
            } ?: throw IdentityError("The Mac didn’t respond. Try again.")
            val (channel, key, reply) = first
            if (!removing && reply.pending()) {
                // A held request may become an explicit Allow prompt. Repeated status frames
                // never extend the one deadline, 30 seconds beyond the Mac's approval wait.
                withTimeoutOrNull(1_830_000) {
                    var frame = reply
                    var last: Boolean? = null
                    while (frame.pending()) {
                        val asked = frame.opt("asked") != false
                        if (last == null || (!last && asked)) {
                            onWaiting(asked)
                            last = asked
                        }
                        frame = channel.frame()
                    }
                    frame.requireApproved()
                } ?: throw IdentityError("Pairing expired. Try again and choose Allow on the Mac.")
            } else reply.requireApproved()
            provenKey = key
            notificationBox = receivedBox
        } finally {
            withContext(NonCancellable) {
                withTimeoutOrNull(2000) { opened?.close() }
            }
        }
    }

    private suspend fun IdentityChannel.frame(): JSONObject {
        val bytes = receive()
        if (bytes.size !in 1..16_384) throw IdentityError("Invalid pairing reply.")
        return JSONObject(bytes.decodeToString(throwOnInvalidSequence = true))
    }

    private fun JSONObject.pending() = opt("pending") == true && !has("ok") && !has("challenge")

    private fun JSONObject.requireApproved() {
        if (opt("ok") != true || has("pending") || has("challenge") || has("error")) {
            throw IdentityError("The Mac didn’t allow this phone to connect.", IdentityIssue.DECLINED)
        }
    }

    private fun verifyMac(frame: JSONObject): String {
        if (frame.opt("mac") != mac || frame.has("proofVersion") || frame.has("ok") || frame.has("pending")) {
            throw IdentityError("The Mac sent an unexpected pairing challenge.")
        }
        val challenge = frame.opt("challenge") as? String
        if (challenge == null || !Regex("[0-9a-fA-F]{64}").matches(challenge)) {
            throw IdentityError("The Mac sent an invalid challenge.")
        }
        val key = (frame.opt("macKey") as? String)?.lowercase()
        if (pinned != null && pinned != key) throw IdentityError(
            "This Mac’s identity changed. Check the Mac before pairing again.", IdentityIssue.CHANGED_KEY,
        )
        val signature = frame.opt("macSignature") as? String
        if (key == null || signature == null || !runCatching {
                val point = unhex(key, 65)
                require(point[0] == 4.toByte())
                val xy = ECPoint(BigInteger(1, point.copyOfRange(1, 33)), BigInteger(1, point.copyOfRange(33, 65)))
                val params = (identity.public as ECPublicKey).params
                val publicKey = KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(xy, params))
                Signature.getInstance("SHA256withECDSA").run {
                    initVerify(publicKey)
                    update(approvalFields("cmux-mobile-mac-identity-v1", mac, phone, nonce, challenge).encode(bytes))
                    verify(derSignature(unhex(signature, 64)))
                }
            }.getOrDefault(false)
        ) throw IdentityError("Couldn’t verify the Mac’s identity.")
        return key
    }

    companion object {
        private const val DIGITS = "0123456789abcdef"
        fun isWake(bytes: ByteArray, mac: String, phone: String): Boolean {
            if (bytes.size !in 1..512) return false
            val fields = bytes.decodeToString().split('\n')
            return fields.size == 5 && fields[0] == "cmux-mobile wake v1" && fields[1] == mac &&
                fields[2] == phone.lowercase() && fields[3].toLongOrNull()?.let { it >= 0 && it.toString() == fields[3] } == true &&
                fields[4].length == 32 && fields[4].all { it in DIGITS }
        }
        fun hex(bytes: ByteArray) = buildString(bytes.size * 2) {
            for (b in bytes) {
                append(DIGITS[(b.toInt() and 255) shr 4])
                append(DIGITS[b.toInt() and 15])
            }
        }

        private fun unhex(text: String, size: Int): ByteArray {
            require(text.length == size * 2 && text.all { it.lowercaseChar() in DIGITS })
            return ByteArray(size) { i -> text.substring(2 * i, 2 * i + 2).toInt(16).toByte() }
        }

        fun phoneMessage(
            mac: String, phone: String, challenge: String, identity: String, approval: String,
            action: String = "pair", bytes: ApprovalEncoder = ::rustApprovalBytes,
        ) = approvalFields("cmux-mobile-link-auth-v1", mac, phone, challenge, identity, approval, action).encode(bytes)

        fun point(pair: KeyPair): String {
            val point = (pair.public as ECPublicKey).w
            return "04" + point.affineX.toString(16).padStart(64, '0') + point.affineY.toString(16).padStart(64, '0')
        }

        fun sign(key: KeyPair, message: ByteArray): ByteArray = Signature.getInstance("SHA256withECDSA").run {
            initSign(key.private)
            update(message)
            rawSignature(sign())
        }

        // AndroidKeyStore uses DER INTEGERs. The link carries exactly 32 unsigned bytes
        // for each scalar. A P-256 DER signature always uses short-form lengths.
        private fun rawSignature(der: ByteArray): ByteArray {
            require(der.size in 8..72 && der[0] == 48.toByte() && der[1].toInt() == der.size - 2)
            val raw = ByteArray(64)
            var i = 2
            repeat(2) { scalar ->
                require(der[i++].toInt() == 2)
                val count = der[i++].toInt()
                require(count in 1..33 && i + count <= der.size && der[i] >= 0)
                val skip = if (der[i].toInt() == 0) 1 else 0
                val n = count - skip
                require(n in 1..32)
                der.copyInto(raw, (scalar + 1) * 32 - n, i + skip, i + count)
                i += count
            }
            require(i == der.size)
            return raw
        }

        fun derSignature(raw: ByteArray): ByteArray {
            require(raw.size == 64)
            fun integer(offset: Int): ByteArray {
                val value = BigInteger(1, raw.copyOfRange(offset, offset + 32)).toByteArray()
                return byteArrayOf(2, value.size.toByte()) + value
            }
            val values = integer(0) + integer(32)
            return byteArrayOf(48, values.size.toByte()) + values
        }
    }
}
