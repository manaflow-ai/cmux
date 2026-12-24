package dev.cmux.android

/** Pure policy helpers shared with tests. Their defaults match iOS PushTrustGate and SealedPush. */
internal fun fcmBuildConfigured(projectId: String, applicationId: String, apiKey: String, senderId: String): Boolean =
    projectId.isNotBlank() && applicationId.isNotBlank() && apiKey.isNotBlank() && senderId.isNotBlank()

internal fun fcmNoticeFresh(postedAt: Long?, now: Long): Boolean =
    postedAt?.let { it >= 0 && it >= now - 15 * 60L } ?: true

internal fun fcmPreviewsAllowed(
    outerPresent: Boolean, outerValue: Boolean, innerPresent: Boolean, innerValue: Boolean,
): Boolean = (!outerPresent || outerValue) && (!innerPresent || innerValue)

private val FCM_MUTED_MAC_ID = Regex("[A-Za-z0-9_-]{1,128}")

/** Reads only explicit false per-Mac settings. Unknown preference values fail open. */
internal fun fcmMutedMacIds(values: Map<String, *>): List<String> = values.asSequence()
    .mapNotNull { (key, value) ->
        val id = key.removePrefix("notifications.mac.")
        if (id == key || !FCM_MUTED_MAC_ID.matches(id) || value != false) null else id
    }
    .take(64)
    .toList()
