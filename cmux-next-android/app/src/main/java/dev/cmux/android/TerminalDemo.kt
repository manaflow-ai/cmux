package dev.cmux.android

import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.cos
import kotlin.math.sin

private const val CSI = "\u001b["
private const val HOME = "/Users/demo"
private const val REPO = "$HOME/cmux-next"
private const val CLEAR = "${CSI}H${CSI}2J"
private const val LEAVE = "${CSI}?1049l"
private const val ENTER = "${CSI}?1049h$CLEAR"
private const val CRLF = "\r\n"
private const val LOG_COMMAND = "git log --oneline --graph -n 18"
private const val BUILD_COMMAND = "cargo build --release -p cmux-mobile-host"
private fun color(code: String, text: String) = "$CSI${code}m$text${CSI}0m"
private fun StringBuilder.line(value: String) = append(value).append(CRLF)

/**
 * The demo tab's in-memory counterpart of iOS MockTerminalSession. Only emits VT bytes
 * for the normal renderer. No command ever reaches a system shell or the filesystem.
 */
internal class TerminalDemo(private val nowMillis: () -> Long = { System.nanoTime() / 1_000_000 }) {
    private enum class Program { SHELL, HTOP, VIM, AGENT }
    private var program = Program.SHELL
    private var cols = 50
    private var rows = 40
    private var cwd = REPO
    private var previous = REPO
    private val history = mutableListOf<String>()
    private var index = 0
    private var draft = ""
    private val buffer = StringBuilder()
    private var cursor = 0
    private data class IntroStep(val after: Long, val bytes: String, val command: String? = null, val typed: Int = 0)
    private val introQueue = ArrayDeque<IntroStep>()
    private var lastIntro: IntroStep? = null
    val playingIntro get() = introQueue.isNotEmpty()
    private var escape = ""
    private var lastCR = false
    private var vim: DemoVim? = null
    private var editorDirty = false
    private var frame = 0
    private var nextFrame = 0L
    private var streamRow = 0
    private var streamEnd = 0
    private var agentStreaming = false

    private fun location() = if (cwd == HOME || cwd.startsWith("$HOME/")) "~" + cwd.removePrefix(HOME) else cwd
    private fun inRepo() = cwd == REPO || cwd.startsWith("$REPO/")

    private fun StringBuilder.prompt() {
        append(CRLF).append(color("36", location()))
        if (inRepo()) append(" on ").append(color("35", "\ue0a0 main")).append(' ').append(color("2", "[!2 ?1]"))
        append(CRLF).append(color("32", "❯")).append(' ')
    }

    fun intro(scene: String): ByteArray = buildString {
        line("Last login: Mon Oct 12 09:41:07 on ttys004")
        prompt()
        if (scene == "terminal" || scene.startsWith("terminal-theme-")) {
            stageIntro()
            return@buildString
        }
        line("ls -la")
        listDirectory(null, true)
        prompt()
        val command = when (scene.substringBefore(':')) {
            "terminal-alt", "terminal-htop" -> "htop"
            "terminal-vim" -> "vim README.md"
            "terminal-claude" -> "claude"
            "terminal-claude-stream" -> "claude --stream"
            "terminal-links" -> "links"
            "terminal-long", "terminal-scrollback" -> BUILD_COMMAND
            "terminal-streaming" -> "stream 3000 16"
            else -> null
        }
        if (command != null) {
            line(command)
            execute(command)
        }
    }.toByteArray()

    // Match MockTerminalSession's three commands, 500 ms pauses, typing and output
    // batches. Use the midpoint of its 25–70 ms key interval for repeatable demos.
    private fun stageIntro() {
        var due = nowMillis()
        for (command in listOf("ls -la", LOG_COMMAND, BUILD_COMMAND)) {
            due += 500
            for ((index, character) in command.withIndex()) {
                introQueue.addLast(IntroStep(due, character.toString(), command, index + 1))
                due += 48
            }
            due += 250
            introQueue.addLast(IntroStep(due, CRLF))
            val output = buildString { execute(command, staging = true) }.removeSuffix(CRLF).split(CRLF)
            val build = command == BUILD_COMMAND
            for (batch in output.chunked(if (build) 3 else 1)) {
                introQueue.addLast(IntroStep(due, batch.joinToString(CRLF, postfix = CRLF)))
                due += if (build) 4 else 12
            }
            introQueue.addLast(IntroStep(due, buildString { prompt() }))
        }
    }

    fun resize(cols: Int, rows: Int): ByteArray {
        if (cols <= 0 || rows <= 0 || (cols == this.cols && rows == this.rows)) return byteArrayOf()
        this.cols = cols.coerceAtMost(1024)
        this.rows = rows.coerceAtMost(512)
        return draw().toByteArray()
    }

