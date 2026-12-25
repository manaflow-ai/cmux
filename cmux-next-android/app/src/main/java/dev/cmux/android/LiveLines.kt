package dev.cmux.android

import java.io.ByteArrayOutputStream
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import org.json.JSONTokener

/** The daemon stream may split a UTF-8 code point across frames, or contain several lines. */
internal class LiveLines(
    private val read: suspend () -> ByteArray?,
    private val write: suspend (ByteArray) -> Unit,
    private val limit: Int = 16 * 1024 * 1024,
) {
    constructor(channel: MacChannel) : this(channel::recv, channel::send)

    private var frame = byteArrayOf()
    private var start = 0

    suspend fun send(json: JSONObject) {
        val bytes = (json.toString() + "\n").toByteArray()
        if (bytes.size - 1 > minOf(limit, 4 * 1024 * 1024)) throw LiveError("too_large")
        write(bytes)
    }

    suspend fun recv(): JSONObject? {
        val line = ByteArrayOutputStream()
        while (true) {
            currentCoroutineContext().ensureActive()
            if (start == frame.size) {
                frame = read() ?: if (line.size() == 0) return null else throw LiveError("invalid_reply")
                start = 0
            }
            val from = start
            while (start < frame.size && frame[start] != 10.toByte()) start++
            if (start - from > limit - line.size()) throw LiveError("too_large")
            line.write(frame, from, start - from)
            if (start == frame.size) continue
            start++
            if (line.size() == 0) continue
            try {
                val text = line.toByteArray().decodeToString(throwOnInvalidSequence = true)
                if ('\u0000' in text) throw LiveError("invalid_reply")
                val parser = JSONTokener(text)
                val value = parser.nextValue() as? JSONObject ?: throw LiveError("invalid_reply")
                if (parser.nextClean() != '\u0000') throw LiveError("invalid_reply")
                return value
            } catch (_: Exception) {
                throw LiveError("invalid_reply")
            }
        }
    }
}
