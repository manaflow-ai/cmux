package dev.cmux.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun AgentEditCard(
    files: List<AgentRow>, modifier: Modifier, review: () -> Unit, open: (AgentRow) -> Unit,
) {
    val muted = MaterialTheme.colorScheme.onSurfaceVariant
    val large = LocalDensity.current.fontScale >= 1.5f
    val count = files.size
    val title = if (count == 1) "1 file changed" else "$count files changed"
    val added = files.sumOf { it.inserted }
    val removed = files.sumOf { it.removed }
    Column(modifier.testTag("agent.edit.card")) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("agent.edit.review")
                .clickable(onClickLabel = "Review", onClick = review).padding(horizontal = 16.dp, vertical = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Outlined.Difference, null, Modifier.size(16.dp))
            if (large) {
                Column(Modifier.weight(1f)) {
                    Text(title, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                    DiffCounts(added, removed)
                }
            } else {
                Row(Modifier.weight(1f), horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f, fill = false), fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                    DiffCounts(added, removed)
                }
                Text("Review", fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
            }
            Icon(Icons.Outlined.ChevronRight, null, Modifier.size(17.dp), tint = muted)
        }
        HorizontalDivider(Modifier.padding(start = 16.dp), color = muted.copy(.15f))
        files.forEach { file ->
            Row(
                Modifier.fillMaxWidth().heightIn(min = 44.dp).clickable { open(file) }
                    .padding(horizontal = 16.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Outlined.InsertDriveFile, null, Modifier.size(18.dp), tint = muted)
                val name = file.text.substringAfterLast('/')
                val folder = file.text.dropLast(name.length)
                if (large) {
                    Column(Modifier.weight(1f)) {
                        Text(name, fontFamily = FontFamily.Monospace, fontSize = 15.sp,
                            maxLines = 3, overflow = TextOverflow.Ellipsis)
                        if (folder.isNotEmpty()) Text(folder, fontSize = 13.sp, color = muted,
                            maxLines = 1, overflow = TextOverflow.StartEllipsis)
                        DiffCounts(file.inserted, file.removed)
                    }
                } else {
                    Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
                        Text(name, fontFamily = FontFamily.Monospace, fontSize = 15.sp,
                            maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                        if (folder.isNotEmpty()) Text(folder, Modifier.weight(1f).padding(start = 10.dp),
                            color = muted, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.StartEllipsis)
                    }
                    DiffCounts(file.inserted, file.removed)
                }
            }
        }
    }
}
