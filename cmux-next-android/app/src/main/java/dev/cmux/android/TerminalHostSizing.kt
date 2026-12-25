package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.withLock

/** Pure host-size-policy-v1 values shared by Settings and the Connected Devices sheet. */
internal enum class HostSizingMode(
    val wire: String,
    val title: String,
    val explanation: String,
) {
    SMALLEST(
        "smallest", "Fit the Smallest Viewer",
        "Every device showing the terminal sees all of it. A phone makes the Mac's pane smaller while it shows the terminal.",
    ),
    MAC(
        "mac", "Prefer This Mac",
        "The Mac keeps its size. Phones scroll sideways or leave space below the terminal.",
    ),
    LATEST(
        "latest", "Prefer the Active Device",
        "The device you typed on or tapped last sets the size.",
    ),
    PRIORITY(
        "priority", "Priority Order",
        "The first device in this list that shows the terminal sets the size. Drag to reorder.",
    );

    companion object {
        fun fromWire(value: String?): HostSizingMode = entries.firstOrNull { it.wire == value } ?: SMALLEST
    }
}

// Match Swift's conditional [String] cast. A number is not a viewer ID.
private fun JSONArray.sizingStrings(): List<String> {
    val strings = ArrayList<String>(length())
    for (index in 0 until length()) strings.add(opt(index) as? String ?: return emptyList())
    return strings
}

internal data class HostSizingPolicy(
    val mode: HostSizingMode = HostSizingMode.SMALLEST,
    val order: List<String> = emptyList(),
) {
    fun toJson(): JSONObject = JSONObject().put("mode", mode.wire).put("order", JSONArray(order))

    companion object {
        const val MAC_TOKEN = "mac"
        const val MAX_ORDER = 32
        private val idPattern = Regex("[A-Za-z0-9_.:-]{1,128}")

        fun fromJson(value: JSONObject?): HostSizingPolicy? {
            if (value == null) return null
            val order = value.optJSONArray("order")?.sizingStrings().orEmpty()
            return HostSizingPolicy(HostSizingMode.fromWire(value.optString("mode", null)), order)
        }

        fun deviceToken(id: String): String = "device:$id"
        fun deviceId(token: String): String? = token.takeIf { it.startsWith("device:") }
            ?.removePrefix("device:")?.takeIf(idPattern::matches)
        fun isValidToken(token: String): Boolean = token == MAC_TOKEN || deviceId(token) != null
    }
}

internal data class HostSizingGrid(val cols: Int, val rows: Int) {
    val label: String get() = "${cols}×${rows}"

    companion object {
        fun fromJson(value: JSONObject?): HostSizingGrid? {
            if (value == null) return null
            val cols = value.optInt("cols", 0)
            val rows = value.optInt("rows", 0)
            return HostSizingGrid(cols, rows).takeIf { cols > 0 && rows > 0 }
        }
    }
}

internal data class HostSizingParticipant(
    val id: String,
    val deviceKind: String,
    val deviceName: String? = null,
    val displayName: String? = null,
    val deviceId: String? = null,
    val viewport: HostSizingGrid? = null,
    val counts: Boolean = true,
) {
    val isDesktop: Boolean get() = deviceKind in setOf("mac", "tui", "linux", "windows")

    companion object {
        fun fromJson(value: JSONObject?): HostSizingParticipant? {
            val objectValue = value ?: return null
            val id = objectValue.optString("id").takeIf(String::isNotEmpty) ?: return null
            fun text(name: String): String? = objectValue.optString(name).takeIf(String::isNotEmpty)
            return HostSizingParticipant(
                id = id,
                deviceKind = text("device_kind") ?: "unknown",
                deviceName = text("device_name"),
                displayName = text("display_name"),
                deviceId = text("device_id"),
                viewport = HostSizingGrid.fromJson(objectValue.optJSONObject("viewport")),
                counts = objectValue.optBoolean("counts", false),
            )
        }
    }
}

