package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChiefInfoTest {
    @Test fun readsEngineChoicesAndOfferedControls() {
        val report = JSONObject("""
          {"engine":{"harness":"codex","model":"gpt-5","model_is_default":false,"effort":"high"},
           "choice":{"harness":"codex","model":"gpt-5","effort":"high"},
           "offered":{"models":[{"id":"default","name":"Default","resolves_to":"gpt-5"},{"id":"gpt-5","name":"GPT-5"}],
                      "efforts":["low","high"],"default_model":{"id":"gpt-5","name":"GPT-5"},"skills":[]},
           "recent":[{"harness":"codex","model":"gpt-5","status":"ok","ms":42,"tools":2,"cost_usd":0.1,"reply":"Done"}],
           "avatar":"AZ"}
        """)
        val options = ChiefInfoOptions.read(report)
        assertEquals(listOf("claude", "codex"), options.harnesses)
        assertEquals("codex", options.currentHarness)
        assertEquals("gpt-5", options.currentModel)
        assertEquals("high", options.currentEffort)
        assertEquals(listOf("low", "high"), options.efforts)
        assertEquals("gpt-5", options.defaultModel?.id)
        assertEquals(2, options.models.size)
        assertEquals(1, options.recent.size)
        assertEquals(2, options.recent.single().tools)
        assertTrue(options.avatarSupported)
    }

    @Test fun unknownHarnessIsPreservedAndMalformedRowsAreSkipped() {
        val report = JSONObject("""
          {"engine":{"harness":"router"},"offered":{"models":[{"name":"missing-id"},42],"efforts":["", "fast"]}}
        """)
        val options = ChiefInfoOptions.read(report)
        assertEquals(listOf("claude", "codex", "router"), options.harnesses)
        assertEquals(0, options.models.size)
        assertEquals(listOf("fast"), options.efforts)
        assertEquals("router", options.currentHarness)
        assertNull(options.currentModel)
        assertEquals("default", options.modelSelection())
    }

    @Test fun modelAndEffortSelectionsUseOfferedRunningValuesWhenChoiceIsAbsent() {
        val report = JSONObject("""
          {"engine":{"harness":"claude","model":"resolved","model_is_default":true,"effort":"balanced"},
           "offered":{"models":[{"id":"resolved","name":"Resolved"}],"efforts":["balanced"]}}
        """)
        val options = ChiefInfoOptions.read(report)
        assertEquals("resolved", options.modelSelection())
        assertEquals("balanced", options.effortSelection())
        assertNull(options.currentModel)
        assertNull(options.currentEffort)
    }

    @Test fun unresolvedOrUnofferedRunningValuesKeepDefaultRows() {
        for (flag in listOf(true, false)) {
            val report = JSONObject("""
              {"engine":{"harness":"claude","model":"other","model_is_default":$flag,"effort":"minimal"},
               "offered":{"models":[{"id":"resolved","name":"Resolved"}],"efforts":["low","high"]}}
            """)
            val options = ChiefInfoOptions.read(report)
            assertEquals("default", options.modelSelection())
            assertEquals("default", options.effortSelection())
            assertEquals(listOf("resolved"), options.models.map { it.id })
            assertEquals(if (flag) "other" else null, options.defaultModel?.id)
        }
    }

    @Test fun defaultAliasAndExplicitChoiceFollowMacPrecedence() {
        val report = JSONObject("""
          {"engine":{"model":"engine","model_is_default":true,"effort":"low"},
           "offered":{"models":[{"id":"default","resolves_to":"alias"},{"id":"alias"},{"id":"offered"}],
                      "efforts":["low","high"]}}
        """)
        assertEquals("alias", ChiefInfoOptions.read(report).modelSelection())
        report.getJSONObject("offered").put("default_model", JSONObject().put("id", "offered"))
        report.put("choice", JSONObject().put("model", "default"))
        assertEquals("offered", ChiefInfoOptions.read(report).modelSelection())
        report.put("choice", JSONObject().put("model", "older").put("effort", "legacy"))
        val chosen = ChiefInfoOptions.read(report)
        assertEquals("older", chosen.modelSelection())
        assertEquals("legacy", chosen.effortSelection())
        assertEquals("older", chosen.models.last().id)
    }
}