    fun tick(): ByteArray {
        if (playingIntro) return buildString {
            val now = nowMillis()
            // A slow paint can span several output batches. Submit a single PTY
            // write for all due bytes, bounded by the fixed intro transcript.
            while (playingIntro && introQueue.first().after <= now) {
                val step = introQueue.removeFirst()
                lastIntro = step
                append(step.bytes)
            }
            if (!playingIntro) lastIntro = null
        }.toByteArray()
        if (streamRow < streamEnd) return buildString {
            repeat(minOf(6, streamEnd - streamRow)) {
                val n = ++streamRow
                line("#${n.toString().padStart(7, '0')} " + color("3${1 + n % 6}", "streamed row") + " " + "x".repeat(n % 30))
            }
            if (streamRow == streamEnd) prompt()
        }.toByteArray()
        if (program != Program.HTOP && !(program == Program.AGENT && agentStreaming)) return byteArrayOf()
        val now = nowMillis()
        if (now < nextFrame) return byteArrayOf()
        frame++
        nextFrame = now + if (program == Program.HTOP) 900 else 120
        return draw().toByteArray()
    }

    fun input(data: ByteArray): ByteArray = buildString {
        val chars = data.decodeToString()
        var i = 0
        while (i < chars.length) {
            val code = chars.codePointAt(i)
            i += Character.charCount(code)
            val key = String(Character.toChars(code))
            if (lastCR && key == "\n") {
                lastCR = false
                continue
            }
            lastCR = key == "\r"
            if (escape.isNotEmpty()) {
                escape += key
                if (escape.length > 48) escape = ""
                if (escape.length > 2 && code in 64..126) {
                    handle(escape)
                    escape = ""
                }
                continue
            }
            if (code == 27 && i < chars.length && chars[i] in "[O") {
                escape = key
                continue
            }
            handle(key)
        }
        // A single paste may contain thousands of edits. Paint its final frame once.
        if (editorDirty && program == Program.VIM) append(draw())
        editorDirty = false
    }.toByteArray()

    private fun StringBuilder.handle(key: String) {
        val action = when (key) {
            "\r", "\n" -> "enter"
            "\b", "\u007f" -> "backspace"
            "\u001b[A", "\u001bOA" -> "up"
            "\u001b[B", "\u001bOB" -> "down"
            "\u001b[C", "\u001bOC" -> "right"
            "\u001b[D", "\u001bOD" -> "left"
            "\u001b[3~" -> "delete"
            "\u001b[H", "\u0001" -> "home"
            "\u001b[F", "\u0005" -> "end"
            "\u001b[21~" -> "F10"
            "\u001b" -> "escape"
            "\u0003" -> "interrupt"
            "\u0004" -> "end-input"
            "\u000c" -> "clear"
            else -> if (key.first().isISOControl()) return else key
        }
        if (program != Program.SHELL) {
            val quit = when (program) {
                Program.VIM -> vim?.edit(action) == true
                Program.HTOP -> action in listOf("q", "interrupt", "F10")
                Program.AGENT -> action == "interrupt" || action == "escape"
                else -> false
            }
            if (quit) {
                if (program == Program.HTOP) append("${CSI}?1000l${CSI}?1006l")
                program = Program.SHELL
                vim = null
                append(LEAVE)
                prompt()
            } else if (program == Program.VIM) editorDirty = true
            return
        }
        if (streamRow < streamEnd && action != "interrupt") return
        if (playingIntro) {
            val step = lastIntro
            introQueue.clear()
            lastIntro = null
            // Return accepts the command being typed. User input takes priority
            // over demo playback, even when a composer submission arrives mid-run.
            if (step?.command != null && action == "enter") {
                line(step.command.drop(step.typed))
                execute(step.command)
                return
            }
            if (step != null && action != "interrupt") {
                append("^C")
                prompt()
            }
        }
        when (action) {
            "enter" -> {
                val command = buffer.toString().trim()
                resetLine()
                append(CRLF)
                execute(command)
            }
            "interrupt" -> {
                streamEnd = 0
                resetLine()
                append("^C")
                prompt()
            }
            "clear" -> {
                append(CLEAR).append(color("32", "❯")).append(" ").append(buffer)
                tailCursor()
            }
            "end-input" -> if (buffer.isEmpty()) {
                append(CRLF).append(color("2", "exit is disabled in this session"))
                prompt()
            }
            "up", "down" -> {
                if (index == history.size) draft = buffer.toString()
                index = (index + if (action == "up") -1 else 1).coerceIn(0, history.size)
                append("\r${CSI}2K").append(color("32", "❯")).append(' ')
                buffer.clear().append(history.getOrNull(index) ?: draft)
                cursor = buffer.length
                append(buffer)
            }
            "left", "home" -> if (cursor > 0) {
                val previous = if (action == "home") 0 else buffer.offsetByCodePoints(cursor, -1)
                append("${CSI}${buffer.codePointCount(previous, cursor)}D")
                cursor = previous
            }
            "right", "end" -> if (cursor < buffer.length) {
                val next = if (action == "end") buffer.length else buffer.offsetByCodePoints(cursor, 1)
                append("${CSI}${buffer.codePointCount(cursor, next)}C")
                cursor = next
            }
            "backspace", "delete" -> {
                if (action == "backspace") {
                    if (cursor == 0) return
                    cursor = buffer.offsetByCodePoints(cursor, -1)
                    append('\b')
                }
                if (cursor == buffer.length) return
                buffer.delete(cursor, buffer.offsetByCodePoints(cursor, 1))
                append("${CSI}K").append(buffer, cursor, buffer.length)
                tailCursor()
            }
            "F10", "escape" -> Unit
            else -> if (buffer.length < 8192) {
                buffer.insert(cursor, key)
                append(buffer, cursor, buffer.length)
                cursor += key.length
                tailCursor()
            }
        }
    }

