package dev.cmux.android

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp

internal enum class ChiefTranslationMode { MESSAGE, CONVERSATION }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefTranslationChoiceSheet(
    source: ChiefTranslationLanguage?,
    languages: List<ChiefTranslationLanguage>,
    onChoose: (ChiefTranslationMode, String) -> Unit,
    onCancel: () -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onCancel) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp)) {
            if (source == null) {
                Text("Translate From", Modifier.padding(bottom = 8.dp))
                if (languages.isEmpty()) Text("No on-device translation languages are available.")
                languages.forEach { language ->
                    TextButton(
                        onClick = { onChoose(ChiefTranslationMode.MESSAGE, language.tag) },
                        modifier = Modifier.fillMaxWidth().semantics {
                            contentDescription = "Translate from ${language.displayName}"
                        },
                    ) { Text(language.displayName) }
                }
            } else {
                Text("Translate this message or automatically translate this conversation?", Modifier.padding(bottom = 8.dp))
                TextButton(
                    onClick = { onChoose(ChiefTranslationMode.MESSAGE, source.tag) },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Translate This Message" },
                ) { Text("Translate This Message") }
                TextButton(
                    onClick = { onChoose(ChiefTranslationMode.CONVERSATION, source.tag) },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Translate Conversation" },
                ) { Text("Translate Conversation") }
            }
            TextButton(onClick = onCancel, modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Cancel" }) {
                Text("Cancel")
            }
        }
    }
}
