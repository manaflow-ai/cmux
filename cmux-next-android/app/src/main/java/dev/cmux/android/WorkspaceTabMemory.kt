package dev.cmux.android

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteException
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** The phone's last tab is independent of selection on the Mac. As in
 * WorkspaceMemoryDatabase, changing one workspace writes just its row. */
internal class WorkspaceTabMemory(context: Context, account: String, team: String) {
    private val app = context.applicationContext
    private val owner = key(account)
    private val scope = key(team)
    private val generation = owners.computeIfAbsent(owner) { Any() }
    private val valid = account.isNotBlank() && team.isNotBlank()

    suspend fun load(): Map<Pair<String, String>, String> = serialized {
        if (!valid || owners[owner] !== generation) return@serialized emptyMap()
        access(app, emptyMap<Pair<String, String>, String>()) { db ->
            // REPLACE assigns a fresh rowid, so the oldest selections leave first.
            db.execSQL(
                """DELETE FROM last_tab WHERE rowid IN
                   (SELECT rowid FROM last_tab WHERE account = ? ORDER BY rowid DESC LIMIT -1 OFFSET 20000)""",
                arrayOf(owner),
            )
            db.rawQuery(
                "SELECT mac, workspace, tab FROM last_tab WHERE account = ? AND team = ?",
                arrayOf(owner, scope),
            ).use { cursor ->
                buildMap {
                    while (cursor.moveToNext()) {
                        put(cursor.getString(0) to cursor.getString(1), cursor.getString(2))
                    }
                }
            }
        }
    }

    suspend fun set(macId: String, workspaceId: String, tabId: String?) = serialized {
        if (!valid || owners[owner] !== generation || macId.isBlank() || workspaceId.isBlank()) return@serialized
        access(app, Unit) { db ->
            if (tabId == null) {
                db.execSQL(
                    "DELETE FROM last_tab WHERE account = ? AND team = ? AND mac = ? AND workspace = ?",
                    arrayOf(owner, scope, macId, workspaceId),
                )
            } else {
                db.execSQL(
                    "INSERT OR REPLACE INTO last_tab(account, team, mac, workspace, tab) VALUES(?, ?, ?, ?, ?)",
                    arrayOf(owner, scope, macId, workspaceId, tabId),
                )
            }
        }
    }

    companion object {
        private val queue = Mutex()
        private val owners = ConcurrentHashMap<String, Any>()

        private fun key(id: String): String = MessageDigest.getInstance("SHA-256")
            .digest((BuildConfig.IDENTITY_PROJECT + "\u0000" + id).encodeToByteArray())
            .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }

        private suspend fun <T> serialized(block: () -> T): T =
            queue.withLock { withContext(Dispatchers.IO) { block() } }

        private fun <T> access(context: Context, fallback: T, block: (SQLiteDatabase) -> T): T = try {
            val file = File(context.noBackupFilesDir, "workspace-tabs.db")
            SQLiteDatabase.openOrCreateDatabase(file, null).use { db ->
                if (db.version == 0) {
                    db.execSQL(
                        """CREATE TABLE IF NOT EXISTS last_tab(
                           account TEXT NOT NULL, team TEXT NOT NULL, mac TEXT NOT NULL,
                           workspace TEXT NOT NULL, tab TEXT NOT NULL,
                           PRIMARY KEY(account, team, mac, workspace))""",
                    )
                    db.version = 1
                }
                block(db)
            }
        } catch (_: SQLiteException) {
            // Selection is still usable in memory on a full or unavailable disk.
            fallback
        }

        suspend fun forget(context: Context, account: String) = serialized {
            val owner = key(account)
            // A previously queued producer must never recreate the account's rows.
            owners.remove(owner)
            access(context.applicationContext, Unit) { db ->
                db.execSQL("DELETE FROM last_tab WHERE account = ?", arrayOf(owner))
            }
        }
    }
}
