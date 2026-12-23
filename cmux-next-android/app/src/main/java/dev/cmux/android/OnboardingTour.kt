package dev.cmux.android

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import kotlin.math.abs

internal enum class TourPage(
    val scene: String, val title: String, val caption: String, val description: String,
    val dark: Int, val light: Int,
) {
    TERMINAL("terminal", "Your terminals", "Ghostty terminals on your phone, with smooth scrolling.",
        "A terminal with build output and a row of shortcut keys.",
        R.drawable.onboarding_terminal_dark, R.drawable.onboarding_terminal_light),
    AGENT("agent", "Your agent sessions", "Agent chats, diff views and session artifacts in one place.",
        "An agent shows a file change and asks which transport to use on cellular.",
        R.drawable.onboarding_agent_dark, R.drawable.onboarding_agent_light),
    CHIEF("chief", "Chief", "Orchestrate your cmux experience with Chief.",
        "A conversation with Chief, which starts agents on your Mac.",
        R.drawable.onboarding_chief_dark, R.drawable.onboarding_chief_light),
    BROWSER("browser", "Your browser", "Stream your browser sessions.",
        "The workspace guide open in a browser tab with Find on Page and the keyboard.",
        R.drawable.onboarding_browser_dark, R.drawable.onboarding_browser_light),
}

@Composable
internal fun OnboardingTour(start: String, plan: List<FirstRunStep>, next: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val dark = colors.background.luminance() < .5f
    val pages = TourPage.entries
    val pager = rememberPagerState(
        initialPage = pages.indexOfFirst { it.scene == start.removePrefix("setup-") }.coerceAtLeast(0),
        pageCount = { pages.size },
    )
    val scope = rememberCoroutineScope()
    fun select(index: Int) {
        scope.launch { pager.animateScrollToPage(index) }
    }
    OnboardingHeader(FirstRunStep.INTRO, plan, skip = next.takeUnless { pager.currentPage == pages.lastIndex })
    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            val screen = maxHeight
            val margin = minOf(56.dp, maxWidth * .14f)
            // Keep a tall handset's illustration in proportion to the caption.
            // On a tablet the additional horizontal space supports a larger preview.
            val shotLimit = (maxWidth * 1.06f).coerceIn(340.dp, 640.dp)
            Column(Modifier.verticalScroll(rememberScrollState()).heightIn(min = screen).padding(top = 24.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                AnimatedContent(targetState = pages[pager.currentPage], label = "Tour caption",
                    modifier = Modifier.widthIn(max = 360.dp).onboardingRise(0)) { page ->
                    Text(
                        page.caption,
                        Modifier.heightIn(min = 52.dp).padding(horizontal = 20.dp).semantics {
                            heading()
                            contentDescription = "${page.title}. ${page.caption}"
                            liveRegion = LiveRegionMode.Polite
                        }.testTag("setup.intro.caption.${page.scene}"),
                        color = colors.onBackground, fontSize = 20.sp, lineHeight = 25.sp,
                        textAlign = TextAlign.Center, fontWeight = FontWeight.SemiBold,
                    )
                }
                Spacer(Modifier.height(20.dp))
                HorizontalPager(
                    state = pager,
                    contentPadding = PaddingValues(horizontal = margin),
                    pageSpacing = 12.dp,
                    modifier = Modifier.height((screen - 140.dp).coerceIn(276.dp, 640.dp))
                        .fillMaxWidth().testTag("setup.intro.tour").onboardingRise(1),
                ) { position ->
                    val page = pages[position]
                    val shot = painterResource(if (dark) page.dark else page.light)
                    // Keep the time and system icons clear even in a small preview.
                    val shape = RoundedCornerShape(percent = 6)
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Image(
                            shot, page.description,
                            Modifier.heightIn(max = shotLimit)
                                .aspectRatio(shot.intrinsicSize.width / shot.intrinsicSize.height, matchHeightConstraintsFirst = true)
                                .graphicsLayer {
                                    val behind = abs((pager.currentPage - position) + pager.currentPageOffsetFraction).coerceAtMost(1f)
                                    scaleX = 1 - behind * .06f
                                    scaleY = scaleX
                                    alpha = 1f - behind * .4f
                                }.shadow(12.dp, shape).clip(shape).border(.5.dp, colors.outlineVariant, shape),
                        )
                    }
                }
                Spacer(Modifier.weight(1f))
                Row(Modifier.onboardingRise(2), horizontalArrangement = Arrangement.Center) {
                    pages.forEachIndexed { position, page ->
                        val selected = position == pager.currentPage
                        val width by animateDpAsState(if (selected) 20.dp else 7.dp, label = "Page indicator")
                        Box(Modifier.width(width + 15.dp).height(36.dp)
                            .selectable(selected, role = Role.Tab) { select(position) }
                            .semantics { contentDescription = "${page.title}, ${position + 1} of ${pages.size}" },
                            contentAlignment = Alignment.Center) {
                            Spacer(Modifier.size(width, 7.dp).background(
                                colors.onBackground.copy(alpha = if (selected) 1f else .25f), CircleShape))
                        }
                    }
                }
            }
        }
        Box(Modifier.padding(horizontal = 20.dp, vertical = 12.dp)) {
            OnboardingButton("Continue") {
                if (!pager.isScrollInProgress) {
                    if (pager.currentPage == pages.lastIndex) next() else select(pager.currentPage + 1)
                }
            }
        }
    }
}
