package dev.cmux.android

import java.net.URI
import org.json.JSONObject

/** The session socket checks the hub's JWS. Before dialing, bind its claims to the
 * push received on this viewer's authenticated user socket. All ticket decoding,
 * fingerprint verification, signing bytes and signaling frames come from Rust.
 */
internal class StreamRtcSignaling(
    private val ticket: JSONObject,
    private val call: (String, String) -> String = RustMobileApi::screen,
) {
    private fun base() = JSONObject().put("jws", ticket.getString("ticket"))
        .put("signalUrl", ticket.getString("signalURL"))

    private fun ask(op: String, payload: JSONObject): JSONObject {
        val result = JSONObject(call("screen_ticket_$op", payload.toString()))
        if (result.has("error")) throw StreamHubError("invalid_signal")
        return result
    }

    fun socket(now: Long): String {
        val peerKey = ticket.getJSONObject("peer").getString("signingKey")
        val session = ticket.getString("sessionId")
        val endpoint = URI(ticket.getString("signalURL"))
        if (peerKey.isBlank() || session.isBlank() || endpoint.scheme != "wss" ||
            endpoint.host == null || endpoint.userInfo != null || endpoint.fragment != null ||
            endpoint.rawQuery != null || endpoint.rawPath != "/v1/sessions/$session/ws"
        ) throw StreamHubError("invalid_ticket")
        val answer = ask("open", base().put("expectedPeerKey", peerKey))
        val claims = answer.getJSONObject("ticket")
        val scope = ticket.getString("scope")
        if (claims.getString("role") != "viewer" || ticket.getString("role") != "viewer" ||
            claims.getString("sessionID") != session || claims.getString("peerKey") != peerKey ||
            scope !in setOf("full", "view") || claims.getString("scope") != scope ||
            claims.getDouble("expires") <= now / 1000.0 || !answer.getBoolean("helloPeerPresent")
        ) throw StreamHubError("invalid_ticket")
        return answer.getString("socketUrl")
    }

    fun receive(text: String): JSONObject? =
        ask("receive", base().put("text", text)).optJSONObject("inbound")

    fun offer(sdp: String, sign: (ByteArray) -> String): String {
        val message = ask("signing_message", base().put("sdp", sdp)).getString("message")
        return outbound(JSONObject().put("type", "offer").put("sdp", sdp), sign(message.toByteArray()))
    }

    fun outbound(signal: JSONObject, signature: String? = null) =
        ask("outbound", JSONObject().put("signal", signal).put("fpSig", signature)).getString("text")
}
