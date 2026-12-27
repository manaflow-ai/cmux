package dev.cmux.android

import android.app.Activity
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.animation.ValueAnimator
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Email
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.pow
import kotlin.math.sin

// The same samples across the solid icon as WelcomeGlide.Chevron.ramp.
internal val onboardingGradient = listOf(
    0xff07ccfe, 0xff05ceff, 0xff0ac8fe, 0xff10c1fd, 0xff16b9fc, 0xff1cb2fb,
    0xff22aafa, 0xff28a2f9, 0xff2e9bf8, 0xff3494f7, 0xff3a8cf6, 0xff4184f5,
    0xff467df5, 0xff4c77f4, 0xff5071f4, 0xff536ef3, 0xff536df3,
).map { Color(it) }

@Composable
internal fun OnboardingButton(
    title: String,
    enabled: Boolean = true,
    primary: Boolean = true,
    busy: Boolean = false,
    onClick: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Button(
        enabled = enabled && !busy, onClick = onClick,
        modifier = Modifier.widthIn(max = 440.dp).fillMaxWidth().heightIn(min = 52.dp),
        colors = ButtonDefaults.buttonColors(
            containerColor = if (primary) colors.onBackground else Color.Transparent,
            contentColor = if (primary) colors.background else colors.onBackground,
            disabledContainerColor = if (primary) colors.onBackground.copy(alpha = if (busy) 1f else .4f)
                else Color.Transparent,
            disabledContentColor = if (primary) colors.background.copy(alpha = if (busy) 1f else .4f)
                else colors.onBackground.copy(alpha = .4f),
        ),
    ) {
        if (busy) CmuxSpinner(Modifier.size(20.dp), strokeWidth = 2.dp, role = "button")
        else Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, textAlign = TextAlign.Center)
    }
}

private val providerNames = mapOf("apple" to "Apple", "google" to "Google", "github" to "GitHub", "email" to "email")

@Composable
private fun ProviderRow(provider: String, primary: Boolean, busy: String?, choose: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val dark = colors.background.luminance() < .5f
    val fill = if (primary) colors.onBackground else if (dark) Color(0xff303030) else Color(0xfff0f0f0)
    val ink = if (primary) colors.background else colors.onBackground
    Button(
        onClick = choose,
        enabled = busy == null,
        modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp),
        contentPadding = PaddingValues(horizontal = 18.dp, vertical = 10.dp),
        border = BorderStroke(.5.dp, colors.onBackground.copy(alpha = .13f)),
        colors = ButtonDefaults.buttonColors(
            containerColor = fill, contentColor = ink,
            disabledContainerColor = fill, disabledContentColor = ink.copy(alpha = if (busy == provider) 1f else .5f),
        ),
    ) {
        val icon = Modifier.size(19.dp)
        when {
            busy == provider -> CmuxSpinner(icon, color = ink, strokeWidth = 2.dp, role = "button")
            provider == "google" -> Image(painterResource(R.drawable.google_logo), null, icon)
            provider == "github" -> Icon(painterResource(R.drawable.github_logo), null, icon)
            provider == "email" -> Icon(Icons.Outlined.Email, null, icon)
        }
        if (provider != "apple") Spacer(Modifier.width(11.dp))
        Text("Continue with " + providerNames.getValue(provider), fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
            textAlign = TextAlign.Center, lineHeight = 22.sp)
    }
}

