import Foundation
import VideoToolbox

final class H264Decoder {
    private var session: VTDecompressionSession?
    private var fmt: CMVideoFormatDescription?
    private var sps: Data?, pps: Data?
    var onImage: ((CVPixelBuffer) -> Void)?
    var onError: (() -> Void)?

    private func nals(_ d: Data) -> [Data] {
        let b = [UInt8](d); var res = [Data](); var i = 0; var start = -1
        while i + 3 <= b.count {
            if b[i] == 0 && b[i+1] == 0 && (b[i+2] == 1 || (b[i+2] == 0 && i + 3 < b.count && b[i+3] == 1)) {
                let sc = b[i+2] == 1 ? 3 : 4
                if start >= 0 { res.append(Data(b[start..<i])) }
                start = i + sc; i += sc; continue
            }
            i += 1
        }
        if start >= 0 && start < b.count { res.append(Data(b[start...])) }
        return res
    }

    private func makeSession(_ s: Data, _ p: Data) {
        if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
        let sa = [UInt8](s), pa = [UInt8](p)
        var fd: CMVideoFormatDescription?
        sa.withUnsafeBufferPointer { sp in
            pa.withUnsafeBufferPointer { pp in
                let ptrs: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                let sizes = [sa.count, pa.count]
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            }
        }
        guard let f = fd else { return }
        fmt = f
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferMetalCompatibilityKey: true]
        VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
    }

    func decode(_ annexB: Data) {
        var slices = [Data]()
        for n in nals(annexB) {
            guard let h = n.first else { continue }
            switch h & 0x1f {
            case 7: if sps != n { sps = n; if let p = pps { makeSession(n, p) } }
            case 8: if pps != n { pps = n; if let s = sps { makeSession(s, n) } }
            case 1, 5: slices.append(n)
            default: break
            }
        }
        if session == nil, let s = sps, let p = pps { makeSession(s, p) }
        guard let session = session, let fmt = fmt, !slices.isEmpty else { return }
        var avcc = Data()
        for s in slices {
            var len = UInt32(s.count).bigEndian
            avcc.append(Data(bytes: &len, count: 4)); avcc.append(s)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let bb = block else { return }
        let ok = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard ok == noErr else { return }
        var sample: CMSampleBuffer?; var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sb = sample else { return }
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            if status == noErr, let img = image { self?.onImage?(img) } else { self?.onError?() }
        }
        if st != noErr { onError?() }
    }

    func stop() { if let s = session { VTDecompressionSessionInvalidate(s) }; session = nil }
}