    private fun resetLine() {
        buffer.clear()
        cursor = 0
        index = history.size
        draft = ""
    }

    private fun StringBuilder.tailCursor() {
        val tail = buffer.codePointCount(cursor, buffer.length)
        if (tail > 0) append("${CSI}${tail}D")
    }

    private fun StringBuilder.execute(command: String, staging: Boolean = false) {
        if (!staging && command.isNotBlank()) {
            if (history.size == 100) history.removeAt(0)
            history.add(command)
            index = history.size
        }
        val tokens = command.split(' ').filter(String::isNotEmpty)
        val args = tokens.drop(1)
        val first = args.firstOrNull()
        when (val name = tokens.firstOrNull()) {
            null -> Unit
            "pwd" -> line(cwd)
            "whoami" -> line("demo")
            "hostname" -> line("MacBook-Pro.local")
            "date" -> {
                val now = if ("-u" in args) ZonedDateTime.now(java.time.ZoneId.of("UTC")) else ZonedDateTime.now()
                line(now.format(DateTimeFormatter.ofPattern("EEE MMM ppd HH:mm:ss z yyyy", Locale.US)))
            }
            "uname" -> line(uname(args))
            "echo" -> line(args.joinToString(" ").replace("\$HOME", HOME).replace("\$USER", "demo")
                .replace("\$PWD", cwd).replace("\$SHELL", "/bin/zsh"))
            "ls" -> listDirectory(args.firstOrNull { !it.startsWith('-') }, args.any { it.startsWith('-') && 'l' in it })
            "cd" -> {
                val dir = if (first == "-") previous else resolve(first ?: "~")
                when {
                    !isDir(dir) -> line("cd: " + if (exists(dir)) "not a directory: $first" else "no such file or directory: $first")
                    else -> {
                        if (dir != cwd || first == "-") previous = cwd
                        cwd = dir
                        if (first == "-") line(location())
                    }
                }
            }
            "cat" -> line(fileText(first.orEmpty()) ?: "cat: ${first.orEmpty()}: No such file or directory")
            "git" -> git(args)
            "clear" -> append(CLEAR)
            "help" -> line("mock shell commands:\r\n  ls [-la]   cd <dir>   pwd   cat <file>\r\n  git status | log | branch | diff [--stat]\r\n  whoami   hostname   uname [-a]   date\r\n  cargo build   htop   vim <file>\r\n  echo <text>   clear")
            "links" -> links()
            "cargo", "make", "build" -> buildLog()
            "stream" -> {
                streamRow = 0
                streamEnd = (first?.toIntOrNull() ?: 3000).coerceIn(1, 1_000_000)
                return
            }
            "historywindow", "rowlines" -> {
                val count = (first?.toIntOrNull() ?: if (name == "historywindow") 150 else 200).coerceIn(1, 10_000)
                val older = (args.getOrNull(1)?.toIntOrNull() ?: 2000).coerceIn(1, 10_000)
                for (i in 1..count) line(if (name == "rowlines") "shell row $i" else "history row ${i + older} " + "lorem ".repeat(1 + (i + older) % 7))
            }
            "htop", "top", "vim", "vi", "nvim", "claude" -> {
                append(ENTER)
                frame = 0
                when (name) {
                    "top", "htop" -> {
                        program = Program.HTOP
                        append("${CSI}?1000h${CSI}?1006h")
                        nextFrame = nowMillis() + 900
                    }
                    "claude" -> {
                        program = Program.AGENT
                        agentStreaming = "--stream" in args
                        nextFrame = nowMillis() + 120
                    }
                    else -> {
                        program = Program.VIM
                        vim = DemoVim(first ?: "README.md")
                    }
                }
                append(draw())
                return
            }
            else -> line("zsh: command not found: $name")
        }
        if (!staging) prompt()
    }