@Composable
internal fun OnboardingWelcome(
    start: String, tryDemo: () -> Unit, verified: () -> Unit, mockEmailDone: (() -> Unit)?,
) {
    val colors = MaterialTheme.colorScheme
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val activity = LocalContext.current as? Activity
    val scope = rememberCoroutineScope()
    // Only remember the page. Closing and reopening a preview always starts at the address.
    var email by rememberSaveable(start) { mutableStateOf(EmailEntry.page(start, demo && mockEmailDone != null)) }
    var busy by remember { mutableStateOf(if (demo && start == "welcome-loading") "google" else null) }
    var error by remember { mutableStateOf(
        if (demo && start == "welcome-error") "Couldn’t start sign-in. Try again." else null
    ) }
    var appeared by rememberSaveable { mutableStateOf(false) }
    val intro = remember { Animatable(if (appeared || email != null || !ValueAnimator.areAnimatorsEnabled()) 2.425f else 0f) }
    LaunchedEffect(Unit) {
        appeared = true
        if (intro.value < 2.425f) intro.animateTo(2.425f, tween(2425, easing = LinearEasing))
    }
    // Read the frame clock in drawing only. Sign-in controls stay usable
    // immediately and never recompose just because the cursor blinked.
    val controls = Modifier.graphicsLayer {
        alpha = (.35f + .65f * (intro.value / .22f)).coerceAtMost(1f)
    }
    val providers = if (!BuildConfig.DEBUG || demo) providerNames.keys.toList()
        else listOf("google", "github", "email")
    fun choose(name: String) {
        if (busy != null) return
        error = null
        when {
            name == "email" -> email = EmailEntry.Page.ADDRESS
            demo -> error = "Sign-in is unavailable in the demo. Reopen cmux to use your account."
            activity == null -> error = "Open cmux to sign in."
            else -> {
                busy = name
                scope.launch {
                    try {
                        identity.openProvider(activity, name)
                    } catch (e: IdentityError) {
                        error = e.message
                    } finally {
                        busy = null
                    }
                }
            }
        }
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        val tablet = LocalConfiguration.current.smallestScreenWidthDp >= 600
        BoxWithConstraints(
            Modifier.statusBarsPadding().heightIn(max = if (tablet) 620.dp else 1600.dp).fillMaxSize(),
        ) {
            val available = maxHeight
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).heightIn(min = available)
                    .padding(horizontal = 20.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Spacer(Modifier.height(32.dp))
                Spacer(Modifier.weight(1f))
                WelcomeGlide { intro.value }
                Spacer(Modifier.weight(1f))
                Box(Modifier.heightIn(min = 64.dp).padding(vertical = 12.dp), contentAlignment = Alignment.BottomCenter) {
                    error?.let {
                        Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                            color = colors.error, fontSize = 14.sp, textAlign = TextAlign.Center)
                    }
                }
                Column(Modifier.widthIn(max = 440.dp).fillMaxWidth().then(controls),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    providers.forEachIndexed { index, name -> ProviderRow(name, index == 0, busy) { choose(name) } }
                }
                val style = TextLinkStyles(SpanStyle(color = colors.onBackground, textDecoration = TextDecoration.Underline))
                Text(
                    buildAnnotatedString {
                        append("By continuing, you agree to the ")
                        withLink(LinkAnnotation.Url("https://cmux.com/terms-of-service", style)) { append("Terms") }
                        append(" and ")
                        withLink(LinkAnnotation.Url("https://cmux.com/privacy-policy", style)) { append("Privacy Policy") }
                        append(".")
                    },
                    Modifier.widthIn(max = 315.dp).padding(top = 16.dp, bottom = 12.dp).then(controls),
                    fontSize = 13.sp, lineHeight = 17.sp, color = colors.onSurfaceVariant, textAlign = TextAlign.Center,
                )
            }
            if (BuildConfig.DEBUG) {
                TextButton(tryDemo, modifier = Modifier.align(Alignment.TopEnd).padding(horizontal = 12.dp),
                    enabled = busy == null || demo) {
                    Text("Try demo", fontSize = 13.sp, color = colors.onSurfaceVariant)
                }
            }
        }
        Image(painterResource(R.drawable.launch_mark), null, Modifier.height(86.dp).graphicsLayer {
            alpha = (1f - intro.value / .3f).coerceAtLeast(0f)
            scaleX = 1f - .12f * (1 - alpha)
            scaleY = scaleX
        })
    }
    email?.let { OnboardingEmail(it, { email = null }, verified, mockEmailDone) }
}

