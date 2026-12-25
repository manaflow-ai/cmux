package dev.cmux.android

import org.json.JSONObject

/** Parses the FCM data-only envelope. Unsigned display fields are intentionally ignored. */
internal data class FcmNoticePayload(
    val mac: String,
    val eventId: String,
    val userInfo: JSONObject,
) {
    companion object {
        private const val MAX_DATA_BYTES = 4096
        private const val MAX_BOX = 3072
        private val ID = Regex("[A-Za-z0-9._:-]{1,512}")

        fun decode(data: Map<String, String>): FcmNoticePayload? {
            val raw = data["cmuxMobile"] ?: return null
            if (raw.toByteArray(Charsets.UTF_8).size > MAX_DATA_BYTES) return null
            val mobile = runCatching { JSONObject(raw) }.getOrNull() ?: return null
            if (mobile.optInt("v", -1) != 3) return null
            val mac = mobile.text("mac") ?: return null
            val eventId = mobile.text("eventId") ?: return null
            val box = mobile.text("box") ?: return null
            val sig = mobile.text("sig") ?: return null
            if (!ID.matches(mac) || !ID.matches(eventId) || box.length !in 1..MAX_BOX ||
                sig.length != 128 || !sig.matches(Regex("[0-9a-fA-F]{128}"))) return null
            return FcmNoticePayload(mac, eventId, JSONObject().put("cmuxMobile", mobile))
        }
    }
}
