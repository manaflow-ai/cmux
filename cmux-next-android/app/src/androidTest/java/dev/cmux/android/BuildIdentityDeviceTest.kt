package dev.cmux.android

import androidx.core.content.FileProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class BuildIdentityDeviceTest {
    @Test fun launcherFilesAndInstrumentationBelongToTheInstalledVariant() {
        val runner = InstrumentationRegistry.getInstrumentation()
        val app = runner.targetContext
        val id = app.packageName
        val label = if (id == "dev.cmux.android") "cmux" else "cmux " + id.substringAfterLast('.').drop(1).replace('_', '-')
        assertEquals(BuildConfig.APPLICATION_ID, id)
        assertEquals("$id.test", runner.context.packageName)
        assertEquals(label, app.packageManager.getApplicationLabel(app.applicationInfo).toString())
        val launch = app.packageManager.getLaunchIntentForPackage(id)
        val component = requireNotNull(launch?.component)
        assertEquals(LauncherIcons.selected(app).alias, component.className)
        assertEquals(MainActivity::class.java.name, app.packageManager.getActivityInfo(component, 0).targetActivity)
        val uri = FileProvider.getUriForFile(app, "$id.files", File(app.cacheDir, "previews/fixture.jpg"))
        assertEquals("$id.files", uri.authority)
    }
}
