package dev.cmux.android

import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Base64
import javax.crypto.KeyAgreement
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamHubIdentityTest {
    private val wire = StreamHubIdentityWire
    private val origin = "https://hub.example"
    private val uuid = "6f1c2a4e-0d3b-4c5a-9e7f-112233445566"

    @Test fun canonicalMatchesDeviceSigningTestsInSwift() {
        val body = """{"scope":"view"}""".toByteArray()
        val request = wire.canonical("put", "$origin/v1/permissions/h/v".toHttpUrl(), 1_800_000_000L, body)
        assertEquals("PUT\n/v1/permissions/h/v\n1800000000\n1994f92bb196794929460c76aba830d42b5158bf62cd96a3561f4256fb7bcc3c",
            request.decodeToString())
        val encoded = "$origin/v1/sessions/s%201/ws?ticket=a.b.c".toHttpUrl()
        assertEquals("GET\n/v1/sessions/s%201/ws?ticket=a.b.c\n7\n",
            wire.canonical("GET", encoded, 7, null).decodeToString())
        assertEquals("DELETE\n/v1/relays/r\n7\n",
            wire.canonical("DELETE", "$origin/v1/relays/r".toHttpUrl(), 7, ByteArray(0)).decodeToString())
    }

    @Test fun signatureAndPublicPointUseTheDeviceHubFormats() {
        val keys = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        val point = Base64.getDecoder().decode(wire.publicKey(keys.public))
        assertEquals(65, point.size)
        assertEquals(4, point[0].toInt())
        assertEquals(PairProof.point(keys), PairProof.hex(point))
        val message = "$uuid|viewer|sha-256 01:02:03".toByteArray()
        assertTrue(wire.viewerProof(message))
        assertFalse(wire.viewerProof("$uuid|host|sha-256 01:02:03".toByteArray()))
        assertFalse(wire.viewerProof("$uuid|viewer|sha-256 01\nbody".toByteArray()))
        val signature = PairProof.sign(keys, message)
        assertEquals(64, signature.size)
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(keys.public)
            update(message)
            verify(PairProof.derSignature(signature))
        })
    }

    @Test fun legacyAgreementRecordRestoresTheSameEcdhIdentity() {
        lateinit var record: JSONObject
        val generated = StreamHubAgreement.generate { record = it }
        val restored = StreamHubAgreement.publicKey(record)
        assertEquals(wire.publicKey(generated), wire.publicKey(restored))
        val secret = Base64.getDecoder().decode(record.getString("private"))
        val key = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(secret))
        secret.fill(0)
        val peer = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        val first = KeyAgreement.getInstance("ECDH").run {
            init(key)
            doPhase(peer.public, true)
            generateSecret()
        }
        val second = KeyAgreement.getInstance("ECDH").run {
            init(peer.private)
            doPhase(restored, true)
            generateSecret()
        }
        assertTrue(first.contentEquals(second))
    }

    @Test fun acceptsOnlyConfiguredSessionSocketAndFixedHubEndpoints() {
        val path = "/v1/sessions/$uuid/ws?ticket=a.b.c"
        assertEquals(origin + path, wire.signalTarget(origin, "wss://hub.example$path").toString())
        for (bad in listOf("ws://hub.example$path", "wss://hub.example.evil$path",
            "wss://hub.example@elsewhere.example$path", "wss://hub.example$path&ticket=a.b.c",
            "wss://hub.example$path#fragment", "wss://hub.example/v1/user/ws")) {
            assertThrows(StreamHubError::class.java) { wire.signalTarget(origin, bad) }
        }
        for (entry in listOf("/v1/sessions", "/v1/sessions/$uuid/reattach", "/v1/sessions/$uuid/end",
            "/v1/devices", "/v1/permissions?host=$uuid")) {
            assertEquals(origin + entry, wire.endpoint(origin, entry).toString())
        }
        assertThrows(StreamHubError::class.java) { wire.endpoint(origin, "/v1/sessions/../auth/stack") }
    }

    @Test fun registrationRefusalOnOlderServerHasDistinctMessage() {
        val refusal = JSONObject().put("code", "bad_request")
            .put("message", "platform must be one of macos, ios, linux, windows")
        assertEquals("unsupported_viewer", wire.failure("POST", "/v1/devices", 400, refusal))
        assertEquals("bad_request", wire.failure("POST", "/v1/sessions", 400, refusal))
        assertEquals("unauthorized", wire.failure("GET", "/v1/devices", 401, null))
        assertEquals("invalid_response", wire.failure("GET", "/v1/devices", 400,
            JSONObject().put("code", "malformed response")))
    }

    @Test fun listShowsOnlyMacsWithSharingAndOnlineFirst() {
        fun row(name: String, online: Boolean, shared: Boolean, platform: String = "macos") =
            JSONObject().put("name", name).put("platform", platform).put("id", uuid)
                .put("online", online).put("macScreenShared", shared)
        val src = JSONArray().put(row("A", false, false)).put(row("B", true, false))
            .put(row("C", true, true)).put(row("D", false, true)).put(row("E", true, true, "android"))
        assertEquals(listOf("C", "B", "A", "D"), wire.macs(src).map { it.getString("name") })
    }
}
