package dev.cmux.android

import android.content.SharedPreferences
import android.content.SharedPreferences.Editor
import android.content.SharedPreferences.OnSharedPreferenceChangeListener
import java.util.WeakHashMap
import org.json.JSONObject

/** Never clear() the device store. Even a transient change to lock can clear FLAG_SECURE. */
private const val LEGACY_FOLDS = "workspaceFolds."

private fun removeSessionKeys(prefs: SharedPreferences, retryFolds: Boolean = false): Editor = prefs.edit().also { edit ->
    for (key in prefs.all.keys) {
        if (retryFolds && key.startsWith(LEGACY_FOLDS)) continue
        if (!AccountPreferencePolicy.deviceSetting(key)) edit.remove(key)
    }
}

internal fun removeAccountPreferences(prefs: SharedPreferences) {
    if (!removeSessionKeys(prefs).commit()) throw IdentityError("Couldn’t clear account settings.")
}

internal class LaunchAccount(val session: LaunchSession, private val lease: AccountPreferenceLease) {
    val current: Boolean get() = lease.current
    val restorationMarker: String get() = lease.marker
    val preferences: SharedPreferences get() = lease
}

/** IdentityService holds its session gate around every transition. A new login never
 * adopts unowned values, including writes from an old build or an interrupted sign-out. */
internal class AccountPreferences(private val live: SharedPreferences) {
    private val markerKey = "account.preferences.owner.v1"
    private var current: AccountPreferenceLease? = null

    fun needsCleanup() = live.all.keys.any { !AccountPreferencePolicy.deviceSetting(it) }

    /** Called only on an existing vault login. Never import unowned writes made
     * while signed out, review fixtures or a different login's remaining keys. */
    suspend fun migrateFolds(
        account: LaunchSession,
        request: String,
        save: suspend (String, WorkspaceHistoryChange) -> Boolean,
    ) {
        if (account.review || current != null) return
        val marker = live.getString(markerKey, null)
        if (marker != null && marker != AccountPreferencePolicy.marker(account.ownerId, false, request)) return
        for ((key, value) in live.all) {
            if (!key.startsWith(LEGACY_FOLDS)) continue
            val team = key.removePrefix(LEGACY_FOLDS)
            val folds = (value as? Set<*>)?.filterIsInstance<String>().orEmpty()
                .associate { it.removePrefix("open/") to !it.startsWith("open/") }
                .filterKeys(::persistentWorkspaceFold)
            if (team.isBlank() || folds.isEmpty() || save(team, WorkspaceHistoryChange(folds, learned = true))) {
                live.edit().remove(key).commit()
            }
        }
    }

    fun activate(
        account: LaunchSession,
        request: String,
        newLogin: Boolean,
        read: (String) -> JSONObject?,
    ): LaunchAccount {
        val marker = AccountPreferencePolicy.marker(account.ownerId, account.review, request)
        val saved = live.getString(markerKey, null)
        current?.let {
            if (!newLogin && it.marker == marker && saved == marker) return LaunchAccount(account, it)
            it.close()
        }
        current = null
        if (newLogin || saved != marker) {
            val record = read(AccountPreferencePolicy.record(account.ownerId, account.review))
                ?: if (saved == null && !newLogin) {
                    // Only an existing, authenticated session can adopt the older app's live settings.
                    AccountPreferencePolicy.capture(live.all, account.review)
                } else null
            val edit = removeSessionKeys(live, retryFolds = !newLogin && saved == null && !account.review)
            for ((key, value) in AccountPreferencePolicy.restore(record, account.review)) {
                when (value) {
                    is Boolean -> edit.putBoolean(key, value)
                    is String -> edit.putString(key, value)
                }
            }
            if (!edit.putString(markerKey, marker).commit()) throw IdentityError("Couldn’t restore account settings.")
        }
        val lease = AccountPreferenceLease(live, marker)
        current = lease
        return LaunchAccount(account, lease)
    }