internal data class HostSizingState(
    val generation: Int,
    val grid: HostSizingGrid,
    val reason: String,
    val owners: List<String>,
    val mode: String,
    val participants: List<HostSizingParticipant>,
) {
    companion object {
        fun fromJson(value: JSONObject?): HostSizingState? {
            val objectValue = value ?: return null
            val grid = HostSizingGrid.fromJson(objectValue) ?: return null
            val owners = objectValue.optJSONArray("owners")?.sizingStrings().orEmpty()
            val participants = objectValue.optJSONArray("participants")?.let { array ->
                (0 until array.length()).mapNotNull { HostSizingParticipant.fromJson(array.optJSONObject(it)) }
            }.orEmpty()
            return HostSizingState(
                generation = objectValue.optInt("generation", 0),
                grid = grid,
                reason = objectValue.optString("reason", "held"),
                owners = owners,
                mode = objectValue.optJSONObject("policy")?.optString("mode", "latest") ?: "latest",
                participants = participants,
            )
        }
    }
}

internal data class HostSizingPolicyInfo(
    val policy: HostSizingPolicy,
    val macParticipants: Set<String> = emptySet(),
) {
    companion object {
        fun fromJson(value: JSONObject?): HostSizingPolicyInfo? {
            val objectValue = value ?: return null
            val policy = HostSizingPolicy.fromJson(objectValue.optJSONObject("policy")) ?: return null
            val participants = objectValue.optJSONArray("mac_participants")?.sizingStrings().orEmpty().toSet()
            return HostSizingPolicyInfo(policy, participants)
        }
    }
}

internal fun normalizeHostSizingOrder(
    stored: List<String>,
    thisDeviceId: String?,
    visibleTokens: List<String> = emptyList(),
): List<String> {
    val result = ArrayList<String>(HostSizingPolicy.MAX_ORDER)
    fun add(token: String?) {
        if (token != null && result.size < HostSizingPolicy.MAX_ORDER && HostSizingPolicy.isValidToken(token) && token !in result) result += token
    }
    val current = thisDeviceId?.let(HostSizingPolicy::deviceToken)
    val pinned = listOfNotNull(HostSizingPolicy.MAC_TOKEN, current)
    val validStored = stored.filter(HostSizingPolicy::isValidToken)
    val room = HostSizingPolicy.MAX_ORDER - pinned.count { it !in validStored }
    validStored.take(room.coerceAtLeast(0)).forEach(::add)
    add(HostSizingPolicy.MAC_TOKEN)
    add(current)
    visibleTokens.forEach(::add)
    return result
}

