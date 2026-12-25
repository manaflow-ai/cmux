package dev.cmux.android

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.view.textclassifier.TextClassificationManager
import android.view.textclassifier.TextLanguage
import androidx.compose.runtime.*
import kotlinx.coroutines.*

/** One controller per account / team / Mac / conversation / preferred language.
 * Only the language choice is saved. Message text and results are session-local. */
internal class ChiefTranslations(
    private val session: ChiefSession,
    private val scope: CoroutineScope,
    private val prefs: SharedPreferences,
    private val preferenceKey: String?,
    private val provider: AndroidOnDeviceChiefTranslator?,
    private val target: String,
    private val context: Context,
) {
    var translationRow by mutableStateOf<ChiefBubble?>(null)
        private set
    var translationSource by mutableStateOf<ChiefTranslationLanguage?>(null)
    var translationSourceTag by mutableStateOf(
        preferenceKey?.let { prefs.getString(it, null) }?.takeIf(::validChiefLanguage)
    )
        private set
    val automaticTranslation get() = translationSourceTag != null
    var translationAvailability by mutableStateOf<ChiefTranslationAvailability?>(null)
        private set
    private var languages by mutableStateOf(emptyList<ChiefTranslationLanguage>())
    val translationAvailable get() = languages.isNotEmpty()
    fun translationLanguages() = languages
    val translationEntries = mutableStateMapOf<String, ChiefTranslationEntry>()
    private val detected = mutableMapOf<String, Pair<String, String?>>()
    private var worker: Job? = null
    private var recognizing: Job? = null
    private var disposed = false

    fun dispose() {
        disposed = true
        worker?.cancel()
        recognizing?.cancel()
        detected.clear()
        translationEntries.clear()
    }

    private fun current(row: ChiefBubble) =
        !disposed && !row.retracted && session.rows.any { it.id == row.id && !it.retracted && it.body == row.body }

    suspend fun refreshTranslationCapabilities() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || provider == null || disposed) return
        provider.refreshCapabilities()
        if (disposed) return
        languages = provider.supportedLanguages(target).filterNot { chiefTranslationLanguageMatches(it.tag, target) }
        translationAvailability = translationSourceTag?.let { provider.availability(it, target) }
        // A person may have installed the requested model while Settings was visible.
        for ((id, entry) in translationEntries.toMap()) {
            if (entry.phase == ChiefTranslationPhase.NOT_DOWNLOADED &&
                provider.availability(entry.sourceTag, target) == ChiefTranslationAvailability.INSTALLED) {
                val row = session.rows.find { it.id == id && it.body == entry.original } ?: continue
                enqueue(row, entry.sourceTag, entry.automatic)
            }
        }
    }

    fun openTranslation(row: ChiefBubble) {
        if (!current(row) || row.body.isBlank() || !translationAvailable) return
        closeTranslation()
        recognizing = scope.launch {
            val tag = detect(row)
            if (!current(row)) return@launch
            translationSource = languages.firstOrNull { tag != null && chiefTranslationLanguageMatches(it.tag, tag) }
            translationRow = row
        }
    }

    fun closeTranslation() {
        recognizing?.cancel()
        translationRow = null
        translationSource = null
    }

    fun translatedText(row: ChiefBubble): String {
        val value = translationEntries[row.id]
        return if (value != null && value.original == row.body && !row.retracted && !value.showsOriginal)
            value.translated ?: row.body else row.body
    }

    fun translationCaption(row: ChiefBubble): String? =
        chiefTranslationCaption(translationEntries[row.id]?.takeIf { it.original == row.body && !row.retracted })

    fun toggleTranslation(row: ChiefBubble) {
        val entry = translationEntries[row.id] ?: return
        if (!current(row) || entry.original != row.body) return
        when (entry.phase) {
            ChiefTranslationPhase.TRANSLATED -> translationEntries[row.id] = entry.copy(showsOriginal = !entry.showsOriginal)
            ChiefTranslationPhase.NOT_DOWNLOADED -> openTranslationSettings()
            ChiefTranslationPhase.FAILED -> enqueue(row, entry.sourceTag, entry.automatic)
            ChiefTranslationPhase.TRANSLATING -> Unit
        }
    }

    fun chooseTranslation(mode: ChiefTranslationMode, sourceTag: String) {
        val row = translationRow ?: return
        closeTranslation()
        if (!current(row) || languages.none { it.tag == sourceTag } || provider == null) return
        val automatic = mode == ChiefTranslationMode.CONVERSATION
        if (automatic) {
            if (sourceTag != translationSourceTag) clearAutomatic()
            translationSourceTag = sourceTag
            translationAvailability = provider.availability(sourceTag, target)
            preferenceKey?.let { prefs.edit().putString(it, sourceTag).apply() }
        }
        // The explicitly pressed message participates even if it is ours or ambiguous.
        enqueue(row, sourceTag, automatic)
    }

    private fun clearAutomatic() {
        translationEntries.filterValues { it.automatic }.keys.forEach(translationEntries::remove)
    }

    fun stopAutomaticTranslation() {
        clearAutomatic()
        translationSourceTag = null
        translationAvailability = null
        preferenceKey?.let { prefs.edit().remove(it).apply() }
    }

    suspend fun scheduleAutomaticTranslation() {
        if (disposed) return
        if (!automaticTranslation && translationEntries.isEmpty() && translationRow == null) return
        val rows = session.rows.associateBy { it.id }
        detected.keys.retainAll(rows.keys)
        if (translationRow?.let { !current(it) } == true) closeTranslation()
        for ((id, entry) in translationEntries.toMap()) {
            val row = rows[id]
            if (row == null || row.retracted || row.body != entry.original) {
                translationEntries.remove(id)
                if (row != null && !entry.automatic) enqueue(row, entry.sourceTag, false)
            }
        }
        val source = translationSourceTag ?: return
        if (translationAvailability != ChiefTranslationAvailability.INSTALLED) return
        for (row in rows.values) {
            if (row.mine || row.retracted || row.body.isBlank() || translationEntries.containsKey(row.id)) continue
            val language = detect(row) ?: continue
            if (disposed || source != translationSourceTag) return
            if (chiefTranslationLanguageMatches(language, source) && current(row) && !translationEntries.containsKey(row.id)) {
                enqueue(row, source, true)
            }
        }
    }

    private suspend fun detect(row: ChiefBubble): String? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        detected[row.id]?.takeIf { it.first == row.body }?.let { return it.second }
        val tag = withContext(Dispatchers.IO) {
            try {
                val manager = context.getSystemService(TextClassificationManager::class.java)
                val request = TextLanguage.Request.Builder(row.body.take(2048)).build()
                val result = manager?.textClassifier?.detectLanguage(request)
                if (result == null || result.localeHypothesisCount == 0) null else {
                    val language = result.getLocale(0)
                    language.toLanguageTag().takeIf { result.getConfidenceScore(language) >= 0.5f }
                }
            } catch (_: RuntimeException) { null }
        }
        if (current(row)) detected[row.id] = row.body to tag
        return tag
    }

    fun openTranslationSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        try {
            val settings = provider?.settingsIntent()
            if (settings != null) {
                settings.send()
                return
            }
        } catch (_: android.app.PendingIntent.CanceledException) {
            // The framework may revoke a provider's settings action.
        } catch (_: SecurityException) {
            // A managed device may restrict language model settings.
        }
        session.notice = "Open Android Settings to download the language."
    }

    private fun enqueue(row: ChiefBubble, source: String, automatic: Boolean) {
        if (disposed || provider == null || row.retracted || row.body.isBlank()) return
        val phase = when {
            row.body.length > CHIEF_TRANSLATION_MAX_CHARS -> ChiefTranslationPhase.FAILED
            else -> when (provider.availability(source, target)) {
                ChiefTranslationAvailability.INSTALLED -> ChiefTranslationPhase.TRANSLATING
                ChiefTranslationAvailability.DOWNLOADABLE -> ChiefTranslationPhase.NOT_DOWNLOADED
                ChiefTranslationAvailability.UNSUPPORTED -> ChiefTranslationPhase.FAILED
            }
        }
        translationEntries[row.id] = ChiefTranslationEntry(row.body, source, phase, automatic = automatic)
        if (phase != ChiefTranslationPhase.TRANSLATING || worker?.isActive == true) return
        worker = scope.launch {
            yield()
            while (isActive && !disposed) {
                val batch = chiefTranslationBatch(translationEntries)
                if (batch.isEmpty()) break
                val language = batch.values.first().sourceTag
                val result = try {
                    withTimeoutOrNull(8_000) {
                        provider.translate(batch.mapValues { it.value.original }, language, target)
                    } ?: Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed))
                } catch (error: CancellationException) {
                    throw error
                } catch (error: RuntimeException) {
                    Result.failure(error)
                }
                ensureActive()
                val live = session.rows.associateBy { it.id }
                for ((id, pending) in batch) {
                    // Reference identity guards re-requests of identical text and language.
                    if (translationEntries[id] !== pending) continue
                    val row = live[id]
                    if (row == null || row.retracted || row.body != pending.original) {
                        translationEntries.remove(id)
                        continue
                    }
                    val text = result.getOrNull()?.get(id)?.takeIf { it.isNotEmpty() }
                    val failure = (result.exceptionOrNull() as? ChiefTranslationException)?.failure
                    val phase = when {
                        text != null -> ChiefTranslationPhase.TRANSLATED
                        failure == ChiefTranslationFailure.NotDownloaded -> ChiefTranslationPhase.NOT_DOWNLOADED
                        else -> ChiefTranslationPhase.FAILED
                    }
                    translationEntries[id] = pending.copy(phase = phase, translated = text)
                }
            }
        }
    }
}