    private fun draw() = when (program) {
        Program.SHELL -> ""
        Program.HTOP -> htop(cols, rows, frame)
        Program.VIM -> vim?.render(cols, rows).orEmpty()
        Program.AGENT -> agent(cols, rows, frame)
    }

    private fun resolve(path: String): String {
        val parts = mutableListOf<String>()
        val full = when {
            path == "~" || path.startsWith("~/") -> HOME + path.drop(1)
            path.startsWith("/") -> path
            else -> "$cwd/$path"
        }
        for (part in full.split('/')) when (part) {
            "", "." -> Unit
            ".." -> if (parts.isNotEmpty()) parts.removeAt(parts.lastIndex)
            else -> parts.add(part)
        }
        return "/" + parts.joinToString("/")
    }

    private fun StringBuilder.listDirectory(target: String?, long: Boolean) {
        val path = target?.let(::resolve) ?: cwd
        if (!isDir(path)) {
            line(if (exists(path)) target ?: path else "ls: $target: No such file or directory")
            return
        }
        val entries = folders[path].orEmpty()
        fun label(name: String) = if (name.endsWith('/')) color("1;34", name.dropLast(1)) else name
        if (!long) {
            if (entries.isNotEmpty()) line(entries.joinToString("  ", transform = ::label))
            return
        }
        line("total " + if (path == REPO) 512 else entries.size * 8)
        val repoOwner = color("33", "demo") + " staff"
        val owner = if (path == REPO) repoOwner else color("33", if (path.startsWith(HOME)) "demo  staff" else "root  wheel")
        entries.forEachIndexed { i, name ->
            val folder = name.endsWith('/')
            val mode = if (folder) "drwxr-xr-x" else "-rw-r--r--"
            val size = if (path == REPO) sizes[i] else if (folder) "128B" else "2.4K"
            val date = if (path == REPO) dates[i] else "12 09:30"
            line("$mode  $owner " + color("32", size.padStart(5)) + " " + color("2", "Oct $date") + " " + label(name))
        }
    }

    private fun StringBuilder.links() {
        val label = "3 broken  ⎿ "
        val long = "https://example.com/claude/broke/this/link/at/the/edge?step=3"
        val cut = (cols - label.length).coerceIn(8, long.length - 4)
        line(color("1", "links") + ": select any part of one")
        line("1 plain   https://cmux.com/docs/ios (docs)")
        line("2 wrapped https://github.com/manaflow-ai/cmux/pull/71234/files?diff=split&w=1#diff-terminal-links-selection-open-link-menu")
        line(label + long.take(cut))
        line("  " + long.drop(cut))
        line("4 osc8    \u001b]8;;https://cmux.com/blog/terminal-links\u001b\\${CSI}4mcmux blog: terminal links${CSI}24m\u001b]8;;\u001b\\")
        line("5 local   ➜ Local: localhost:5173/")
        line("6 file    /Users/me/App.swift:12: warn")
        line("7 punct   (see https://cmux.com/blog).")
        line("8 prose   nothing to open here")
        line("9 two     https://a.test and https://b.test")
        line("10 codex  /Users/demo/cmux-next/.build/")
        line("          reports/proof.html")
        line("11 home   ~/reports/proof.html:12:5")
        line("12 near")
        line("          ~/reports/weekly/index.html")
    }

    private fun StringBuilder.git(args: List<String>) {
        if (!inRepo()) {
            line("fatal: not a git repository (or any of the parent directories): .git")
            return
        }
        val swift = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/TerminalScreen.swift"
        val doc = "docs/architecture.md"
        when (val sub = args.firstOrNull()) {
            null -> line("usage: git [--version] [--help] <command> [<args>]")
            "status" -> {
                line("On branch " + color("35", "main"))
                line("Changes not staged for commit:")
                for (file in listOf(swift, doc)) line("  " + color("31", "modified:   $file"))
                line("Untracked files:")
                line("  " + color("31", "screenshots/terminal.png"))
            }
            "branch" -> {
                line("  feat-cmux-next-ios")
                line("* " + color("32", "main"))
            }
            "diff" -> if ("--stat" in args) {
                for (file in listOf(swift, doc)) line(" $file | 3 " + color("32", "++") + color("31", "-"))
                line(" 2 files changed, 4 insertions(+), 2 deletions(-)")
            } else {
                for (file in listOf(swift, doc)) {
                    line(color("1", "diff --git a/$file b/$file"))
                    line(color("1", "--- a/$file"))
                    line(color("1", "+++ b/$file"))
                    if (file == swift) {
                        line(color("36", "@@ -40,3 +40,4 @@") + " struct TerminalScreen: View {")
                        line("     var body: some View {")
                        line(color("31", "-        TerminalView(session: session).padding(4)"))
                        line(color("32", "+        TerminalView(session: session)"))
                        line(color("32", "+            .ignoresSafeArea(.keyboard)"))
                        line("     }")
                    } else {
                        line(color("36", "@@ -12,3 +12,4 @@") + " ## Terminal")
                        line(" The phone mirrors the Mac's terminal.")
                        line(color("31", "-Resizes go to the Mac first."))
                        line(color("32", "+The phone re-wraps lines itself; the Mac"))
                        line(color("32", "+keeps its grid."))
                        line(" Scrollback stays on the Mac.")
                    }
                }
            }
            "pull" -> line("Already up to date.")
            "fetch" -> Unit
            "--version", "version" -> line("git version 2.50.1 (Apple Git-155)")
            "log" -> commits.forEachIndexed { i, log ->
                val ref = when (i) {
                    0 -> "HEAD -> main, origin/main"
                    6 -> "tag: v0.81.0"
                    else -> null
                }
                append(color("31", "*"))
                if (i == 3) append(color("32", "-."))
                append(" ").append(color("33", log.take(7)))
                if (ref != null) append(" ").append(color("33", "(")).append(color("1;36", ref)).append(color("33", ")"))
                line(log.drop(7))
            }
            else -> line("git: '$sub' is not a git command. See 'git --help'.")
        }
    }
}

