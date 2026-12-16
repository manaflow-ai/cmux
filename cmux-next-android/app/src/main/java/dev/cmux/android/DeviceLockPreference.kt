package dev.cmux.android

import android.content.SharedPreferences

/** The unlock requirement belongs to the device. Removing a session, including
 * token expiry, must never change the lock setting or clear FLAG_SECURE. */
internal fun removeAccountPreferences(prefs: SharedPreferences) {
    val edit = prefs.edit()
    for (key in prefs.all.keys) {
        if (key != "lock") edit.remove(key)
    }
    edit.apply()
}
