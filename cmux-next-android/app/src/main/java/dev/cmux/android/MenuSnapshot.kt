package dev.cmux.android

import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState

/** Immutable menu contents captured when a menu opens. Live workspace updates
 * continue in the background without replacing rows under a person's finger. */
internal data class MenuSnapshot<T>(val ownerId: String, val items: List<T>) {
    companion object {
        fun <T> capture(ownerId: String, items: List<T>) = MenuSnapshot(ownerId, items.toList())
    }
}

/** A stable menu callback that resolves its target against the latest rendered state on tap. */
@Composable
internal fun <T> rememberMenuAction(action: (T) -> Unit): (T) -> Unit {
    val latest = rememberUpdatedState(action)
    return remember { { item: T -> latest.value(item) } }
}