private val sizes = listOf("4.0K", "212K", "1.9K", "6.1K", "4.0K", "4.0K", "3.2K", "4.0K", "4.0K", "4.0K", "4.0K", "4.0K")
private val dates = listOf(" 9 18:22", "12 09:12", "11 22:40", "10 14:03", "12 09:30", " 8 11:15", "12 08:55",
    "12 09:02", "12 09:01", " 7 16:44", "12 09:28", "12 09:35")

private val folders = mapOf(
    "/" to "Applications/ Library/ System/ Users/ Volumes/ bin/ etc/ opt/ private/ sbin/ tmp/ usr/ var/",
    "/Users" to "Shared/ demo/",
    HOME to "Desktop/ Documents/ Downloads/ Library/ Movies/ Music/ Pictures/ Public/ cmux-next/",
    REPO to ".github/ Cargo.lock Cargo.toml README.md cmux-next-ios/ docs/ index.html recordings/ screenshots/ scripts/ src/ target/",
    "$REPO/.github" to "workflows/",
    "$REPO/cmux-next-ios" to "CmuxMobileKit/ README.md rust/ verify/",
    "$REPO/cmux-next-ios/verify" to "recordings/ screenshots/ transport-report.html transport.md",
    "$REPO/docs" to "architecture.md index.html protocol.md",
    "$REPO/recordings" to "demo.mp4",
    "$REPO/screenshots" to "terminal.png",
    "$REPO/scripts" to "dev-setup.sh release.sh",
    "$REPO/src" to "hostd.rs lib.rs link/ main.rs",
    "$REPO/src/link" to "mux.rs",
    "$REPO/target" to "release/",
).mapValues { it.value.split(' ') }

private fun siblings(path: String) = folders[path.substringBeforeLast('/').ifEmpty { "/" }].orEmpty()
private fun isDir(path: String) = path in folders || path.substringAfterLast('/') + "/" in siblings(path)
private fun exists(path: String) = isDir(path) || path.substringAfterLast('/') in siblings(path)

private fun uname(args: List<String>): String {
    val flags = args.filter { it.startsWith('-') }.joinToString("") { it.drop(1) }
    val version = "Darwin Kernel Version 25.2.0: Tue Nov 18 21:09:56 PST 2025; root:xnu-12377.61.12~1/RELEASE_ARM64_T6041"
    flags.firstOrNull { it !in "amnoprsv" }?.let { return "uname: illegal option -- $it\r\nusage: uname [-amnoprsv]" }
    if ('a' in flags) return "Darwin MacBook-Pro.local 25.2.0 $version arm64"
    return listOfNotNull(
        "Darwin".takeIf { flags.isEmpty() || 's' in flags || 'o' in flags },
        "MacBook-Pro.local".takeIf { 'n' in flags }, "25.2.0".takeIf { 'r' in flags },
        version.takeIf { 'v' in flags }, "arm64".takeIf { 'm' in flags }, "arm".takeIf { 'p' in flags },
    ).joinToString(" ")
}

private fun StringBuilder.buildLog() {
    line(color("1;32", "    Updating") + " crates.io index")
    var n = 1
    var index = 0
    while (n < 360) {
        val verb = if (index < crates.size) "   Compiling" else "    Checking"
        line(color("1;32", verb) + " " + crates[index++ % crates.size])
        n++
        if (n % 37 == 0) {
            line(color("1;33", "warning") + color("1", ": unused variable: `frame`"))
            line("  " + color("1;34", "-->") + " src/link/mux.rs:${140 + (n + 1) % 30}:9")
            line("   " + color("1;34", "|"))
            line(color("1;34", "${142 + (n + 3) % 30}") + " " + color("1;34", "|") + " let frame = Frame::decode(&mut buf)?;")
            line("   " + color("1;34", "|") + "     " + color("1;33", "^^^^^") + " help: prefix it with an underscore: `_frame`")
            line("   " + color("1;34", "=") + "  note: see https://doc.rust-lang.org/rustc/lints/listing/warn-by-default.html")
            n += 6
        }
    }
    line(color("1;32", "    Finished") + " `release` profile [optimized] target(s) in 48.21s")
    line("   Artifact target/release/cmux-mobile-host (8.4 MB)")
    line("   Report   docs/architecture.md, index.html")
    line("   Capture  screenshots/terminal.png, recordings/demo.mp4")
    line("   Preview  http://localhost:5173/   PR https://github.com/manaflow-ai/cmux/pull/1234")
}

