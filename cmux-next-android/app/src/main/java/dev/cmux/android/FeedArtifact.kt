package dev.cmux.android

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import java.net.URI

internal enum class FeedArtifactKind {
    Directory, Image, Video, Html, Markdown, Code, Text, Pdf, Binary, Link, Audio, Document
}

internal enum class FeedArtifactFilter {
    All, Files, Folders, Images, Videos, Documents, Code, Links;

    fun accepts(kind: FeedArtifactKind) = when (this) {
        All -> true
        Files -> kind != FeedArtifactKind.Directory && kind != FeedArtifactKind.Link
        Folders -> kind == FeedArtifactKind.Directory
        Images -> kind == FeedArtifactKind.Image
        Videos -> kind == FeedArtifactKind.Video || kind == FeedArtifactKind.Audio
        Documents -> when (kind) {
            FeedArtifactKind.Html, FeedArtifactKind.Markdown, FeedArtifactKind.Text,
            FeedArtifactKind.Pdf, FeedArtifactKind.Document -> true
            else -> false
        }
        Code -> kind == FeedArtifactKind.Code
        Links -> kind == FeedArtifactKind.Link
    }
}

/** The host owns the artifact browser chrome for each originating surface. */
internal enum class FeedArtifactSurface { Feed, Terminal, Agent, Attachments }

internal data class FeedArtifactSurfacePlan(
    val title: String,
    val showGrid: Boolean,
    val showPicker: Boolean,
    val filters: List<FeedArtifactFilter>,
    val emptyDescription: String,
)

internal fun feedArtifactSurfacePlan(
    surface: FeedArtifactSurface,
    directory: Boolean = false,
): FeedArtifactSurfacePlan {
    val title = when {
        directory -> "Folder"
        surface == FeedArtifactSurface.Agent -> "Files and Artifacts"
        surface == FeedArtifactSurface.Attachments -> "Attachments"
        else -> "Files and Links"
    }
    val filters = when (surface) {
        FeedArtifactSurface.Terminal -> listOf(
            FeedArtifactFilter.All, FeedArtifactFilter.Files, FeedArtifactFilter.Folders,
            FeedArtifactFilter.Images, FeedArtifactFilter.Videos, FeedArtifactFilter.Code,
            FeedArtifactFilter.Links,
        )
        FeedArtifactSurface.Attachments -> listOf(FeedArtifactFilter.All, FeedArtifactFilter.Files)
        else -> FeedArtifactFilter.entries.toList()
    }
    return FeedArtifactSurfacePlan(
        title = title,
        showGrid = surface != FeedArtifactSurface.Terminal,
        showPicker = surface == FeedArtifactSurface.Feed || surface == FeedArtifactSurface.Attachments,
        filters = filters,
        emptyDescription = when (surface) {
            FeedArtifactSurface.Terminal -> "Files, folders and links that appear in the terminal show up here."
            FeedArtifactSurface.Agent -> "Files, folders, images and links the agent reads, edits, runs or mentions show up here."
            FeedArtifactSurface.Attachments -> "Add files to prepare an attachment."
            FeedArtifactSurface.Feed -> "Files and links from this session appear here."
        },
    )
}

internal data class FeedArtifact(
    val reference: String,
    val kind: FeedArtifactKind,
    val detail: String? = null,
    val uri: Uri? = null,
    val text: String? = null,
    val mime: String? = null,
    val size: Long? = null,
    val pathOnMac: String? = null,
    val macId: String? = null,
    val line: Int? = null,
) {
    val location: String get() = line?.let { "$reference:$it" } ?: reference
    val name: String get() = if (kind == FeedArtifactKind.Link) {
        runCatching { URI(reference).host }.getOrNull() ?: reference
    } else reference.trimEnd('/').substringAfterLast('/').ifBlank { "Attachment" }
}

private val bySuffix = buildMap<String, FeedArtifactKind> {
    fun register(kind: FeedArtifactKind, extensions: String) {
        extensions.split(" ").forEach { put(it, kind) }
    }
    register(FeedArtifactKind.Image, "png jpg jpeg webp heic heif gif bmp tif tiff ico avif")
    register(FeedArtifactKind.Video, "mov mp4 m4v webm 3gp")
    register(FeedArtifactKind.Audio, "wav mp3 m4a aac aif aiff caf flac opus")
    register(FeedArtifactKind.Document, "doc docx xls xlsx ppt pptx pages numbers keynote rtf rtfd usdz epub")
    register(FeedArtifactKind.Html, "htm html svg")
    register(FeedArtifactKind.Markdown, "md markdown")
    register(FeedArtifactKind.Pdf, "pdf")
    register(FeedArtifactKind.Text, "txt log lock csv tsv patch diff")
    register(FeedArtifactKind.Code, "swift rs zig c h m go py js ts tsx jsx sh toml json yml yaml css sql rb java kt kts cpp hpp mm php lua scala dart ex exs hs vue svelte scss less xml plist ini conf cfg gradle zsh bash fish mjs cjs proto graphql tf nix")
}

