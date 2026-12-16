package dev.cmux.android

import android.os.Bundle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.ByteArrayOutputStream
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
