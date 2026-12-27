package dev.cmux.android

/** Android codec configuration from a complete Annex-B access unit delivered by the Rust link. */
internal object StreamVideoConfig {
    data class Access(val sps: ByteArray?, val pps: ByteArray?, val idr: Boolean, val picture: Boolean)

    private const val MAX_PARAMETER_SET = 64 * 1024

    /** Scan without copying slices. MediaCodec requires a four-byte start code on each CSD. */
    fun parse(data: ByteArray): Access? {
        var sps: ByteArray? = null
        var pps: ByteArray? = null
        var picture = false
        var idr = false
        var start = -1
        var zeros = 0
        for (i in 0..data.size) {
            if (i < data.size) {
                if (data[i].toInt() == 0) {
                    zeros++
                    continue
                }
                if (zeros < 2 || data[i].toInt() != 1) {
                    if (start < 0) return null
                    zeros = 0
                    continue
                }
            }
            if (start >= 0) {
                val end = i - zeros
                if (end <= start || data[start] < 0) return null
                val type = data[start].toInt() and 31
                when (type) {
                    0, in 24..31 -> return null
                    in 1..5 -> {
                        if (end - start < 2) return null
                        picture = true
                        if (type == 5) idr = true
                    }
                    7, 8 -> {
                        val length = end - start
                        if (length !in 2..MAX_PARAMETER_SET) return null
                        val csd = ByteArray(length + 4)
                        csd[3] = 1
                        data.copyInto(csd, 4, start, end)
                        if (type == 7) sps = csd else pps = csd
                    }
                }
            } else if (i == data.size) return null
            start = i + 1
            zeros = 0
        }
        return Access(sps, pps, idr, picture)
    }

    /** Initial display dimensions for MediaCodec. Its output-format callback remains authoritative. */
    fun dimensions(sps: ByteArray): Pair<Int, Int>? {
        if (sps.size !in 9..MAX_PARAMETER_SET + 4 || sps[0].toInt() != 0 ||
            sps[1].toInt() != 0 || sps[2].toInt() != 0 || sps[3].toInt() != 1 ||
            (sps[4].toInt() and 0x9f) != 7) return null
        // Remove emulation-prevention bytes from the SPS before reading bit fields.
        val payload = ByteArray(sps.size - 5)
        var length = 0
        for (i in 5 until sps.size) {
            if (i >= 7 && sps[i].toInt() == 3 && sps[i - 1].toInt() == 0 && sps[i - 2].toInt() == 0) continue
            payload[length++] = sps[i]
        }
        return try {
            SpsReader(payload, length * 8).size()
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    // H.264 §7.3.2.1.1. Read through frame cropping only. Unsupported SPS extensions
    // fall back to the codec's format instead of guessing how many bits to skip.
    private class SpsReader(val bytes: ByteArray, val bitCount: Int) {
        private var position = 0

        private fun read(count: Int = 1): Int {
            require(position + count <= bitCount)
            var value = 0
            repeat(count) {
                val bit = bytes[position / 8].toInt() ushr (7 - position % 8) and 1
                position++
                value = (value shl 1) or bit
            }
            return value
        }

        private fun unsigned(): Int {
            var zeros = 0
            while (read() == 0) require(++zeros <= 16)
            return (1 shl zeros) - 1 + read(zeros)
        }

        fun size(): Pair<Int, Int>? {
            val profile = read(8)
            read(16) // constraints and level
            unsigned() // parameter-set id
            var chroma = 1
            when (profile) {
                66, 77, 88 -> Unit
                100, 110, 122, 244 -> {
                    chroma = unsigned()
                    require(chroma <= 3)
                    if (chroma == 3 && read() == 1) chroma = 0
                    unsigned() // luma depth
                    unsigned() // chroma depth
                    read() // transform bypass
                    if (read() == 1) return null // custom scaling matrices
                }
                else -> return null
            }
            unsigned() // frame number length
            when (unsigned()) { // picture order count type
                0 -> unsigned()
                1 -> {
                    read()
                    // Signed Exp-Golomb codes have the same lengths as unsigned ones.
                    unsigned()
                    unsigned()
                    val cycle = unsigned()
                    require(cycle <= 255)
                    repeat(cycle) { unsigned() }
                }
                2 -> Unit
                else -> return null
            }
            unsigned() // reference frames
            read() // frame number gaps
            val width = (unsigned() + 1) * 16
            val rows = unsigned() + 1
            val fieldCount = 2 - read()
            if (fieldCount == 2) read()
            read() // direct 8x8 inference
            val height = rows * 16 * fieldCount
            if (width > 16384 || height > 16384) return null
            if (read() == 0) return width to height
            val unitX = if (chroma == 1 || chroma == 2) 2 else 1
            val unitY = if (chroma == 1) 2 * fieldCount else fieldCount
            val croppedWidth = width - (unsigned() + unsigned()) * unitX
            val croppedHeight = height - (unsigned() + unsigned()) * unitY
            return if (croppedWidth > 0 && croppedHeight > 0) croppedWidth to croppedHeight else null
        }
    }
}
