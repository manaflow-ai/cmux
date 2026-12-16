package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

private val answerSaver = listSaver<Map<String, AgentAnswer>, String>(
    save = { answers ->
        buildList {
            for ((id, answer) in answers) {
                add(id)
                add(answer.other)
                add(answer.choices.size.toString())
                addAll(answer.choices)
            }
        }
    },
    restore = { items ->
        buildMap {
            var i = 0
            while (i < items.size) {
                val id = items[i++]
                val other = items[i++]
                val count = items[i++].toInt()
                put(id, AgentAnswer(items.subList(i, i + count).toSet(), other))
                i += count
            }
        }
    },
)

@Composable
internal fun AgentQuestionCard(row: AgentRow, submit: (Map<String, AgentAnswer>) -> Unit) {
    val palette = MaterialTheme.colorScheme
    val questions = row.questions
    if (questions.isEmpty()) return
    var page by rememberSaveable(row.id, row.permissionFingerprint) { mutableIntStateOf(0) }
    var answers by rememberSaveable(row.id, row.permissionFingerprint, stateSaver = answerSaver) {
        mutableStateOf(emptyMap<String, AgentAnswer>())
    }
    val focus = LocalFocusManager.current
    val index = page.coerceIn(questions.indices)
    val item = questions[index]
    val picked = answers[item.id] ?: AgentAnswer()
    val dark = palette.background.luminance() < .5f
    val surface = if (dark) Color(0xff1c1c1e) else Color(0xfff2f2f7)
    val tile = if (dark) Color(0xff2c2c2e) else Color(0xffe6e6eb)
    val muted = palette.onSurfaceVariant
    var editing by remember(item.id) { mutableStateOf(false) }

    fun advance() {
        val remaining = questions.nextUnanswered(index, answers)
        focus.clearFocus()
        if (remaining == null) submit(answers) else page = remaining
    }

    fun choose(option: AgentChoice) {
        answers = answers + (item.id to picked.toggle(item, option.id))
        if (!item.multiple) advance()
    }

    Column(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(20.dp)).background(surface)
            .onPreviewKeyEvent { event ->
                if (editing || event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                when (event.key) {
                    Key.DirectionLeft -> page = (index - 1).coerceAtLeast(0)
                    Key.DirectionRight -> page = (index + 1).coerceAtMost(questions.lastIndex)
                    Key.Enter -> if (picked.labels(item).isNotEmpty()) advance() else return@onPreviewKeyEvent false
                    else -> {
                        val digit = event.utf16CodePoint - '1'.code
                        choose(item.choices.getOrNull(digit) ?: return@onPreviewKeyEvent false)
                    }
                }
                true
            }.focusable().padding(horizontal = 16.dp, vertical = 15.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                item.header.uppercase(), Modifier.weight(1f), color = muted, fontWeight = FontWeight.SemiBold,
                fontSize = 12.sp, letterSpacing = .7.sp,
            )
            if (questions.size > 1) {
                Text("${index + 1} of ${questions.size}", color = muted, fontSize = 13.sp)
            }
        }
        Spacer(Modifier.height(10.dp))
        Text(item.prompt, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, lineHeight = 22.sp)
        Spacer(Modifier.height(10.dp))
        item.choices.forEach { option ->
            val chosen = option.id in picked.choices
            Row(
                Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp))
                    .background(if (chosen) palette.primary.copy(alpha = .16f) else tile)
                    .semantics { selected = chosen }
                    .clickable(role = if (item.multiple) Role.Checkbox else Role.RadioButton) { choose(option) }
                    .padding(horizontal = 14.dp, vertical = 9.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text(option.label, fontSize = 17.sp, lineHeight = 22.sp)
                    if (option.detail.isNotBlank()) {
                        Text(option.detail, fontSize = 13.sp, color = muted, lineHeight = 17.sp)
                    }
                }
                Spacer(Modifier.width(12.dp))
                Icon(
                    when {
                        chosen -> Icons.Outlined.CheckCircle
                        item.multiple -> Icons.Outlined.CheckBoxOutlineBlank
                        else -> Icons.Outlined.RadioButtonUnchecked
                    },
                    null, Modifier.size(22.dp), tint = if (chosen) palette.primary else muted,
                )
            }
            Spacer(Modifier.height(6.dp))
        }
        if (item.allowsOther) {
            BasicTextField(
                value = picked.other,
                onValueChange = { answers = answers + (item.id to picked.custom(item, it)) },
                modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(tile)
                    .onFocusChanged { editing = it.isFocused }.semantics { contentDescription = "Other answer" }
                    .padding(horizontal = 14.dp, vertical = 12.dp),
                textStyle = LocalTextStyle.current.copy(color = palette.onBackground, fontSize = 17.sp),
                cursorBrush = SolidColor(palette.primary),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { advance() }),
                decorationBox = { editor ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.weight(1f)) {
                            if (picked.other.isEmpty()) Text("Other…", color = muted, fontSize = 17.sp)
                            editor()
                        }
                        Icon(Icons.Outlined.Edit, null, Modifier.size(18.dp), tint = muted)
                    }
                },
            )
        }
        if (index > 0 || item.multiple || editing || picked.other.isNotBlank()) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (index > 0) TextButton(onClick = { page = index - 1 }) { Text("Back") }
                Spacer(Modifier.weight(1f))
                TextButton(onClick = { advance() }, enabled = picked.labels(item).isNotEmpty()) {
                    Text(if (questions.nextUnanswered(index, answers) == null) "Submit" else "Next")
                }
            }
        } else {
            Spacer(Modifier.height(10.dp))
        }
    }
}
