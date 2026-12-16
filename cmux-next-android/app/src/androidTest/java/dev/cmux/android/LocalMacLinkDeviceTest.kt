package dev.cmux.android

import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Opt in with scripts/verify-local-link.py on a disposable emulator.
 * Real encrypted link, fake account and stub daemon. Never read the account vault. */
@RunWith(AndroidJUnit4::class)
class LocalMacLinkDeviceTest {
    /** Opt in with verify-supervised-pairing.py. This drives the production PairProof
     * against an isolated Rust host supervised over its stdio control stream. */
    @Test fun packagedLinkPerformsSupervisedPairing() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.containsKey("localPairing"))
        check(BuildConfig.DEBUG)
        val owner = requireNotNull(args.getString("localPairing"))
        require(owner.matches(Regex("[0-9a-f]{32}")))
        val port = requireNotNull(args.getString("localPort")).toInt()
        require(port in 1024..65535)
        val mac = UUID.fromString(requireNotNull(args.getString("localMac"))).toString()
        val phone = UUID.fromString(requireNotNull(args.getString("localPhone"))).toString()
        val runner = InstrumentationRegistry.getInstrumentation()
        fun stage(name: String) = runner.sendStatus(2, Bundle().apply { putString("pairStage", name) })
        val generator = java.security.KeyPairGenerator.getInstance("EC").apply {
            initialize(java.security.spec.ECGenParameterSpec("secp256r1"))
        }
        val phoneIdentity = generator.generateKeyPair()
        val phoneApproval = generator.generateKeyPair()
        LinkTransport.init(runner.targetContext)
        kotlinx.coroutines.runBlocking {
            withTimeout(90_000L) {
                LinkTransport.resetWarmState()
                val link = LinkTransport.connect(
                    "http://127.0.0.1:$port", "user:$owner", "local", phone, mac,
                    transport = "wireguard", forceRelay = true, noVideoLane = true,
                    noWebrtcMedia = true, ultra = "off",
                )
                try {
                    stage("connect")
                    val proof = PairProof(mac, phone, phoneIdentity, phoneApproval, null)
                    proof.exchange("Android fixture", { asked -> stage(if (asked) "asked" else "held") }) { values ->
                        val channel = link.openChannel("auth", org.json.JSONObject(values).toString())
                        object : IdentityChannel {
                            override suspend fun send(data: ByteArray) = channel.send(data)
                            override suspend fun receive(): ByteArray = checkNotNull(channel.recv())
                            override suspend fun close() = channel.close()
                        }
                    }
                    check(!proof.provenKey.isNullOrBlank())
                    val echo = link.openChannel("echo")
                    try {
                        val payload = "supervised-pairing".toByteArray()
                        echo.send(payload)
                        assertArrayEquals(payload, checkNotNull(echo.recv()))
                    } finally {
                        withContext(NonCancellable) { echo.close() }
                    }
                    stage("paired")
                } finally {
                    withContext(NonCancellable) { link.close() }
                    LinkTransport.resetWarmState()
                }
                stage("closed")
            }
        }
    }

    /** Opt in with verify-local-link.py --reconnect. The fixture deliberately keeps the
     * identity and approval keys in AndroidKeyStore between two links, then checks that a
     * different pinned Mac key is refused and all disposable aliases are removed. */
    @Test fun packagedLinkPerformsTrustedReconnectAndRejectsWrongKey() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.containsKey("localReconnect"))
        check(BuildConfig.DEBUG)
        val owner = requireNotNull(args.getString("localReconnect"))
        require(owner.matches(Regex("[0-9a-f]{32}")))
        val port = requireNotNull(args.getString("localPort")).toInt()
        require(port in 1024..65535)
        val mac = UUID.fromString(requireNotNull(args.getString("localMac"))).toString()
        val phone = UUID.fromString(requireNotNull(args.getString("localPhone"))).toString()
        val runner = InstrumentationRegistry.getInstrumentation()
        fun stage(name: String) = runner.sendStatus(2, Bundle().apply { putString("pairStage", name) })
        val prefix = "cmux.test.reconnect.$owner"
        val identityAlias = "$prefix.identity"
        val approvalAlias = "$prefix.approval"
        val wrongPinned = requireNotNull(args.getString("localWrongPinned"))
        require(wrongPinned.matches(Regex("04[0-9a-f]{128}")))
        val aliases = listOf(identityAlias, approvalAlias)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        check(aliases.none(store::containsAlias))
        try {
            val phoneIdentity = fixtureKey(identityAlias)
            val phoneApproval = fixtureKey(approvalAlias)
            LinkTransport.init(runner.targetContext)
            runBlocking {
                withTimeout(180_000L) {
                    suspend fun connect() = LinkTransport.connect(
                        "http://127.0.0.1:$port", "user:$owner", "local", phone, mac,
                        transport = "wireguard", forceRelay = true, noVideoLane = true,
                        noWebrtcMedia = true, ultra = "off",
                    )
                    LinkTransport.resetWarmState()
                    val first = connect()
                    val firstProof = PairProof(mac, phone, phoneIdentity, phoneApproval, null)
                    try {
                        stage("connect")
                        firstProof.exchange("Android reconnect fixture", { asked ->
                            stage(if (asked) "asked" else "held")
                        }) { values -> first.auth(values) }
                        check(!firstProof.provenKey.isNullOrBlank())
                        echo(first)
                        stage("paired")
                    } finally {
                        withContext(NonCancellable) { first.close() }
                        stage("closed")
                    }

                    LinkTransport.resetWarmState()
                    val reconnect = connect()
                    val reconnectProof = PairProof(
                        mac, phone, fixtureKey(identityAlias), fixtureKey(approvalAlias), firstProof.provenKey,
                    )
                    try {
                        stage("reconnect-connect")
                        reconnectProof.exchange("Android reconnect fixture", { error("trusted reconnect was held") }) {
                            reconnect.auth(it)
                        }
                        check(reconnectProof.provenKey == firstProof.provenKey)
                        echo(reconnect)
                        stage("reconnect-paired")
                    } finally {
                        withContext(NonCancellable) { reconnect.close() }
                        stage("reconnect-closed")
                    }

                    LinkTransport.resetWarmState()
                    val wrong = connect()
                    val wrongProof = PairProof(
                        mac, phone, phoneIdentity, phoneApproval, wrongPinned,
                    )
                    try {
                        stage("wrong-connect")
                        try {
                            wrongProof.exchange("Android wrong-key fixture", { asked ->
                                stage(if (asked) "wrong-asked" else "wrong-held")
                            }) { values -> wrong.auth(values) }
                            error("wrong Mac key was accepted")
                        } catch (failure: IdentityError) {
                            check(failure.issue == IdentityIssue.CHANGED_KEY && wrongProof.provenKey == null)
                            stage("wrong-refused")
                        }
                    } finally {
                        withContext(NonCancellable) { wrong.close() }
                        stage("wrong-closed")
                    }
                    LinkTransport.resetWarmState()
                }
            }
        } finally {
            val cleanup = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            aliases.forEach { if (cleanup.containsAlias(it)) cleanup.deleteEntry(it) }
            check(aliases.none(cleanup::containsAlias))
            stage("removed")
            runBlocking { LinkTransport.resetWarmState() }
        }
    }

    @Test fun packagedLinkReachesLocalHost() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue(args.containsKey("localFixture"))
        check(BuildConfig.DEBUG)
        val owner = requireNotNull(args.getString("localFixture"))
        require(owner.matches(Regex("[0-9a-f]{32}")))
        val port = requireNotNull(args.getString("localPort")).toInt()
        require(port in 1024..65535)
        val mac = UUID.fromString(requireNotNull(args.getString("localMac"))).toString()
        val phone = UUID.randomUUID().toString()
        val runner = InstrumentationRegistry.getInstrumentation()
        fun stage(name: String) = runner.sendStatus(2, Bundle().apply { putString("linkStage", name) })
        LinkTransport.init(runner.targetContext)
        runBlocking {
            withTimeout(90_000L) {
                LinkTransport.resetWarmState()
                try {
                    stage("connect")
                    // No plain UDP, TURN, media sessions or Internet services. The
                    // relay path enum also covers ws:// on the loopback fixture.
                    val link = LinkTransport.connect(
                        "http://127.0.0.1:$port", "user:$owner", "local", phone, mac,
                        transport = "wireguard", forceRelay = true, noVideoLane = true,
                        noWebrtcMedia = true, ultra = "off",
                    )
                    try {
                        stage("ping")
                        link.ping()
                        assertEquals("HTTPS_RELAY", link.path)
                        stage("echo")
                        echo(link)
                        stage("identify")
                        identify(link, phone)
                        assertEquals("HTTPS_RELAY", link.path)
                    } finally {
                        withContext(NonCancellable) { link.close() }
                    }
                    assertTrue(link.isClosed)
                } finally {
                    LinkTransport.resetWarmState()
                }
            }
        }
        stage("closed")
    }

    private suspend fun echo(link: MacLink) {
        val channel = link.openChannel("echo")
        try {
            val sent = ByteArray(100_000) { (it * 31).toByte() }
            channel.send(sent)
            val received = ByteArrayOutputStream(sent.size)
            while (received.size() < sent.size) {
                val frame = checkNotNull(channel.recv())
                check(frame.isNotEmpty() && frame.size <= sent.size - received.size())
                received.write(frame)
            }
            assertArrayEquals(sent, received.toByteArray())
        } finally {
            withContext(NonCancellable) { channel.close() }
        }
    }

    private fun fixtureKey(alias: String): KeyPair {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = store.getEntry(alias, null) as? KeyStore.PrivateKeyEntry
        if (existing != null) return KeyPair(existing.certificate.publicKey, existing.privateKey)
        return KeyPairGenerator.getInstance("EC", "AndroidKeyStore").apply {
            initialize(
                KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                    .setDigests(KeyProperties.DIGEST_SHA256)
                    .build()
            )
        }.generateKeyPair()
    }

    private suspend fun MacLink.auth(values: Map<String, String>): IdentityChannel {
        val channel = openChannel("auth", org.json.JSONObject(values).toString())
        return object : IdentityChannel {
            override suspend fun send(data: ByteArray) = channel.send(data)
            override suspend fun receive(): ByteArray = checkNotNull(channel.recv())
            override suspend fun close() = channel.close()
        }
    }

    private suspend fun identify(link: MacLink, phone: String) = coroutineScope {
        val channel = link.openChannel("daemon")
        val daemon = LiveDaemon(LiveLines(channel))
        val reader = launch { daemon.listen {} }
        try {
            daemon.request("set-client-info", LiveRpc.info(phone, "Android fixture"))
            val data = daemon.request("identify")
            assertTrue(data.getBoolean("stub"))
            assertEquals("cmux-mobile-stub-tui", data.getString("app"))
            assertEquals(12, data.getInt("protocol"))
        } finally {
            reader.cancel()
            withContext(NonCancellable) { channel.close() }
        }
    }
}
