package dev.cmux.android

import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputConnectionWrapper
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.platform.InterceptPlatformTextInput
import androidx.compose.ui.platform.PlatformTextInputInterceptor

// A soft keyboard can request deletion directly, even on an empty field.
// Forward regular edits and key events to Compose. Only To uses this wrapper.
internal class ChiefRecipientInputConnection(
    target: InputConnection,
    private val backspace: () -> Boolean,
) : InputConnectionWrapper(target, false) {
    override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean =
        (beforeLength > 0 && afterLength == 0 && backspace()) ||
            super.deleteSurroundingText(beforeLength, afterLength)

    override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int): Boolean =
        (beforeLength > 0 && afterLength == 0 && backspace()) ||
            super.deleteSurroundingTextInCodePoints(beforeLength, afterLength)
}

@OptIn(ExperimentalComposeUiApi::class)
@Composable
internal fun ChiefRecipientInput(backspace: () -> Boolean, content: @Composable () -> Unit) {
    val delete by rememberUpdatedState(backspace)
    // Keep the IME session stable while typing and while the selection changes.
    val interceptor = remember {
        PlatformTextInputInterceptor { request, next ->
            next.startInputMethod { info ->
                ChiefRecipientInputConnection(request.createInputConnection(info)) { delete() }
            }
        }
    }
    InterceptPlatformTextInput(interceptor, content)
}
