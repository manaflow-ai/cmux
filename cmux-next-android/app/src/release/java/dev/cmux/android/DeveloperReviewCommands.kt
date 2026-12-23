package dev.cmux.android

import androidx.compose.runtime.Composable

// No review receiver or sign-in transport is linked into release builds.
@Suppress("UNUSED_PARAMETER")
@Composable
internal fun DeveloperReviewCommands(
    identity: IdentityService, demo: Boolean, ready: Boolean, signedIn: Boolean, onLogin: (LaunchAccount) -> Unit,
) = Unit