internal fun feedArtifactKind(name: String, mime: String? = null): FeedArtifactKind =
    bySuffix[name.substringAfterLast('.', "").lowercase()] ?: when {
        mime?.startsWith("image/") == true -> FeedArtifactKind.Image
        mime?.startsWith("video/") == true -> FeedArtifactKind.Video
        mime?.startsWith("audio/") == true -> FeedArtifactKind.Audio
        mime == "application/pdf" -> FeedArtifactKind.Pdf
        mime?.startsWith("text/") == true -> FeedArtifactKind.Text
        else -> FeedArtifactKind.Binary
    }

// Display names supplied by a content provider are labels, never local filesystem paths.
internal fun safeFeedArtifactName(name: String): String = name.substringAfterLast('/').substringAfterLast('\\')
    .filterNot { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
    .trim().takeLast(120).takeUnless { it.isBlank() || it == "." || it == ".." } ?: "Attachment"

internal fun ContentResolver.feedArtifact(uri: Uri): FeedArtifact {
    require(uri.scheme == ContentResolver.SCHEME_CONTENT)
    val mime = getType(uri)
    var name: String? = null
    var size: Long? = null
    query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
        if (it.moveToFirst()) {
            val label = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val bytes = it.getColumnIndex(OpenableColumns.SIZE)
            if (label >= 0) name = it.getString(label)
            if (bytes >= 0 && !it.isNull(bytes)) size = it.getLong(bytes).takeIf { length -> length >= 0 }
        }
    }
    val clean = safeFeedArtifactName(name ?: uri.lastPathSegment.orEmpty())
    return FeedArtifact(clean, feedArtifactKind(clean, mime), "Attached", uri, mime = mime, size = size)
}

// The Mac's aliases identify the same file. Preserve the first spelling for display and copy.
private fun canonicalReference(path: String) =
    if (path.startsWith("/private/tmp/") || path.startsWith("/private/var/") || path.startsWith("/private/etc/"))
        path.removePrefix("/private") else path

private val plainTextNames = setOf("Makefile", "Dockerfile", "LICENSE")

private fun terminalArtifactKind(path: String): FeedArtifactKind? {
    val trimmed = path.trimEnd('/')
    val name = trimmed.substringAfterLast('/')
    if (!trimmed.any(Char::isLetter)) return null
    if (name in plainTextNames) return FeedArtifactKind.Text
    if (name.lastIndexOf('.') > 0) return bySuffix[name.substringAfterLast('.').lowercase()]
    val parts = trimmed.split('/').filter(String::isNotEmpty)
    if (parts.size < 2 && !path.endsWith('/')) return null
    if (parts.any { !it.any(Char::isLetter) }) return null
    if (path.endsWith('/')) return FeedArtifactKind.Directory
    if ('.' in name) return null
    return if ("/bin/" in trimmed || "/release/" in trimmed || "/debug/" in trimmed)
        FeedArtifactKind.Binary else FeedArtifactKind.Directory
}

private val listing = Regex("""^d[drwxsStT@+-]{9}.*\s([^\s/]+)\s*$""")
private val token = Regex("""https?://[^\s'"<>()\[\]\x60]+|(?<![\w/.~-])((?:~/|/|\.\.?/)?[\w@+.-]++(?:/[\w@+.-]++)*+/?)(?::(\d+)(?::\d+)?)?""")
private val artifactControlSequences = Regex("""\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])""")