private fun htop(cols: Int, rows: Int, tick: Int) = buildString {
    append("${CSI}H")
    fun at(row: Int, text: String) {
        if (row in 1..rows) append("${CSI}$row;1H${CSI}2K").append(text)
    }
    fun bar(label: String, value: Double): String {
        val width = maxOf(1, cols / 2 - 9)
        val filled = (width * value).toInt()
        val green = minOf(filled, width * 6 / 10)
        return color("36", label) + color("1", "[") + "${CSI}32m" + "|".repeat(green) +
            color("31", "|".repeat(filled - green)) + " ".repeat(width - filled) +
            color("2", "%4.1f%%".format(Locale.US, value * 100)) + color("1", "]")
    }
    repeat(8) { i ->
        val phase = tick * 0.7 + i * 1.3
        at(i + 1, bar(" $i", (0.45 + 0.4 * sin(phase) * cos(phase * 0.37)).coerceIn(0.03, 0.98)))
    }
    at(9, bar("Mem", 0.62 + 0.02 * sin(tick.toDouble())) + " 14.9G/24.0G")
    at(10, bar("Swp", 0.08) + " 0.4G/4.0G")
    at(11, color("36", "Tasks:") + " " + color("1", "412") + ", 1873 thr; " + color("32", "3 running") +
        "  " + color("36", "Load:") + " 3.2${tick % 9} 2.87 2.41")
    at(12, color("36", "Uptime:") + " 4 days, 02:%02d:%02d".format(Locale.US, 41 + tick / 60, tick % 60))
    at(14, color("30;42", "    PID USER      CPU% MEM%   TIME+  Command".take(cols).padEnd(cols)))
    repeat((rows - 15).coerceAtLeast(0)) { i ->
        val cpu = maxOf(0.0, 38.0 / (i + 1) + ((tick * 7 + i * 13) % 9) - 2)
        val prefix = "%7d demo     %5.1f %4.1f %3d:%02d.%02d  ".format(
            Locale.US, 4000 + i * 37, cpu, (i * 7 % 40) / 10.0, i, (tick + i) % 60, i * 11 % 100,
        )
        val text = (prefix + tools[(i + tick / 3) % tools.size]).take(cols).padEnd(cols)
        at(15 + i, if (i == 0) color("30;46", text) else text + "${CSI}0m")
    }
    val footer = listOf("F1" to "Help", "F2" to "Setup", "F3" to "Search", "F5" to "Tree", "F9" to "Kill", "F10" to "Quit")
    var room = cols
    at(rows, buildString {
        for ((key, action) in footer) {
            if (room < key.length) break
            append(key)
            room -= key.length
            val label = action.padEnd(6).take(room)
            append(color("30;46", label))
            room -= label.length
        }
    })
}

private fun agent(cols: Int, rows: Int, frame: Int) = buildString {
    val rule = "─".repeat((cols - 2).coerceIn(0, 60))
    append(CLEAR).append("╭$rule╮")
    append("${CSI}2;1H│ ").append(color("33", "✻")).append(" Claude Code (mock)  ~/cmux-next")
    append("${CSI}3;1H╰$rule╯")
    for (row in 5..(rows - 3)) {
        val n = row - 4 + frame
        append("${CSI}$row;1H").append(if (n % 4 == 1) color("32", "⏺") + " answer $n" else "  transcript row $n")
    }
    if (rows > 3) append("${CSI}${rows - 2};1H╭$rule╮${CSI}${rows - 1};1H│ > ${CSI}$rows;1H╰$rule╯${CSI}${rows - 1};5H")
}

/** Changes are scoped to this editor instance. Exiting never writes a file. */
private class DemoVim(private val file: String) {
    private var command: String? = null
    private var inserting = false
    private var row = 0
    private var col = 0
    private var top = 0
    private val lines = (fileText(file) ?: "# $file\r\n\r\n(empty mock file)").lines().toMutableList()

