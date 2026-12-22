package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

/**
 * Rebuilds the compact acpmux notifications into the whole forms older Android code consumes.
 *
 * The Mac keeps one chunk template and one row per chat on each connection. A missing template or
 * row base is reported as a gap instead of guessing. The hub then asks for a whole row or emits a
 * lag notification so the owning chat can refill from its last sequence.
 */
internal class AcpmuxDeltas {
    private data class Template(
        val sessionId: String,
        var params: JSONObject,
        var sequence: Double,
        var at: Double,
    )

    private data class HeldRow(var rowSequence: Double, var row: JSONObject)

    private val templates = mutableMapOf<Int, Template>()
    private val refs = mutableMapOf<String, Int>()
    private val rows = mutableMapOf<String, HeldRow>()

    sealed interface ChunkResult {
        data class Event(val sessionId: String, val params: JSONObject) : ChunkResult
        data object UnknownRef : ChunkResult
    }

    sealed interface RowResult {
        data class Changed(val params: JSONObject) : RowResult
        data class Gap(val sessionId: String) : RowResult
    }

    /** An event carrying chunkRef establishes the template for subsequent compact chunks. */
    fun event(input: JSONObject): JSONObject {
        val params = copy(input)
        val ref = integerRef(params.opt("chunkRef")) ?: return params
        params.remove("chunkRef")
        val sessionId = params.text("sessionId")
        if (!sessionId.isNullOrBlank()) {
            refs.remove(sessionId)?.let { templates.remove(it) }
            refs[sessionId] = ref
            templates[ref] = Template(
                sessionId = sessionId,
                params = copy(params),
                sequence = number(params.opt("seq")) ?: 0.0,
                at = number(params.opt("at")) ?: 0.0,
            )
        }
        return params
    }

    /** Applies a compact text chunk to the template established by its full event. */
    fun chunk(input: JSONObject): ChunkResult {
        val ref = integerRef(input.opt("ref")) ?: return ChunkResult.UnknownRef
        val template = templates[ref] ?: return ChunkResult.UnknownRef
        val sequence = number(input.opt("seq")) ?: return ChunkResult.UnknownRef
        val text = input.opt("text") as? String ?: return ChunkResult.UnknownRef
        val params = copy(template.params)
        val msg = params.optJSONObject("msg") ?: return ChunkResult.UnknownRef
        val rpcParams = msg.optJSONObject("params") ?: return ChunkResult.UnknownRef
        val update = rpcParams.optJSONObject("update") ?: return ChunkResult.UnknownRef
        val content = update.optJSONObject("content") ?: return ChunkResult.UnknownRef
        if (!content.has("text")) return ChunkResult.UnknownRef

        val at = template.at + (number(input.opt("dt")) ?: 0.0)
        params.put("seq", jsonNumber(sequence))
        params.put("at", jsonNumber(at))
        content.put("text", text)
        template.sequence = sequence
        template.at = at
        return ChunkResult.Event(template.sessionId, params)
    }

    /** Stores a whole session row as the base for future session_patch notifications. */
    fun changed(input: JSONObject): JSONObject {
        val params = copy(input)
        val key = key(params) ?: return params
        if (params.text("kind") == "purged") {
            rows.remove(key)
        } else {
            val rowSequence = number(params.opt("rowSeq"))
            val row = params.optJSONObject("session")
            if (rowSequence != null && row != null) rows[key] = HeldRow(rowSequence, copy(row))
        }
        return params
    }

    /** Applies a merge patch to the row held at baseRowSeq, or returns a gap. */
    fun patch(input: JSONObject): RowResult {
        val key = key(input) ?: return RowResult.Gap("")
        val held = rows[key]
        val base = number(input.opt("baseRowSeq"))
        val rowSequence = number(input.opt("rowSeq"))
        val patch = input.opt("patch")
        val row = if (held != null && base != null && rowSequence != null && patch != null &&
            base == held.rowSequence) apply(patch, held.row) else null
        if (row !is JSONObject || rowSequence == null) {
            rows.remove(key)
            return RowResult.Gap(key)
        }
        rows[key] = HeldRow(rowSequence, copy(row))
        val changed = copy(input)
        changed.remove("patch")
        changed.remove("baseRowSeq")
        changed.put("session", row)
        return RowResult.Changed(changed)
    }

    /** Returns a defensive copy for tests and diagnostics. */
    fun heldRow(sessionId: String): JSONObject? = rows[sessionId]?.row?.let(::copy)

    companion object {
        val initializeMeta: JSONObject
            get() = JSONObject().put("chunkDeltas", true).put("sessionChangedDelta", true)

        /** A row's stable key, including peer rows whose local id is qualifiedSessionId. */
        fun key(params: JSONObject): String? =
            params.text("qualifiedSessionId")
                ?: params.text("sessionId")
                ?: params.optJSONObject("session")?.text("sessionId")

        /** RFC 7386 merge patch plus acpmux's bounded `$splice` array extension. */
        fun apply(patch: Any?, target: Any?): Any? {
            val patchObject = patch as? JSONObject ?: return patch
            if (patchObject.length() == 1 && patchObject.has("\$splice")) {
                val splice = patchObject.optJSONArray("\$splice") ?: return null
                if (splice.length() != 3) return null
                val from = integer(splice.opt(0)) ?: return null
                val keep = integer(splice.opt(1)) ?: return null
                if (from < 0 || keep < 0) return null
                val held = (target as? JSONArray)?.let(::copy) ?: JSONArray()
                if (from > held.length() || keep > held.length() - from) return null
                val items = splice.optJSONArray(2) ?: return null
                val result = JSONArray()
                for (index in from until from + keep) result.put(held.opt(index))
                for (index in 0 until items.length()) result.put(items.opt(index))
                return result
            }

            val targetObject = target as? JSONObject
            val result = targetObject?.let(::copy) ?: JSONObject()
            val keys = patchObject.keys()
            while (keys.hasNext()) {
                val name = keys.next()
                val value = patchObject.opt(name)
                if (value == JSONObject.NULL) {
                    result.remove(name)
                } else {
                    val next = apply(value, result.opt(name)) ?: return null
                    result.put(name, next)
                }
            }
            return result
        }

        private fun copy(value: JSONObject): JSONObject = JSONObject(value.toString())
        private fun copy(value: JSONArray): JSONArray = JSONArray(value.toString())

        private fun integerRef(value: Any?): Int? = integer(value)?.takeIf { it >= 0 }

        private fun integer(value: Any?): Int? {
            val number = number(value) ?: return null
            if (!number.isFinite() || number % 1.0 != 0.0 || number > Int.MAX_VALUE) return null
            return number.toInt()
        }

        private fun number(value: Any?): Double? = when (value) {
            is Number -> value.toDouble()
            else -> null
        }

        private fun jsonNumber(value: Double): Any =
            if (value % 1.0 == 0.0 && value <= Long.MAX_VALUE && value >= Long.MIN_VALUE) value.toLong() else value
    }
}
