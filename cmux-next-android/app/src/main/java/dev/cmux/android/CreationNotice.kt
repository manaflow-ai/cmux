package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalAccessibilityManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

/** Only a request with its original idempotency key supplies a retry. */
internal class CreationNotice(val detail: String, val retry: (() -> Unit)?)

@Composable
internal fun CreationNoticeCard(notice: CreationNotice, modifier: Modifier = Modifier, dismiss: () -> Unit) {
    val accessibility = LocalAccessibilityManager.current
    LaunchedEffect(notice, accessibility) {
        delay(accessibility?.calculateRecommendedTimeoutMillis(
            originalTimeoutMillis = 10_000L, containsIcons = true, containsText = true, containsControls = true,
        ) ?: 10_000L)
        dismiss()
    }
    Surface(
        modifier.padding(horizontal = 12.dp, vertical = 6.dp).widthIn(max = 540.dp).fillMaxWidth()
            .semantics { liveRegion = LiveRegionMode.Polite }.testTag("workspace.create.notice"),
        shape = RoundedCornerShape(20.dp), shadowElevation = 6.dp, color = MaterialTheme.colorScheme.surface,
    ) {
        Row(
            Modifier.padding(start = 14.dp, top = 10.dp, bottom = 10.dp, end = 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(Modifier.weight(1f).align(Alignment.CenterVertically), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Outlined.ErrorOutline, contentDescription = null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.error)
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(stringResource(R.string.workspace_create_failure_title), Modifier.testTag("toast.title"),
                        fontSize = 15.sp, lineHeight = 19.sp, fontWeight = FontWeight.SemiBold)
                    Text(notice.detail, Modifier.testTag("toast.detail"), fontSize = 14.sp, lineHeight = 18.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            TextButton(
                onClick = { dismiss(); notice.retry?.invoke() },
                modifier = Modifier.widthIn(max = 112.dp).testTag("toast.action"),
            ) {
                Text(stringResource(if (notice.retry != null) R.string.ios_design_recovery_retry else R.string.action_dismiss))
            }
        }
    }
}