/** The cursor and the launch artwork share the same timing and measured geometry as WelcomeGlide.swift. */
@Composable
private fun WelcomeGlide(elapsed: () -> Float) {
    val ink = MaterialTheme.colorScheme.onBackground
    val context = LocalContext.current
    val face = remember { context.resources.getFont(R.font.onboarding_geist) }
    val paint = remember(face, ink) { wordPaint(face, ink) }
    val mark = painterResource(R.drawable.launch_mark)
    val xHeight = remember(paint) { Rect().also { paint.getTextBounds("x", 0, 1, it) }.height().toFloat() }
    val baselineX = xHeight * (1.42f * .7186f + .42f)
    val bounds = remember(paint) { Rect().also { paint.getTextBounds("cmux", 0, 4, it) } }
    val lockupWidth = baselineX + bounds.right
    val positions = remember(paint) {
        FloatArray(4) { i -> if (i == 0) 0f else paint.measureText("cmux", 0, i) - 2.5f }
    }
    val advances = remember(paint) {
        FloatArray(4) { i -> positions[i] + paint.measureText("cmux", i, i + 1) + xHeight * .1f }
    }
    Canvas(Modifier.padding(horizontal = 20.dp).widthIn(max = 292.dp).fillMaxWidth()
        .aspectRatio(lockupWidth / (xHeight * 1.42f)).semantics {
        contentDescription = "cmux"
        heading()
    }) {
        val t = elapsed()
        val scale = size.width / lockupWidth
        val xh = xHeight * scale
        val h = xh * 1.42f
        val w = h * .7186f
        val wordX = w + xh * .42f
        val flight = ((t - 1.675f) / .5f).coerceIn(0f, 1f)
        val move = if (flight < .5f) 4 * flight.pow(3) else 1 - (2 - 2 * flight).pow(3) / 2
        val landed = introOut(t, 2.135f, 2.395f)
        var offset = 0f
        for (index in advances.indices) {
            val tick = ((t - .655f - index * .1f) / .08f).coerceIn(0f, 1f)
            offset += (advances[index] * scale - offset) * (1 - (1 - tick).pow(5))
        }
        val typedX = (size.width - minOf(bounds.left * scale, offset) - offset - .6f * xh) / 2
        val textX = typedX + move * (wordX - typedX)
        if (t >= .04f && t !in 0.31f..0.49f && t !in 1.225f..1.405f && landed < 1) {
            val origin = typedX + offset
            val block = xh * .6f
            val from = listOf(0f to -1f, 1f to -1f, 1f to 0f, 1f to 1f, 0f to 1f, 0f to .56f, 0f to 0f, 0f to -.56f)
            val to = listOf(0f to -.5f, .5f to -.25f, 1f to 0f, .5f to .25f, 0f to .5f, 0f to .28f, .54f to 0f, 0f to -.28f)
            val path = Path()
            val lift = -.35f * xh * sin(PI * move).toFloat()
            for (i in from.indices) {
                val x = (origin + from[i].first * block) * (1 - move) + to[i].first * w * move
                val y = center.y + lift + from[i].second * block * (1 - move) + to[i].second * h * move
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            path.close()
            val bounds = path.getBounds()
            drawPath(path, Brush.horizontalGradient(onboardingGradient, bounds.left, bounds.right), alpha = 1 - landed)
        }
        drawContext.canvas.nativeCanvas.apply {
            save()
            translate(textX, center.y + xh / 2)
            scale(scale, scale)
            for (index in positions.indices) {
                val typedAt = .655f + index * .1f
                paint.alpha = (255 * introOut(t, typedAt, typedAt + .1f)).toInt()
                drawText("cmux", index, index + 1, positions[index], 0f, paint)
            }
            paint.alpha = 255
            restore()
        }
        if (landed > 0) {
            val height = h * 86f / 72f
            val width = height * 70f / 86f
            translate((w - width) / 2, center.y - height / 2) {
                with(mark) { draw(Size(width, height), alpha = landed) }
            }
        }
    }
}

private fun wordPaint(face: Typeface, ink: Color) = Paint(Paint.ANTI_ALIAS_FLAG).apply {
    typeface = face
    color = ink.toArgb()
    textSize = 100f
    letterSpacing = -.025f
}
