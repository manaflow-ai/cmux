import CoreMedia
import Foundation

/// Core Media plumbing for the decoder: a format description from Annex-B
/// parameter sets, and a sample buffer around length-prefixed NAL units.
nonisolated enum RemoteVideoFormat {
    /// The format description for `parameterSets` (see `RemoteAnnexB.Parsed`).
    static func formatDescription(codec: RemoteVideoCodec, parameterSets: [[UInt8]]) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty, parameterSets.allSatisfy({ !$0.isEmpty }) else { return nil }
        // Copy into one buffer so every pointer stays valid for the call.
        let joined = parameterSets.flatMap { $0 }
        let sizes = parameterSets.map(\.count)
        var description: CMVideoFormatDescription?
        let status: OSStatus = joined.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return -1 }
            var pointers: [UnsafePointer<UInt8>] = []
            var offset = 0
            for size in sizes {
                pointers.append(base + offset)
                offset += size
            }
            switch codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sizes.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sizes.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            }
        }
        return status == noErr ? description : nil
    }

    /// One sample built straight from Annex-B `data` and its scanned payload ranges: writes
    /// 4-byte big-endian NAL lengths and copies payload bytes once directly into the
    /// `CMBlockBuffer`, avoiding intermediate `[UInt8]` copies on the 120 Hz decode path.
    static func sampleBuffer(
        annexB data: Data,
        scanned: RemoteAnnexB.Scanned,
        format: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let totalBytes = scanned.sampleByteCount
        guard totalBytes > 0, let firstRange = scanned.firstSampleRange else { return nil }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: totalBytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { return nil }
        var lengthAtOffset = 0
        var totalLength = 0
        var rawDestination: UnsafeMutablePointer<CChar>?
        status = CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength, dataPointerOut: &rawDestination)
        guard status == noErr, let rawDestination, lengthAtOffset >= totalBytes else { return nil }
        let destination = UnsafeMutableRawPointer(rawDestination).assumingMemoryBound(to: UInt8.self)
        let copied = data.withUnsafeBytes { raw -> Bool in
            guard let sourceBase = raw.baseAddress else { return false }
            var offset = 0
            func writeRange(_ range: Range<Int>) {
                let count = range.count
                let length = UInt32(count)
                destination[offset] = UInt8(length >> 24)
                destination[offset + 1] = UInt8((length >> 16) & 0xFF)
                destination[offset + 2] = UInt8((length >> 8) & 0xFF)
                destination[offset + 3] = UInt8(length & 0xFF)
                memcpy(destination + offset + 4, sourceBase + range.lowerBound, count)
                offset += 4 + count
            }
            writeRange(firstRange)
            for range in scanned.extraSampleRanges { writeRange(range) }
            return offset == totalBytes
        }
        guard copied else { return nil }
        var sample: CMSampleBuffer?
        var size = totalBytes
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }

    /// One sample around `lengthPrefixed` bytes (copied into the block).
    static func sampleBuffer(lengthPrefixed: [UInt8], format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard !lengthPrefixed.isEmpty else { return nil }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: lengthPrefixed.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: lengthPrefixed.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { return nil }
        status = lengthPrefixed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: lengthPrefixed.count)
        }
        guard status == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = lengthPrefixed.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }
}
