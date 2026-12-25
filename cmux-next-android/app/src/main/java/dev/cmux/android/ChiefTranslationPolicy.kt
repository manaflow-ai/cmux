package dev.cmux.android

internal enum class ChiefTranslationAvailability { INSTALLED, DOWNLOADABLE, UNSUPPORTED }
internal enum class ChiefTranslationPhase { TRANSLATING, TRANSLATED, NOT_DOWNLOADED, FAILED }

internal data class ChiefTranslationEntry(
    val original: String,
    val sourceTag: String,
    val phase: ChiefTranslationPhase,
    val translated: String? = null,
    val showsOriginal: Boolean = false,
    val automatic: Boolean = false,
)

internal data class ChiefTranslationLanguage(val tag: String, val displayName: String)

internal sealed interface ChiefTranslationFailure {
    data object Unsupported : ChiefTranslationFailure
    data object NotDownloaded : ChiefTranslationFailure
    data object UnidentifiedLanguage : ChiefTranslationFailure
    data object Failed : ChiefTranslationFailure
}

internal fun chiefTranslationLanguageMatches(sourceTag: String, targetTag: String): Boolean {
    val source = java.util.Locale.forLanguageTag(sourceTag)
    val target = java.util.Locale.forLanguageTag(targetTag)
    if (source.language.isBlank() || target.language.isBlank()) return false
    if (source.language != target.language) return false
    return source.script.isBlank() || target.script.isBlank() || source.script == target.script
}

internal fun chiefTranslationLanguageName(tag: String): String {
    val locale = java.util.Locale.forLanguageTag(tag)
    val name = locale.getDisplayLanguage(java.util.Locale.getDefault())
    return name.takeIf { it.isNotBlank() && !it.equals(locale.language, ignoreCase = true) } ?: tag
}

internal fun chiefTranslationCaption(entry: ChiefTranslationEntry?): String? = when (entry?.phase) {
    null -> null
    ChiefTranslationPhase.TRANSLATING -> "Translating"
    ChiefTranslationPhase.TRANSLATED -> if (entry.showsOriginal) "View Translation" else "Show Original"
    ChiefTranslationPhase.NOT_DOWNLOADED -> "Language not downloaded"
    ChiefTranslationPhase.FAILED -> "Translation is not supported on this device"
}

internal fun chiefTranslationIndicatorText(
    availability: ChiefTranslationAvailability,
    sourceTag: String,
): String = when (availability) {
    ChiefTranslationAvailability.INSTALLED -> "Translating ${chiefTranslationLanguageName(sourceTag)}"
    ChiefTranslationAvailability.DOWNLOADABLE ->
        "Translation will begin when ${chiefTranslationLanguageName(sourceTag)} is downloaded"
    ChiefTranslationAvailability.UNSUPPORTED ->
        "${chiefTranslationLanguageName(sourceTag)} translation is not supported on this device"
}

internal fun chiefTranslationCanStart(availability: ChiefTranslationAvailability): Boolean =
    availability == ChiefTranslationAvailability.INSTALLED

// Keep framework IPC small even when a long conversation is restored at once.
internal const val CHIEF_TRANSLATION_MAX_CHARS = 16_384

internal fun chiefTranslationBatch(entries: Map<String, ChiefTranslationEntry>): Map<String, ChiefTranslationEntry> =
    buildMap {
        var chars = 0
        var language: String? = null
        for ((id, entry) in entries) {
            if (entry.phase != ChiefTranslationPhase.TRANSLATING) continue
            if (language == null) language = entry.sourceTag
            if (entry.sourceTag != language) continue
            if (size == 16 || chars + entry.original.length > CHIEF_TRANSLATION_MAX_CHARS) break
            chars += entry.original.length
            put(id, entry)
        }
    }

private val chiefLanguageTag = Regex("[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8}){0,4}")
internal fun validChiefLanguage(tag: String) = chiefLanguageTag.matches(tag) && tag != "und"
private val chiefTranslationScope = Regex("chief\\.translate(?:\\.[a-zA-Z0-9_-]{1,128}){3}\\.[A-Za-z0-9-]{2,40}")
internal fun validChiefTranslationKey(key: String) = chiefTranslationScope.matches(key) && validChiefLanguage(key.substringAfterLast('.'))

internal fun chiefTranslationKey(demo: Boolean, team: String?, mac: String?, conversation: String?, target: String): String? {
    if (demo || team == null || mac == null || conversation == null) return null
    return "chief.translate.$team.$mac.$conversation.$target".takeIf(::validChiefTranslationKey)
}
