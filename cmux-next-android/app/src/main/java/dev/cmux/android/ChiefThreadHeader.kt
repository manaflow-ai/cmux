package dev.cmux.android

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.platform.*
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*

@Composable
internal fun BoxScope.ChiefThreadHeader(
    ui: ChiefThreadState, title: String, leading: () -> Unit, open: (String) -> Unit,
    primary: Boolean, offlineMac: WorkspaceMacMessage?,
) {
    val session = ui.session
    val colors = MaterialTheme.colorScheme
    val shade = colors.background
    Box(Modifier.fillMaxWidth().height(94.dp).background(
        Brush.verticalGradient(listOf(shade.copy(alpha = .9f), shade.copy(alpha = .48f), Color.Transparent))))
    if (ui.reply == null) {
        Box(Modifier.fillMaxWidth().height(6.dp).testTag("chief.loadedTop")
            .clickable(onClickLabel = "Scroll to first loaded message", onClick = ui::jumpToTop))
    }
    Row(Modifier.fillMaxWidth().testTag("chief.header").padding(horizontal = 16.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.SpaceBetween) {
        when {
            primary -> ChiefCircle("Open teams", Icons.Default.Menu, leading)
            ui.reply == null -> ChiefCircle("Back to Chief", Icons.Default.ChevronLeft, leading)
            else -> Spacer(Modifier.size(44.dp))
        }
        if (ui.reply == null) ChiefThreadMenu(ui, open)
        else ChiefCircle("Cancel reply", Icons.Default.Close, { ui.reply = null })
    }
    Column(Modifier.align(Alignment.TopCenter).padding(top = 6.dp).clickable { ui.settings = true },
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(60.dp).clip(CircleShape).background(Brush.verticalGradient(
            if (chiefDarkMode) listOf(Color(0xff585369), Color(0xff302747)) else listOf(Color(0xffb9c9e7), Color(0xff7486c2))
        )), contentAlignment = Alignment.Center) {
            Text(if (primary) session.engine.avatar else homeInitials(title), color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 28.sp)
        }
        Row(Modifier.offset(y = (-4).dp).clip(CircleShape).background(chiefCapsule.copy(alpha = .9f))
            .padding(horizontal = 12.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 160.dp))
            Icon(Icons.Default.ChevronRight, null, Modifier.size(15.dp), tint = colors.onSurfaceVariant)
        }
        if (!primary && session.rows.isNotEmpty() && !session.canSend) Text(offlineMac?.title ?: stringResource(R.string.ios_chief_mobile_chief_reconnecting),
            color = colors.onSurfaceVariant, fontSize = 12.sp)
    }
}

@Composable
private fun ChiefThreadMenu(ui: ChiefThreadState, open: (String) -> Unit) {
    val session = ui.session
    val demo = session.demo
    var conversations by remember(ui.more) { mutableStateOf(false) }
    val context = LocalContext.current
    fun share(text: String) {
        val share = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        runCatching { context.startActivity(Intent.createChooser(share, null)) }
            .onFailure { session.notice = "No sharing app is available." }
    }
    Box {
        ChiefCircle(stringResource(R.string.ios_chief_mobile_chief_menu_more), Icons.Default.MoreHoriz, { ui.more = true })
        DropdownMenu(expanded = ui.more, onDismissRequest = { ui.more = false }) {
            @Composable fun action(label: String, enabled: Boolean = true, click: () -> Unit) {
                DropdownMenuItem(text = { Text(label) }, enabled = enabled, onClick = { ui.more = false; click() })
            }
            if (session.primary) {
                ChiefRootMenu(session, conversations, submenu = { conversations = it },
                    navigate = { ui.more = false; open(it) }, dismiss = { ui.more = false })
                if (conversations) return@DropdownMenu
            }
            action("Invite to cmux") { share("I’m using cmux to run my coding agents from my phone. Try it: https://cmux.com") }
            action(stringResource(R.string.ios_chief_mobile_chief_menu_chatcolors), demo || session.conversationId != null) {
                ui.palette = true
            }
            HorizontalDivider()
            val percent = java.text.NumberFormat.getPercentInstance().format(ui.zoom.toDouble())
            ChiefMenuHeading(stringResource(R.string.ios_chief_mobile_chief_zoom_title, percent))
            action(stringResource(R.string.ios_chief_mobile_chief_zoom_in), ui.zoom < 2f) {
                ui.zoom = (ui.zoom + .1f).coerceAtMost(2f)
            }
            action(stringResource(R.string.ios_chief_mobile_chief_zoom_out), ui.zoom > .75f) {
                ui.zoom = (ui.zoom - .1f).coerceAtLeast(.75f)
            }
            action(stringResource(R.string.ios_chief_mobile_chief_zoom_actual), ui.zoom != 1f) { ui.zoom = 1f }
            HorizontalDivider()
            action("Report a Response…") {
                val report = Uri.parse("mailto:founders@cmux.com?subject=Report%20a%20Chief%20response")
                runCatching { context.startActivity(Intent(Intent.ACTION_SENDTO, report)) }
                    .onFailure { session.notice = "Contact support at cmux.com/support." }
            }
        }
    }
}