internal class HostSizingPresentation(
    val state: HostSizingState?,
    val selfParticipant: String?,
    val macParticipants: Set<String>,
    val thisDeviceId: String?,
    val thisDeviceIsTablet: Boolean = false,
) {
    private val thisDeviceTitle get() = if (thisDeviceIsTablet) "This tablet" else "This phone"
    private val thisDeviceSymbol get() = if (thisDeviceIsTablet) "tablet" else "smartphone"

    private fun isThisMac(participant: HostSizingParticipant) = participant.id in macParticipants
    private fun isThisDevice(participant: HostSizingParticipant) =
        participant.id == selfParticipant || (thisDeviceId != null && participant.deviceId == thisDeviceId && !participant.isDesktop)

    fun title(participant: HostSizingParticipant): String = when {
        isThisMac(participant) -> "This Mac"
        isThisDevice(participant) -> thisDeviceTitle
        !participant.deviceName.isNullOrBlank() -> participant.deviceName
        !participant.displayName.isNullOrBlank() -> participant.displayName
        participant.deviceKind == "mac" -> "Another Mac"
        participant.deviceKind == "android" -> "An Android device"
        participant.deviceKind == "iphone" -> "An iPhone"
        participant.deviceKind == "ipad" -> "An iPad"
        participant.deviceKind == "tui" -> "A terminal"
        else -> "Another device"
    }

    private fun symbol(participant: HostSizingParticipant): String = when {
        isThisDevice(participant) -> thisDeviceSymbol
        participant.deviceKind in setOf("mac", "linux", "windows") -> "laptopcomputer"
        participant.deviceKind == "android" -> "smartphone"
        participant.deviceKind == "iphone" -> "iphone"
        participant.deviceKind == "ipad" -> "ipad"
        participant.deviceKind == "tui" -> "apple.terminal"
        else -> "display"
    }

    data class Row(val id: String, val title: String, val detail: String, val setsSize: Boolean, val symbol: String)
    data class OrderRow(val token: String, val title: String, val symbol: String)

    val rows: List<Row> get() = state?.participants.orEmpty().map { participant ->
        Row(participant.id, title(participant), participant.viewport?.label ?: "Not showing it",
            state?.owners?.contains(participant.id) == true, symbol(participant))
    }

    val gridTitle: String? get() = state?.grid?.let { "${it.cols} × ${it.rows}" }

    val reasonText: String? get() {
        val current = state ?: return null
        val owners = current.participants.filter { it.id in current.owners }.map(::title)
        val named = owners.joinedListOrNull()
        return when (current.reason) {
            "smallest" -> "Fits the smallest viewer" + (named?.let { ": $it" } ?: "")
            "largest" -> "Fits the largest viewer" + (named?.let { ": $it" } ?: "")
            "fixed" -> "Fixed size"
            "held" -> "Kept from the last viewer"
            "priority-fallback" -> named?.let { "Set by $it, active last" } ?: "Set by the device active last"
            "priority" -> named?.let { "Set by $it, first in order" } ?: "Set by the first device in order"
            else -> named?.let { "Set by $it" } ?: "Set by the device active last"
        }
    }

    private fun HostSizingParticipant.token(): String? = when {
        isThisMac(this) -> HostSizingPolicy.MAC_TOKEN
        else -> deviceId?.let(HostSizingPolicy::deviceToken)
    }

    fun orderRows(order: List<String>): List<OrderRow> {
        val tokens = normalizeHostSizingOrder(order, thisDeviceId, state?.participants.orEmpty().mapNotNull { it.token() })
        return tokens.map { token ->
            val participant = state?.participants?.firstOrNull { it.deviceId?.let(HostSizingPolicy::deviceToken) == token && it.id !in macParticipants }
            val title = when {
                token == HostSizingPolicy.MAC_TOKEN -> "This Mac"
                token == thisDeviceId?.let(HostSizingPolicy::deviceToken) -> thisDeviceTitle
                participant != null -> title(participant)
                else -> "Another device"
            }
            OrderRow(token, title, participant?.let(::symbol) ?: if (token == HostSizingPolicy.MAC_TOKEN) "laptopcomputer" else "display")
        }
    }

    companion object {
        fun reordered(rows: List<OrderRow>, from: Int, to: Int): List<String> {
            if (from !in rows.indices || to !in 0..rows.size) return rows.map(OrderRow::token)
            val tokens = rows.map(OrderRow::token).toMutableList()
            val moved = tokens.removeAt(from)
            val destination = to - if (from < to) 1 else 0
            tokens.add(destination.coerceIn(0, tokens.size), moved)
            return tokens
        }
    }
}

private fun List<String>.joinedListOrNull(): String? = when (size) {
    0 -> null
    1 -> first()
    2 -> "${first()} and ${last()}"
    else -> dropLast(1).joinToString(", ") + ", and " + last()
}

/** Newest-choice-wins queue used by Settings and Connected Devices editors. */
internal class HostSizePolicySaveQueue(
    private val send: suspend (Pair<String, List<String>>) -> Pair<String, List<String>>,
    private val onConfirmed: (Pair<String, List<String>>) -> Unit,
    private val onNewestFailure: (Throwable) -> Unit,
) {
    private var queued: Pair<String, List<String>>? = null
    private var running = false
    val hasQueued: Boolean get() = queued != null
    val isRunning: Boolean get() = running

    fun offer(next: Pair<String, List<String>>): Boolean {
        queued = next
        if (running) return false
        running = true
        return true
    }

    suspend fun drain() {
        check(running) { "drain called without offer" }
        try {
            while (true) {
                val next = queued ?: break
                queued = null
                try {
                    val confirmed = send(next)
                    if (queued == null) onConfirmed(confirmed)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Throwable) {
                    if (queued == null) onNewestFailure(error)
                }
            }
        } finally {
            queued = null
            running = false
        }
    }
}

