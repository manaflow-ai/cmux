package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FeedArtifactSurfaceTest {
    @Test fun terminalMatchesTheIosFilesAndLinksSheet() {
        val plan = feedArtifactSurfacePlan(FeedArtifactSurface.Terminal)
        assertEquals("Files and Links", plan.title)
        assertFalse(plan.showGrid)
        assertFalse(plan.showPicker)
        assertFalse(FeedArtifactFilter.Documents in plan.filters)
        assertEquals(
            listOf(FeedArtifactFilter.All, FeedArtifactFilter.Files, FeedArtifactFilter.Folders,
                FeedArtifactFilter.Images, FeedArtifactFilter.Videos, FeedArtifactFilter.Code,
                FeedArtifactFilter.Links), plan.filters,
        )
    }

    @Test fun agentKeepsTheChatArtifactBrowserWithoutAFilePicker() {
        val plan = feedArtifactSurfacePlan(FeedArtifactSurface.Agent)
        assertEquals("Files and Artifacts", plan.title)
        assertTrue(plan.showGrid)
        assertFalse(plan.showPicker)
        assertEquals(FeedArtifactFilter.entries.toList(), plan.filters)
    }

    @Test fun onlyAttachmentAndStandaloneFeedSurfacesShowThePicker() {
        assertFalse(feedArtifactSurfacePlan(FeedArtifactSurface.Terminal).showPicker)
        assertFalse(feedArtifactSurfacePlan(FeedArtifactSurface.Agent).showPicker)
        assertTrue(feedArtifactSurfacePlan(FeedArtifactSurface.Attachments).showPicker)
        assertTrue(feedArtifactSurfacePlan(FeedArtifactSurface.Feed).showPicker)
    }

    @Test fun terminalFixtureNamesMatchTheIosDemo() {
        assertEquals(
            listOf("index.html", "README.md", "screenshots/terminal.png", "src/link/mux.rs", "recordings/demo.mp4"),
            feedArtifactTerminalSamples.map { it.reference },
        )
    }
}