    fun edit(key: String): Boolean {
        val line = lines[row]
        val text = command
        val printable = key.codePointCount(0, key.length) == 1
        when {
            text != null -> when (key) {
                "enter" -> {
                    command = null
                    return text.startsWith("q") || text.startsWith("wq") || text == "x"
                }
                "escape" -> command = null
                "backspace" -> command = if (text.isEmpty()) null else text.dropLast(1)
                else -> if (printable && text.length < 8192) command = text + key
            }
            key == "escape" -> {
                if (inserting && col > 0) col = line.offsetByCodePoints(col, -1)
                inserting = false
            }
            inserting && key == "enter" && lines.size < 8192 -> {
                lines[row] = line.substring(0, col)
                lines.add(++row, line.substring(col))
                col = 0
            }
            inserting && key == "backspace" && col > 0 -> {
                val previous = line.offsetByCodePoints(col, -1)
                lines[row] = line.removeRange(previous, col)
                col = previous
            }
            inserting && printable -> {
                if (line.length >= 8192) return false
                lines[row] = line.substring(0, col) + key + line.substring(col)
                col += key.length
            }
            key == "h" || key == "left" -> if (col > 0) col = line.offsetByCodePoints(col, -1)
            key == "l" || key == "right" -> if (col < line.length) col = line.offsetByCodePoints(col, 1)
            key == "j" || key == "down" -> row = minOf(row + 1, lines.lastIndex)
            key == "k" || key == "up" -> row = maxOf(row - 1, 0)
            key == "i" -> inserting = true
            key == "a" -> {
                if (col < line.length) col = line.offsetByCodePoints(col, 1)
                inserting = true
            }
            key == "o" && lines.size < 8192 -> {
                lines.add(++row, "")
                col = 0
                inserting = true
            }
            key == ":" -> command = ""
            key == "x" && col < line.length -> lines[row] = line.removeRange(col, line.offsetByCodePoints(col, 1))
            key == "G" -> row = lines.lastIndex
            key == "g" -> row = 0
            key == "0" -> col = 0
            key == "\$" -> col = line.length
        }
        col = col.coerceAtMost(lines[row].length)
        if (!inserting && col == lines[row].length && col > 0) col = lines[row].offsetByCodePoints(col, -1)
        if (col > 0 && lines[row].getOrNull(col)?.isLowSurrogate() == true) col--
        return false
    }

    fun render(cols: Int, rows: Int) = buildString {
        val height = (rows - 2).coerceAtLeast(1)
        top = top.coerceIn(row - height + 1, row)
        append("${CSI}?25l${CSI}H")
        repeat(height) { i ->
            append("${CSI}${i + 1};1H${CSI}2K")
            val line = lines.getOrNull(i + top)?.take((cols - 4).coerceAtLeast(0))
            if (line == null) append(color("34", "~")) else {
                append(color("33", (top + i + 1).toString().padStart(3))).append(' ')
                append(when {
                    line.startsWith('#') -> color("1;35", line)
                    line.startsWith("    ") || line.startsWith("```") -> color("32", line)
                    line.startsWith("- ") -> color("36", "-") + line.drop(1)
                    else -> line
                })
            }
        }
        val column = lines[row].codePointCount(0, col)
        val position = "${row + 1},${column + 1}"
        val titleWidth = maxOf(0, cols - position.length - 2)
        val status = " $file [+]".padEnd(titleWidth).take(titleWidth) + position + "  "
        append("${CSI}${maxOf(1, rows - 1)};1H${CSI}2K").append(color("30;47", status.take(cols)))
        append("${CSI}$rows;1H${CSI}2K")
        val text = command
        if (text != null) {
            append(":$text${CSI}$rows;${text.length + 2}H")
        } else {
            append(if (inserting) color("1", "-- INSERT --") else "\"$file\" ${lines.size}L")
            append("${CSI}${row - top + 1};${column + 5}H")
        }
        append("${CSI}?25h")
    }
}

private val commits = listOf(
    "4f98088 cmux-next-ios: design specification",
    "c9676a2 cmux-next-ios: app shell with native tabs and team sidebar",
    "3469bce cmux-next-ios: plan and v1 wire contract",
    "35e87a8 Merge feat-imsg-integration into feat-cmux-next-ios",
    "d191aee nx-remote: SwiftPM and xcodebuild never use the keychain",
    "e580583 nx-remote: tests for keychain-free package resolution",
    "7b69ed9 build-fleet/data: fleet dump 2026/10/07",
    "aa4c6c9 nx-remote: cap Swift parallelism per job",
    "65770c4 docs: standardize team secret retrieval",
    "1a2b3c4 ghostty-next: restore READY cut at owner resize",
    "9e8d7c6 link: relay frames through TeamHub",
    "5f4e3d2 hostd: splice daemon channel with allowlist",
    "0a9b8c7 ffi: uniffi bindings for cmux-mobile-link",
    "6d5c4b3 worker: TURN credentials from /v1/ice", "2e1f0a9 terminal: mirror mode snapshots",
    "8b7a6c5 feed: markdown cards with inline answers", "3c2b1a0 design: tokens and glass chrome",
    "7f6e5d4 Initial commit",
)

