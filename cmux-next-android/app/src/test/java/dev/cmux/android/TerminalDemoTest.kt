package dev.cmux.android

import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalDemoTest {
    private fun TerminalDemo.write(value: String) = input(value.toByteArray()).decodeToString()

    @Test fun welcomeUsesIOSColorSequenceAndCRLF() {
        var now = 0L
        val demo = TerminalDemo { now }
        val intro = buildString {
            append(demo.intro("terminal").decodeToString())
            while (now < 5_000 && !endsWith("git log --on")) {
                now += 16
                append(demo.tick().decodeToString())
            }
        }
        // Swift MockOutput.ls(long: true) plus the two prompts and the partial intro command.
        val digest = MessageDigest.getInstance("SHA-256").digest(intro.toByteArray())
        assertEquals("0306703ec3da0e12a9bb337a396f615362920547de3a95c8d33e76c5d16ce4ee",
            digest.joinToString("") { "%02x".format(it) })
        val prompt = "\r\n\u001b[36m~/cmux-next\u001b[0m on \u001b[35m\ue0a0 main\u001b[0m " +
            "\u001b[2m[!2 ?1]\u001b[0m\r\n\u001b[32m❯\u001b[0m "
        assertTrue(intro.startsWith("Last login: Mon Oct 12 09:41:07 on ttys004\r\n" + prompt + "ls -la\r\ntotal 512\r\n"))
        assertTrue(intro.contains(
            "drwxr-xr-x  \u001b[33mdemo\u001b[0m staff \u001b[32m 4.0K\u001b[0m " +
                "\u001b[2mOct  9 18:22\u001b[0m \u001b[1;34m.github\u001b[0m\r\n"
        ))
        assertTrue(intro.endsWith(prompt + "git log --on"))
        assertTrue(demo.write("\r").contains("HEAD -> main"))
        assertTrue(demo.write("\u0004").contains("exit is disabled"))
    }

    @Test fun welcomePlaysCommandsInOrderAndDoesNotPolluteHistory() {
        var now = 0L
        val demo = TerminalDemo { now }
        assertTrue(demo.intro("terminal").decodeToString().endsWith("❯\u001b[0m "))
        assertTrue(demo.playingIntro)
        now = 499
        assertTrue(demo.tick().isEmpty())
        now = 500
        assertEquals("l", demo.tick().decodeToString())
        now = 2500
        val first = "l" + demo.tick().decodeToString()
        assertTrue(first.startsWith("ls -la\r\ntotal 512\r\n"))
        assertTrue(first.contains("git log --on"))
        assertFalse(first.contains("Finished"))
        now = 12_000
        val all = first + demo.tick().decodeToString()
        assertTrue(all.contains("git log --oneline --graph -n 18\r\n"))
        assertTrue(all.contains("HEAD -> main, origin/main"))
        assertTrue(all.contains("cargo build --release -p cmux-mobile-host\r\n"))
        assertTrue(all.contains("Finished"))
        assertTrue(all.endsWith("❯\u001b[0m "))
        assertFalse(demo.playingIntro)
        assertTrue(demo.tick().isEmpty())
        assertFalse(demo.write("\u001b[A").contains("cargo build"))
    }

    @Test fun interruptStopsPacedOutputAndLeavesShellUsable() {
        var now = 0L
        val demo = TerminalDemo { now }
        demo.intro("terminal")
        now = 1_850
        demo.tick()
        assertTrue(demo.write("\u0003").contains("^C"))
        assertFalse(demo.playingIntro)
        now = 12_000
        assertTrue(demo.tick().isEmpty())
        assertTrue(demo.write("pwd\r").contains("\r\n/Users/demo/cmux-next\r\n"))
    }

    @Test fun firstKeyReplacesSuggestionAndHistoryKeepsEdits() {
        val demo = TerminalDemo()
        demo.intro("terminal")
        assertTrue(demo.write("echo hello\r\n").contains("echo hello\r\nhello\r\n"))
        assertTrue(demo.write("echo abc\u001b[D\u007f\r").contains("\r\nac\r\n"))
        assertTrue(demo.write("\u001b[A").endsWith("echo ac"))
        assertTrue(demo.write("\u001b[A").endsWith("echo hello"))
        assertTrue(demo.write("\u001b[B\r").contains("\r\nac\r\n"))
        assertTrue(demo.write("echo β😺\b!\r").contains("\r\nβ!\r\n"))
        assertTrue(demo.write("echo cancel\u0003").contains("^C"))
        assertTrue(demo.write("pwd\r").contains("\r\n/Users/demo/cmux-next\r\n"))
    }

    @Test fun demoControlLKeepsTheDraftCursorAndDoesNotQuitAFullScreenApp() {
        val demo = TerminalDemo()
        demo.intro("terminal-links")
        demo.write("echo ab\u001b[D")
        val frame = demo.write("\u000c")
        assertTrue(frame.startsWith("\u001b[H\u001b[2J"))
        assertTrue(frame.endsWith("echo ab\u001b[1D"))
        assertTrue(demo.write("x\r").contains("\r\naxb\r\n"))
        demo.write("htop\r")
        assertTrue(demo.write("\u000c").isEmpty())
        assertTrue(demo.write("q").contains("\u001b[?1049l"))
    }

    @Test fun filesAndVariablesComeOnlyFromTheFixture() {
        val demo = TerminalDemo()
        assertTrue(demo.write("cd docs\rcat architecture.md\r").contains("# Architecture"))
        assertTrue(demo.write("echo \$PWD \$USER\r").contains("\r\n/Users/demo/cmux-next/docs demo\r\n"))
        assertTrue(demo.write("cd ..\rcd Cargo.lock\r").contains("not a directory"))
        assertTrue(demo.write("cd ~\rgit status\r").contains("not a git repository"))
        assertTrue(demo.write("cd -\rgit diff --stat\r").contains("2 files changed"))
        assertTrue(demo.write("cat /etc/passwd\r").contains("No such file or directory"))
        assertTrue(demo.write("unknown | whoami\r").contains("zsh: command not found: unknown"))
        assertTrue(demo.write("links\r").contains("\u001b]8;;https://cmux.com/blog/terminal-links"))
    }

    @Test fun alternateScreenRetainsItsProgramAcrossResizeAndReleasesMouseOnExit() {
        var now = 0L
        val demo = TerminalDemo { now }
        val first = demo.intro("terminal-alt").decodeToString()
        assertTrue(first.contains("\u001b[?1049h"))
        assertTrue(first.contains("\u001b[?1006h"))
        assertTrue(first.contains("PID USER"))
        now = 899
        assertTrue(demo.tick().isEmpty())
        now = 900
        assertTrue(demo.tick().decodeToString().contains("Tasks:"))
        assertTrue(demo.resize(100, 20).decodeToString().contains("\u001b[20;1H"))
        assertTrue(demo.resize(100, 20).isEmpty())
        assertTrue(demo.write("\u001b[21~").contains("\u001b[?1006l\u001b[?1049l"))
        assertTrue(demo.tick().isEmpty())
    }

    @Test fun demoResizeAndRedrawReachGhosttyTogetherInThatOrder() {
        val demo = TerminalDemo()
        demo.resize(55, 33)
        demo.intro("terminal-vim")
        val grid = TerminalGrid(55, 13)
        val redraw = TerminalEvent.Bytes(demo.resize(grid.cols, grid.rows))
        assertTrue(redraw.data.decodeToString().contains("\u001b[13;1H"))
        assertTrue(redraw.writeScript(0, 4, grid).startsWith("localResize(55,13);write("))
        assertTrue(redraw.writeScript(4, redraw.data.size, grid).startsWith("write("))
        assertTrue(redraw.writeScript(0, redraw.data.size).startsWith("write("))

        val shell = TerminalEvent.Bytes(byteArrayOf())
        assertEquals("localResize(55,13);write('',0,0,false,true,false)", shell.writeScript(0, 0, grid))
    }

    @Test fun vimIsModalAndExitsWithoutChangingTheFixture() {
        val demo = TerminalDemo()
        assertTrue(demo.intro("terminal-vim").decodeToString().contains("# cmux-next"))
        assertTrue(demo.write("i").contains("-- INSERT --"))
        assertTrue(demo.write("hey\u001b").contains("hey# cmux-next"))
        assertTrue(demo.resize(50, 10).decodeToString().contains("hey# cmux-next"))
        assertTrue(demo.write(":q!\r").contains("\u001b[?1049l"))
        assertFalse(demo.write("cat README.md\r").contains("hey#"))
    }

    @Test fun agentUsesTheCurrentRowsAndStreamsOnlyWhenRequested() {
        var now = 0L
        val demo = TerminalDemo { now }
        assertTrue(demo.intro("terminal-claude").decodeToString().contains("Claude Code (mock)"))
        now = 120
        assertTrue(demo.tick().isEmpty())
        val shrunk = demo.resize(42, 12).decodeToString()
        assertTrue(shrunk.contains("\u001b[11;1H│ > "))
        assertTrue(shrunk.contains("\u001b[12;1H╰"))
        assertTrue(demo.write("\u0003").contains("\u001b[?1049l"))
        val stream = TerminalDemo { now }
        assertTrue(stream.intro("terminal-claude-stream").decodeToString().contains("answer 1"))
        now = 239
        assertTrue(stream.tick().isEmpty())
        now = 240
        assertTrue(stream.tick().decodeToString().contains("\u001b[5;1H  transcript row 2"))
    }

    @Test fun scrollbackAndInterruptibleStream() {
        val demo = TerminalDemo()
        val scrollback = demo.intro("terminal-long").decodeToString()
        assertTrue(scrollback.lines().size > 360)
        assertTrue(scrollback.contains("Finished"))
        assertTrue(scrollback.contains("recordings/demo.mp4"))
        val stream = TerminalDemo()
        stream.intro("terminal-streaming")
        val rows = stream.tick().decodeToString().lines().filter { it.startsWith("#") }
        assertEquals(6, rows.size)
        assertTrue(rows.first().startsWith("#0000001"))
        assertTrue(stream.tick().decodeToString().startsWith("#0000007"))
        assertTrue(stream.write("\u0003").contains("^C"))
        assertTrue(stream.tick().isEmpty())
        stream.write("stream 1\r")
        assertTrue(stream.tick().decodeToString().contains("❯"))
        assertTrue(stream.tick().isEmpty())
    }
}