/** Transport boundary for one Mac's host sizing policy. */
internal interface HostSizingService {
    val thisDeviceId: String?
    suspend fun getHostPolicy(macId: String, surface: Int?): HostSizingPolicyInfo
    suspend fun setHostPolicy(macId: String, policy: HostSizingPolicy): HostSizingPolicy
}

/**
 * Mirrors iOS HostSizePolicyModel's stale-reload fence and latest-choice-wins
 * save queue. UI may optimistically display [load] while the Mac confirms it.
 */
internal class HostSizingPolicyModel(
    val macId: String,
    val surface: Int? = null,
    private val service: HostSizingService?,
) {
    sealed interface Load {
        data object Loading : Load
        data class Loaded(val info: HostSizingPolicyInfo) : Load
        data class Failed(val message: String) : Load
    }

    @Volatile var load: Load = Load.Loading
        private set
    @Volatile var saveError: String? = null
        private set
    @Volatile var saving: Boolean = false
        private set
    val thisDeviceId: String? get() = service?.thisDeviceId

    private val lock = kotlinx.coroutines.sync.Mutex()
    private var confirmed: HostSizingPolicy? = null
    private var saveEpoch = 0
    private val saveQueue = HostSizePolicySaveQueue(
        send = { next ->
            val source = service ?: error("Not connected to this Mac.")
            val stored = source.setHostPolicy(macId, HostSizingPolicy(HostSizingMode.fromWire(next.first), next.second))
            stored.mode.wire to stored.order
        },
        onConfirmed = { actual ->
            val policy = HostSizingPolicy(HostSizingMode.fromWire(actual.first), actual.second)
            confirmed = policy
            val shown = load as? Load.Loaded
            if (shown != null) load = Load.Loaded(shown.info.copy(policy = policy))
            saveError = null
        },
        onNewestFailure = { error ->
            saveError = error.message ?: "Can't reach your Mac right now. Try again in a moment."
            val policy = confirmed
            val shown = load as? Load.Loaded
            if (policy != null && shown != null) load = Load.Loaded(shown.info.copy(policy = policy))
        },
    )

    val info: HostSizingPolicyInfo?
        get() = (load as? Load.Loaded)?.info

    suspend fun reload() {
        val source = service ?: run {
            load = Load.Failed("Not connected to this Mac.")
            return
        }
        val epoch = lock.withLock { saveEpoch }
        if (info == null) load = Load.Loading
        try {
            var fresh = source.getHostPolicy(macId, surface)
            lock.withLock {
                val shown = info?.policy
                if (epoch != saveEpoch && shown != null) {
                    fresh = fresh.copy(policy = shown)
                } else if ((saving || saveQueue.hasQueued) && shown != null) {
                    if (confirmed == null) confirmed = fresh.policy
                    fresh = fresh.copy(policy = shown)
                } else {
                    confirmed = fresh.policy
                }
                load = Load.Loaded(fresh)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (info == null) load = Load.Failed(error.message ?: "Can't reach your Mac right now. Try again in a moment.")
        }
    }

    suspend fun save(policy: HostSizingPolicy) {
        val start = lock.withLock {
            val current = info ?: return@withLock false
            if (current.policy == policy) return@withLock false
            if (confirmed == null) confirmed = current.policy
            load = Load.Loaded(current.copy(policy = policy))
            saveError = null
            val owner = saveQueue.offer(policy.mode.wire to policy.order)
            if (owner) {
                saving = true
                saveEpoch += 1
            }
            owner
        }
        if (start) {
            try {
                saveQueue.drain()
            } finally {
                lock.withLock {
                    saving = false
                    saveEpoch += 1
                }
            }
        }
    }
}
