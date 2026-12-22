package dev.cmux.android

import android.content.Context
import android.os.Build
import android.os.CancellationSignal
import android.view.translation.TranslationCapability
import android.view.translation.TranslationContext
import android.view.translation.TranslationManager
import android.view.translation.TranslationRequest
import android.view.translation.TranslationRequestValue
import android.view.translation.TranslationResponse
import android.view.translation.TranslationResponseValue
import android.view.translation.TranslationSpec
import android.view.translation.Translator
import androidx.annotation.RequiresApi
import java.util.Locale
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.suspendCancellableCoroutine

/** API 31+ framework adapter. It never downloads or sends text over a network. */
@RequiresApi(Build.VERSION_CODES.S)
internal class AndroidOnDeviceChiefTranslator(context: Context) {
    private val manager = context.getSystemService(TranslationManager::class.java)
    @Volatile private var capabilitySnapshot: Set<TranslationCapability> = emptySet()
    @Volatile var capabilitiesReady: Boolean = false
        private set

    fun settingsIntent() = manager?.getOnDeviceTranslationSettingsActivityIntent()

    /** Capability discovery is performed once off the Compose/main thread. */
    suspend fun refreshCapabilities() {
        val manager = manager ?: run { capabilitiesReady = true; return }
        val snapshot = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            runCatching {
                manager.getOnDeviceTranslationCapabilities(
                    TranslationSpec.DATA_FORMAT_TEXT,
                    TranslationSpec.DATA_FORMAT_TEXT,
                )
            }.getOrDefault(emptySet())
        }
        capabilitySnapshot = snapshot
        capabilitiesReady = true
    }

    fun availability(sourceTag: String, targetTag: String): ChiefTranslationAvailability {
        if (chiefTranslationLanguageMatches(sourceTag, targetTag)) return ChiefTranslationAvailability.UNSUPPORTED
        val capability = capability(sourceTag, targetTag) ?: return ChiefTranslationAvailability.UNSUPPORTED
        return when (capability.state) {
            TranslationCapability.STATE_ON_DEVICE -> ChiefTranslationAvailability.INSTALLED
            TranslationCapability.STATE_AVAILABLE_TO_DOWNLOAD,
            TranslationCapability.STATE_DOWNLOADING -> ChiefTranslationAvailability.DOWNLOADABLE
            else -> ChiefTranslationAvailability.UNSUPPORTED
        }
    }

    fun supportedLanguages(targetTag: String): List<ChiefTranslationLanguage> {
        val capabilities = capabilitySnapshot
        return capabilities.asSequence().mapNotNull { capability ->
            val source = capability.sourceSpec?.locale?.toLanguageTag() ?: return@mapNotNull null
            val target = capability.targetSpec?.locale?.toLanguageTag() ?: return@mapNotNull null
            if (!chiefTranslationLanguageMatches(target, targetTag)) return@mapNotNull null
            source to capability.state
        }.distinctBy { it.first }
            .filter { it.second != TranslationCapability.STATE_NOT_AVAILABLE }
            .map { (tag, _) -> ChiefTranslationLanguage(tag, chiefTranslationLanguageName(tag)) }
            .sortedBy { it.displayName.lowercase(Locale.getDefault()) }
            .toList()
    }

    /** Refuses downloadable pairs until the person explicitly installs one in Settings. */
    suspend fun translate(texts: Map<String, String>, sourceTag: String, targetTag: String): Result<Map<String, String>> {
        if (texts.isEmpty()) return Result.success(emptyMap())
        val manager = manager ?: return unsupported()
        val pair = capability(sourceTag, targetTag) ?: return unsupported()
        when (pair.state) {
            TranslationCapability.STATE_ON_DEVICE -> Unit
            TranslationCapability.STATE_AVAILABLE_TO_DOWNLOAD,
            TranslationCapability.STATE_DOWNLOADING ->
                return Result.failure(ChiefTranslationException(ChiefTranslationFailure.NotDownloaded))
            else -> return unsupported()
        }
        val sourceSpec = pair.sourceSpec ?: return unsupported()
        val targetSpec = pair.targetSpec ?: return unsupported()
        // Use the provider's exact installed specs, including script/region.
        val translator = awaitTranslator(manager, TranslationContext.Builder(sourceSpec, targetSpec).build())
            .getOrElse { return Result.failure(it) }
        return try {
            awaitBatch(translator, texts)
        } finally {
            translator.close()
        }
    }

    private fun unsupported(): Result<Map<String, String>> =
        Result.failure(ChiefTranslationException(ChiefTranslationFailure.Unsupported))

    private fun capability(sourceTag: String, targetTag: String): TranslationCapability? {
        val manager = manager ?: return null
        val source = spec(sourceTag).locale.toLanguageTag()
        val target = spec(targetTag).locale.toLanguageTag()
        return capabilitySnapshot.asSequence()
            .filter { it.sourceSpec?.dataFormat == TranslationSpec.DATA_FORMAT_TEXT && it.targetSpec?.dataFormat == TranslationSpec.DATA_FORMAT_TEXT }
            .filter { it.sourceSpec?.locale != null && it.targetSpec?.locale != null }
            .filter {
                val availableSource = it.sourceSpec!!.locale.toLanguageTag()
                val availableTarget = it.targetSpec!!.locale.toLanguageTag()
                chiefTranslationLanguageMatches(availableSource, source) &&
                    chiefTranslationLanguageMatches(availableTarget, target)
            }
            .minWithOrNull(compareBy<TranslationCapability>(
                { if (it.sourceSpec!!.locale.toLanguageTag() == source && it.targetSpec!!.locale.toLanguageTag() == target) 0 else 1 },
                { if (it.state == TranslationCapability.STATE_ON_DEVICE) 0 else if (it.state == TranslationCapability.STATE_AVAILABLE_TO_DOWNLOAD || it.state == TranslationCapability.STATE_DOWNLOADING) 1 else 2 },
            ))
    }

    private fun spec(tag: String) = TranslationSpec(
        android.icu.util.ULocale.forLanguageTag(Locale.forLanguageTag(tag).toLanguageTag()),
        TranslationSpec.DATA_FORMAT_TEXT,
    )

    private suspend fun awaitTranslator(manager: TranslationManager, context: TranslationContext): Result<TranslatorLease> =
        suspendCancellableCoroutine { continuation ->
            val completed = AtomicBoolean(false)
            try {
                manager.createOnDeviceTranslator(context, executor) { translator ->
                    if (translator == null) {
                        if (completed.compareAndSet(false, true)) {
                            continuation.resume(Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed))) { _, _, _ -> }
                        }
                    } else if (completed.compareAndSet(false, true)) {
                        val lease = TranslatorLease(translator)
                        continuation.resume(Result.success(lease)) { _, result, _ -> result.getOrNull()?.close() }
                    } else {
                        translator.destroy()
                    }
                }
            } catch (error: Throwable) {
                if (completed.compareAndSet(false, true)) {
                    continuation.resume(Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed, error))) { _, _, _ -> }
                }
            }
            continuation.invokeOnCancellation { completed.set(true) }
        }

    private suspend fun awaitBatch(translator: TranslatorLease, texts: Map<String, String>): Result<Map<String, String>> =
        suspendCancellableCoroutine { continuation ->
            val ordered = texts.entries.toList()
            val request = TranslationRequest.Builder()
                .setFlags(TranslationRequest.FLAG_TRANSLATION_RESULT)
                .setTranslationRequestValues(ordered.map { TranslationRequestValue.forText(it.value) })
                .build()
            val cancellation = CancellationSignal()
            val completed = AtomicBoolean(false)
            continuation.invokeOnCancellation { cancellation.cancel() }
            try {
                translator.value.translate(request, cancellation, executor) { response ->
                    if (!response.isFinalResponse || !completed.compareAndSet(false, true)) return@translate
                    if (response.translationStatus != TranslationResponse.TRANSLATION_STATUS_SUCCESS) {
                        continuation.resume(Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed))) { _, _, _ -> }
                        return@translate
                    }
                    val values = response.translationResponseValues
                    val result = buildMap {
                        ordered.forEachIndexed { index, item ->
                            val value = values.get(index)
                            if (value?.statusCode == TranslationResponseValue.STATUS_SUCCESS) {
                                value.text?.toString()?.takeIf(String::isNotEmpty)?.let { put(item.key, it) }
                            }
                        }
                    }
                    if (result.size == ordered.size) continuation.resume(Result.success(result)) { _, _, _ -> }
                    else continuation.resume(Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed))) { _, _, _ -> }
                }
            } catch (error: Throwable) {
                if (completed.compareAndSet(false, true)) {
                    continuation.resume(Result.failure(ChiefTranslationException(ChiefTranslationFailure.Failed, error))) { _, _, _ -> }
                }
            }
        }

    private companion object {
        // One bounded process-wide executor avoids a thread per message or route.
        val executor: Executor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "cmux-translation").apply { isDaemon = true }
        }
    }
}

/** Owns one framework Translator and makes cancellation/resource races idempotent. */
private class TranslatorLease(val value: Translator) {
    private val closed = AtomicBoolean(false)
    fun close() {
        if (closed.compareAndSet(false, true)) runCatching { value.destroy() }
    }
}

internal class ChiefTranslationException(
    val failure: ChiefTranslationFailure,
    cause: Throwable? = null,
) : Exception(failure.toString(), cause)
