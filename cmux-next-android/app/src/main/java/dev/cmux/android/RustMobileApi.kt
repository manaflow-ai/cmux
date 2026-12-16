package dev.cmux.android

import com.cmuxterm.mobile.ffi.feedPushJson
import com.cmuxterm.mobile.ffi.installAuthJson
import com.cmuxterm.mobile.ffi.screenJson

/** UniFFI validates the exported contract when the library is loaded.
 * The operation is the Rust operation (e.g. answer_for_action), never the Kotlin function name.
 */
internal object RustMobileApi {
    fun screen(operation: String, json: String): String = screenJson(operation, json)
    fun feedPush(operation: String, json: String): String = feedPushJson(operation, json)
    fun installAuth(operation: String, json: String): String = installAuthJson(operation, json)
}
