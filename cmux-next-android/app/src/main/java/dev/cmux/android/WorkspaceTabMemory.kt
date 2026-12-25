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
internal class WorkspaceTabMemory(
    context: Context,
    account: String,
    team: String,
    private val sessionActive: () -> Boolean = { true },
) {
    private val app = context.applicationContext
    private val owner = key(account)
    private val scope = key(team)
    private val generation = owners.computeIfAbsent(owner) { Any() }
    private val valid = account.isNotBlank() && team.isNotBlank()
    // Check the lease on the serialized IO queue, after any pending writes.
    // Signing in again can reuse the same owner without deleting the account.
    private val current get() = valid && sessionActive() && owners[owner] === generation

    suspend fun load(): Map<Pair<String, String>, String> = serialized {
        if (!current) return@serialized emptyMap()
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
        if (!current || macId.isBlank() || workspaceId.isBlank()) return@serialized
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

    /** Mac ids in these section keys are stable across teams. A verified owner
     * is still required, even if two accounts advertise the same Mac id. */
    suspend fun history(): WorkspaceHistoryState = serialized {
        if (!current) return@serialized WorkspaceHistoryState()
        access(app, WorkspaceHistoryState()) { db ->
            val folds = mutableSetOf<String>()
            db.rawQuery(
                "SELECT section, collapsed FROM workspace_fold WHERE account = ? ORDER BY rowid DESC LIMIT 20000",
                arrayOf(owner),
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val section = cursor.getString(0)
                    if (persistentWorkspaceFold(section)) {
                        folds += if (cursor.getInt(1) == 1) section else "open/$section"
                    }
                }
            }
            val folders = mutableMapOf<String, MutableList<String>>()
            db.rawQuery(
                "SELECT mac, path FROM recent_directory WHERE account = ? ORDER BY rowid DESC",
                arrayOf(owner),
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val path = cursor.getString(1)
                    val recent = folders.getOrPut(cursor.getString(0)) { mutableListOf() }
                    if (recent.size < RECENT_FOLDERS && workspaceHistoryPath(path)) recent.add(path)
                }
            }
            WorkspaceHistoryState(folds, folders)
        }
    }

    suspend fun saveHistory(changes: List<WorkspaceHistoryChange>): Boolean = serialized {
        if (!current) return@serialized false
        access(app, false) { db ->
            db.beginTransaction()
            try {
                val touched = mutableSetOf<String>()
                var wroteFold = false
                for (change in changes) {
                    // First observations and imports never replace an explicit local choice.
                    val conflict = if (change.learned) "IGNORE" else "REPLACE"
                    for ((section, collapsed) in change.folds) {
                        if (!persistentWorkspaceFold(section)) continue
                        db.execSQL(
                            "INSERT OR $conflict INTO workspace_fold(account,section,collapsed) VALUES(?,?,?)",
                            arrayOf(owner, section, if (collapsed) 1 else 0),
                        )
                        wroteFold = true
                    }
                    val (mac, path) = change.directory ?: continue
                    if (mac.isBlank() || !workspaceHistoryPath(path)) continue
                    db.execSQL(
                        "INSERT OR REPLACE INTO recent_directory(account,mac,path) VALUES(?,?,?)",
                        arrayOf(owner, mac, path),
                    )
                    touched += mac
                }
                if (wroteFold) {
                    db.execSQL(
                        """DELETE FROM workspace_fold WHERE rowid IN
                           (SELECT rowid FROM workspace_fold WHERE account = ? ORDER BY rowid DESC LIMIT -1 OFFSET 20000)""",
                        arrayOf(owner),
                    )
                }
                for (mac in touched) {
                    db.execSQL(
                        """DELETE FROM recent_directory WHERE rowid IN
                           (SELECT rowid FROM recent_directory WHERE account = ? AND mac = ?
                            ORDER BY rowid DESC LIMIT -1 OFFSET $RECENT_FOLDERS)""",
                        arrayOf(owner, mac),
                    )
                }
                db.setTransactionSuccessful()
                true
            } finally {
                db.endTransaction()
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
                if (db.version < 2) {
                    db.execSQL(
                        """CREATE TABLE IF NOT EXISTS workspace_fold(
                           account TEXT NOT NULL, section TEXT NOT NULL, collapsed INTEGER NOT NULL,
                           PRIMARY KEY(account, section))""",
                    )
                    db.execSQL(
                        """CREATE TABLE IF NOT EXISTS recent_directory(
                           account TEXT NOT NULL, mac TEXT NOT NULL, path TEXT NOT NULL,
                           PRIMARY KEY(account, mac, path))""",
                    )
                    db.execSQL("CREATE INDEX IF NOT EXISTS fold_owner ON workspace_fold(account)")
                    db.version = 2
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
                db.beginTransaction()
                try {
                    db.execSQL("DELETE FROM last_tab WHERE account = ?", arrayOf(owner))
                    db.execSQL("DELETE FROM workspace_fold WHERE account = ?", arrayOf(owner))
                    db.execSQL("DELETE FROM recent_directory WHERE account = ?", arrayOf(owner))
                    db.setTransactionSuccessful()
                } finally {
                    db.endTransaction()
                }
            }
        }
    }
}
