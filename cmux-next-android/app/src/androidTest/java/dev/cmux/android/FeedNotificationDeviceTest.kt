package dev.cmux.android

import android.content.ComponentName
import android.content.Context
import android.content.pm.ServiceInfo
import android.os.Build
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class FeedNotificationDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Suppress("DEPRECATION")
    @Test fun serviceIsPrivateAndStopsWithTask() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val service = app.packageManager.getServiceInfo(ComponentName(app, FeedNotificationService::class.java), 0)
        assertFalse(service.exported)
        assertTrue(service.flags and ServiceInfo.FLAG_STOP_WITH_TASK != 0)
        if (Build.VERSION.SDK_INT >= 34) {
            assertEquals(ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING, service.foregroundServiceType)
        }
    }

    @Test fun packagedRustCategoriesExposeReviewAndAnswer() {
        val offered = noticeCategories()
        assertNotNull(noticeAction(NoticeKind.PERMISSION, offered))
        assertNotNull(noticeAction(NoticeKind.QUESTION, offered))
        assertNull(noticeAction(NoticeKind.CHIEF, offered))
    }

    @Test fun demoPermissionAndLevelDoNotTouchLivePreferencesOrSystemPermissions() {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val demo = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val before = demo.getString(NOTICE_LEVEL, null)
        val initialPermission = demo.all["notifications"] as? Boolean
        val live = app.getSharedPreferences("cmux", Context.MODE_PRIVATE)
        val liveLevel = live.getString(NOTICE_LEVEL, null)
        val systemPermission = allowsFeedNotices(app)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "feed-notifications-off")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                val everything = compose.onNodeWithTag("settings.notifications.level.everything")
                everything.assertIsNotEnabled()
                compose.onNodeWithText("Allow notifications").performClick()
                everything.performScrollTo().performClick().assertIsSelected()
                compose.onNodeWithTag("settings.notifications.background").performScrollTo().assertIsNotEnabled()
                compose.runOnIdle {
                    assertEquals("everything", demo.getString(NOTICE_LEVEL, null))
                    assertEquals(liveLevel, live.getString(NOTICE_LEVEL, null))
                    assertEquals(systemPermission, allowsFeedNotices(app))
                }
            }
        } finally {
            val editor = demo.edit().putString(NOTICE_LEVEL, before)
            if (initialPermission == null) editor.remove("notifications")
            else editor.putBoolean("notifications", initialPermission)
            editor.apply()
        }
    }
}
