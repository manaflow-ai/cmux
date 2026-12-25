package dev.cmux.android

import android.content.SharedPreferences
import androidx.compose.runtime.Composable

// The release APK includes no developer switch command receiver.
@Suppress("UNUSED_PARAMETER")
@Composable
internal fun DeveloperSwitchCommands(prefs: SharedPreferences, demo: Boolean) = Unit
