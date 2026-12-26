package dev.cmux.android

import android.content.ContentResolver
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Dns
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.Proxy
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit

@Composable
internal fun BrowserDownloadDialog(url: String, demo: Boolean, dismiss: () -> Unit) {
    val target = remember(url) { BrowserDownload.target(url) }
    val resolver = LocalContext.current.contentResolver
    val scope = rememberCoroutineScope()
    var transfer by remember(url) { mutableStateOf<Job?>(null) }
    var failed by remember(url) { mutableStateOf(false) }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { uri ->
        if (uri == null || target == null || demo) {
            dismiss()
        } else {
            transfer = scope.launch {
                try {
                    BrowserDownload.save(target, resolver, uri)
                    dismiss()
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // Exception messages can contain signed URLs or the destination URI.
                    failed = true
                    transfer = null
                }
            }
        }
    }
    val cancel = { transfer?.cancel(); dismiss() }
    AlertDialog(
        onDismissRequest = cancel,
        title = { Text(if (transfer == null) "Download file" else "Downloading…") },
        text = {
            Text(when {
                demo -> "Downloads are unavailable in the demo."
                target == null -> "Only public HTTPS files can be downloaded."
                failed -> "Couldn’t save the file. Check your connection and available storage. The file may be incomplete."
                transfer != null -> "Saving from ${target.host}."
                else -> "Save a file from ${target.host}? Downloads use no browser cookies and are limited to 64 MB."
            })
        },
        confirmButton = {
            if (!demo && target != null && transfer == null) {
                TextButton(onClick = {
                    failed = false
                    save.launch("download")
                }) { Text(if (failed) "Try Again" else "Save As…") }
            }
        },
        dismissButton = {
            TextButton(onClick = cancel) { Text(if (demo || target == null) "Close" else stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
        },
    )
}

internal object BrowserDownload {
    private const val maxBytes = 64L * 1024 * 1024

    fun target(raw: String): HttpUrl? {
        if (!BrowserUrlPolicy.isAllowed(raw)) return null
        val url = raw.toHttpUrlOrNull() ?: return null
        if (!BrowserUrlPolicy.isAllowed(url.toString())) return null
        return url.newBuilder().fragment(null).build()
    }

    fun redirect(from: HttpUrl, location: String): HttpUrl? {
        val resolved = from.resolve(location) ?: return null
        if (from.host != resolved.host || from.port != resolved.port) return null
        return target(resolved.toString())
    }

    // Restrict addresses in the actual connection lookup, including after a redirect.
    fun publicAddress(ip: InetAddress): Boolean {
        if (ip.isAnyLocalAddress || ip.isLoopbackAddress || ip.isLinkLocalAddress ||
            ip.isSiteLocalAddress || ip.isMulticastAddress) return false
        val bytes = ip.address
        val first = bytes[0].toInt() and 255
        val second = bytes[1].toInt() and 255
        if (bytes.size == 16) return (first and 0xe0) == 0x20
        return first in 1..223 && !(first == 100 && second in 64..127) &&
            !(first == 198 && second in 18..19)
    }

    private val client by lazy {
        OkHttpClient.Builder()
            .proxy(Proxy.NO_PROXY)
            .followRedirects(false)
            .followSslRedirects(false)
            .callTimeout(2, TimeUnit.MINUTES)
            .dns(object : Dns {
                override fun lookup(hostname: String): List<InetAddress> =
                    Dns.SYSTEM.lookup(hostname).filter(::publicAddress).ifEmpty { throw UnknownHostException() }
            })
            .build()
    }

    suspend fun save(start: HttpUrl, resolver: ContentResolver, uri: Uri) = withContext(Dispatchers.IO) {
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) throw IOException()
        var current = start
        repeat(5) {
            ensureActive()
            client.newCall(Request.Builder().url(current).build()).execute().use { response ->
                if (response.isRedirect) {
                    current = redirect(current, response.header("Location") ?: throw IOException()) ?: throw IOException()
                } else {
                    if (response.code != 200) throw IOException()
                    val body = response.body ?: throw IOException()
                    if (body.contentLength() > maxBytes) throw IOException()
                    ensureActive()
                    val stream = resolver.openOutputStream(uri, "wt") ?: throw IOException()
                    stream.use { copyBounded(body.byteStream(), it, maxBytes) }
                    return@withContext
                }
            }
        }
        throw IOException()
    }

    suspend fun copyBounded(input: InputStream, output: OutputStream, limit: Long) {
        val buffer = ByteArray(32 * 1024)
        var remaining = limit
        while (true) {
            currentCoroutineContext().ensureActive()
            val count = input.read(buffer)
            if (count < 0) return
            if (count > remaining) throw IOException()
            currentCoroutineContext().ensureActive()
            output.write(buffer, 0, count)
            remaining -= count
        }
    }
}