/** A path in output is a reference. Only an explicit preview opens the Mac's file service. */
internal fun feedArtifactReferences(text: String, cwd: String?, macId: String): List<FeedArtifact> {
    val result = linkedMapOf<String, FeedArtifact>()
    val lines = artifactControlSequences.replace(text.takeLast(1 shl 20), "").lineSequence()
    fun add(item: FeedArtifact) {
        result.putIfAbsent(canonicalReference(item.reference), item)
        if (result.size > 1000) repeat(result.size - 875) { result.remove(result.keys.first()) }
    }
    for (raw in lines) {
        val line = raw.take(4096)
        val folder = listing.matchEntire(line)?.groupValues?.get(1)
        if (folder != null && folder != "." && folder != "..") {
            add(FeedArtifact("$folder/", FeedArtifactKind.Directory, macId = macId))
            continue
        }
        for (match in token.findAll(line)) {
            val path = match.groups[1]?.value?.trimEnd('.', ',')
            if (path == null) {
                val url = match.value.trimEnd('.', ',', ';', ':')
                if (artifactPreviewUrl(url) == null) continue
                add(FeedArtifact(url, FeedArtifactKind.Link, macId = macId))
            } else {
                val kind = terminalArtifactKind(path) ?: continue
                val number = match.groups[2]?.value?.toIntOrNull()?.takeIf { it > 0 }
                val full = when {
                    path.startsWith('~') -> null
                    path.startsWith('/') -> path
                    cwd?.startsWith('/') == true -> cwd.trimEnd('/') + "/" + path.removePrefix("./")
                    else -> null
                }
                add(FeedArtifact(path, kind, pathOnMac = full, macId = macId, line = number))
            }
        }
    }
    return result.values.toList().asReversed()
}

internal val feedArtifactSamples = listOf(
    FeedArtifact("cmux-next-ios/verify/transport-report.html", FeedArtifactKind.Html, "Edited · +29 −0",
        text = feedTransportReport),
    FeedArtifact("docs/", FeedArtifactKind.Directory),
    FeedArtifact("README.md", FeedArtifactKind.Markdown, "Read", text = """
        # cmux-next

        The terminal multiplexer for agents, on your Mac and your phone.

        ## Quick start

        - Pair your phone with your Mac
        - Open **Workspaces** and pick a terminal
    """.trimIndent()),
    FeedArtifact("src/link/mux.rs", FeedArtifactKind.Code, "Edited", text = """
        use crate::frame::Frame;

        pub fn encode(frame: &Frame) -> Vec<u8> {
            let mut out = Vec::with_capacity(9 + frame.payload.len());
            out.extend_from_slice(&(5 + frame.payload.len() as u32).to_be_bytes());
            out.extend_from_slice(&frame.channel.to_be_bytes());
            out.push(frame.kind as u8);
            out.extend_from_slice(&frame.payload);
            out
        }
    """.trimIndent()),
    FeedArtifact("https://cmux.com", FeedArtifactKind.Link, "Linked in the answer"),
    // Stable Feed fixtures at the end preserve the original preview indices.
    FeedArtifact("index.html", FeedArtifactKind.Html, "Generated", text = "<!doctype html><html><body><h1>cmux-next</h1></body></html>"),
    FeedArtifact("transport-report.pdf", FeedArtifactKind.Pdf, "Generated"),
)

/** Exact terminal references emitted by the iOS and Android parity demos. */
internal val feedArtifactTerminalSamples = listOf(
    FeedArtifact("index.html", FeedArtifactKind.Html, text = "<!doctype html><html><body><h1>cmux-mobile-host build</h1></body></html>"),
    FeedArtifact("README.md", FeedArtifactKind.Markdown, text = "# cmux-next\n\nThe terminal multiplexer for agents, on your Mac and your phone."),
    FeedArtifact("screenshots/terminal.png", FeedArtifactKind.Image, "Captured"),
    FeedArtifact("src/link/mux.rs", FeedArtifactKind.Code, "Edited", text = "use crate::frame::Frame;\n\npub fn encode(frame: &Frame) -> Vec<u8> { frame.payload.clone() }"),
    FeedArtifact("recordings/demo.mp4", FeedArtifactKind.Video, "Recorded"),
)

internal val feedArtifactAgentSamples = feedArtifactSamples

internal val feedArtifactDocs = listOf(
    FeedArtifact("docs/architecture.md", FeedArtifactKind.Markdown, text = """
        # Architecture

        The phone and the Mac share one **link**. Channels carry the daemon socket, chats and files.
    """.trimIndent()),
    FeedArtifact("docs/protocol.md", FeedArtifactKind.Markdown, text = """
        # Protocol

        1. The phone opens odd channel IDs, the Mac even.
        2. Frames carry a length, a channel, a type and a payload.
        3. Ping and pong keep the link warm.
    """.trimIndent()),
)