private val crates = listOf(
    "proc-macro2 v1.0.92", "unicode-ident v1.0.14", "libc v0.2.169", "cfg-if v1.0.0",
    "once_cell v1.20.2", "serde v1.0.217", "quote v1.0.38", "syn v2.0.95", "memchr v2.7.4",
    "bytes v1.9.0", "pin-project-lite v0.2.16", "tokio-macros v2.5.0", "mio v1.0.3",
    "socket2 v0.5.8", "tokio v1.43.0", "tracing-core v0.1.33", "tracing v0.1.41",
    "futures-core v0.3.31", "futures-util v0.3.31", "smallvec v1.13.2", "itoa v1.0.14",
    "ryu v1.0.18", "serde_json v1.0.135", "thiserror v2.0.11", "anyhow v1.0.95", "ring v0.17.8",
    "rustls v0.23.21", "webpki-roots v0.26.7", "http v1.2.0", "httparse v1.9.5", "base64 v0.22.1",
    "sha2 v0.10.8", "rand_core v0.6.4", "rand v0.8.5", "x25519-dalek v2.0.1",
    "chacha20poly1305 v0.10.1", "webrtc-util v0.9.0", "webrtc-dtls v0.10.0", "webrtc-sctp v0.10.0",
    "webrtc-data v0.10.0", "webrtc-ice v0.11.0", "webrtc v0.12.0", "uniffi_core v0.28.3",
    "uniffi v0.28.3",
    "cmux-mobile-proto v0.1.0 (/Users/demo/cmux-next/cmux-next-ios/rust/cmux-mobile-proto)",
    "cmux-mobile-link v0.1.0 (/Users/demo/cmux-next/cmux-next-ios/rust/cmux-mobile-link)",
    "cmux-mobile-host v0.1.0 (/Users/demo/cmux-next/cmux-next-ios/rust/cmux-mobile-host)",
)

private val tools = listOf(
    "cmux-next", "cmux-mobile-host", "ghostty-renderer", "claude", "codex", "cargo", "rustc",
    "node vite", "WindowServer", "kernel_task", "Xcode", "simctl", "zsh", "tmux", "launchd",
    "mds_stores", "Safari", "sshd", "ffmpeg", "python3", "git", "fseventsd", "coreaudiod",
    "bluetoothd", "logd", "cfprefsd", "nsurlsessiond", "trustd", "UserEventAgent", "distnoted",
)

private fun fileText(path: String) = when (path.substringAfterLast('/')) {
    "README.md" -> """
        # cmux-next

        The terminal multiplexer for agents, on your Mac and your phone.

        ## Quick start

        - `cargo build --release -p cmux-mobile-host`
        - `cmux-mobile-host pair` and scan the code in the cmux app
        - Open **Workspaces** and pick a terminal

        ## Layout

        | Path | What |
        | --- | --- |
        | `cmux-next-ios/` | the native iOS app |
        | `cmux-next-ios/rust/` | link, ffi and hostd crates |
        | `docs/` | architecture and protocol notes |

        > The phone never runs commands itself; it mirrors the Mac's terminals.

        ```sh
        cmux-mobile-host --listen 0.0.0.0:7420
        ```
    """.trimIndent().replace("\n", CRLF)
    "architecture.md", "protocol.md", "PROTOCOL.md", "NOTES.md", "transport.md" -> """
        # Architecture

        The phone and the Mac share one **link**: a reliable ordered byte stream
        over WebRTC or WireGuard. Channels carry the daemon socket, acpmux and files.

        1. The phone opens odd channel ids, the Mac even.
        2. Frames are `u32 length | u32 channel | u8 type | payload`.
        3. `ping` and `pong` keep NAT bindings warm.

        See [the protocol](protocol.md) and `src/link/mux.rs`.
    """.trimIndent().replace("\n", CRLF)
    "Cargo.toml" -> """
        [package]
        name = "cmux-mobile-host"
        version = "0.1.0"
        edition = "2021"

        [dependencies]
        tokio = { version = "1.43", features = ["full"] }
        webrtc = "0.12"
        boringtun = "0.6"
    """.trimIndent().replace("\n", CRLF)
    "Cargo.lock" -> "# This file is automatically @generated by Cargo.\r\nversion = 4\r\n\r\n[[package]]\r\nname = \"cmux-mobile-host\"\r\nversion = \"0.1.0\"\r\n"
    "index.html" -> "<!doctype html>\r\n<html><body><h1>cmux-mobile-host build</h1><p>Finished release in 48.21 s</p></body></html>"
    "main.rs", "hostd.rs", "lib.rs", "mux.rs" -> "use bytes::{Buf, BufMut, BytesMut};\r\nuse std::collections::HashMap;"
    else -> null
}