    fun retire(account: LaunchSession, request: String): JSONObject? {
        current?.close()
        current = null
        val saved = live.getString(markerKey, null)
        val marker = AccountPreferencePolicy.marker(account.ownerId, account.review, request)
        if (saved != null && saved != marker) return null
        return AccountPreferencePolicy.capture(live.all, account.review)
    }

    fun signedOut() {
        current?.close()
        current = null
        removeAccountPreferences(live)
    }
}

/** Holders of the old UI, stale listeners and delayed Editor.apply calls cannot
 * read or write a later owner's preferences, including another login by the same user. */
internal class AccountPreferenceLease(
    private val live: SharedPreferences,
    val marker: String,
) : SharedPreferences {
    @Volatile private var active = true
    val current: Boolean get() = active
    private val listeners = WeakHashMap<OnSharedPreferenceChangeListener, OnSharedPreferenceChangeListener>()

    @Synchronized
    fun close() {
        active = false
        listeners.values.forEach { live.unregisterOnSharedPreferenceChangeListener(it) }
        listeners.clear()
    }

    private inline fun <T> access(fallback: T, action: () -> T): T =
        synchronized(this) { if (active) action() else fallback }

    override fun getAll(): MutableMap<String, *> =
        access<MutableMap<String, *>>(mutableMapOf<String, Any>()) { live.all }
    override fun contains(key: String?) = access(false) { live.contains(key) }
    override fun getString(key: String?, defValue: String?) = access(defValue) { live.getString(key, defValue) }
    override fun getStringSet(key: String?, defValues: MutableSet<String>?) =
        access(defValues) { live.getStringSet(key, defValues)?.toMutableSet() }
    override fun getBoolean(key: String?, defValue: Boolean) = access(defValue) { live.getBoolean(key, defValue) }
    override fun getInt(key: String?, defValue: Int) = access(defValue) { live.getInt(key, defValue) }
    override fun getFloat(key: String?, defValue: Float) = access(defValue) { live.getFloat(key, defValue) }
    override fun getLong(key: String?, defValue: Long) = access(defValue) { live.getLong(key, defValue) }

    @Synchronized
    override fun registerOnSharedPreferenceChangeListener(listener: OnSharedPreferenceChangeListener?) {
        if (listener == null || !active || listener in listeners) return
        val weak = java.lang.ref.WeakReference(listener)
        val guarded = OnSharedPreferenceChangeListener { _, key ->
            access(Unit) { weak.get()?.onSharedPreferenceChanged(this, key) }
        }
        listeners[listener] = guarded
        live.registerOnSharedPreferenceChangeListener(guarded)
    }

    @Synchronized
    override fun unregisterOnSharedPreferenceChangeListener(listener: OnSharedPreferenceChangeListener?) {
        listeners.remove(listener)?.let { live.unregisterOnSharedPreferenceChangeListener(it) }
    }

    override fun edit(): Editor = object : Editor {
        private val target = live.edit()
        override fun putString(key: String?, value: String?) = apply { target.putString(key, value) }
        override fun putStringSet(key: String?, values: MutableSet<String>?) = apply { target.putStringSet(key, values) }
        override fun putBoolean(key: String?, value: Boolean) = apply { target.putBoolean(key, value) }
        override fun putInt(key: String?, value: Int) = apply { target.putInt(key, value) }
        override fun putFloat(key: String?, value: Float) = apply { target.putFloat(key, value) }
        override fun putLong(key: String?, value: Long) = apply { target.putLong(key, value) }
        override fun remove(key: String?) = apply { target.remove(key) }
        override fun clear() = apply {
            for (key in this@AccountPreferenceLease.getAll().keys) {
                if (!AccountPreferencePolicy.deviceSetting(key)) target.remove(key)
            }
        }
        override fun commit() = access(false) { target.commit() }
        override fun apply() = access(Unit) { target.apply() }
    }
}
