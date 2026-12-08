import Foundation
import Network

final class Net {
    private var conn: NWConnection?
    private let q = DispatchQueue(label: "ivr.net")
    private var timer: DispatchSourceTimer?
    var onPacket: ((Data) -> Void)?
    private let magic: UInt32 = 0x49565243

    func start(host: String, port: UInt16 = 9944) {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.hello(); self?.receive() }
        }
        c.start(queue: q)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.hello() }
        t.resume(); timer = t
    }

    func stop() { timer?.cancel(); timer = nil; conn?.cancel(); conn = nil }

    private func receive() {
        conn?.receiveMessage { [weak self] data, _, _, err in
            if let d = data { self?.onPacket?(d) }
            if err == nil { self?.receive() }
        }
    }

    private func header(_ type: UInt8) -> Data {
        var d = Data(); var m = magic
        withUnsafeBytes(of: &m) { d.append(contentsOf: $0) }
        d.append(contentsOf: [type, 0, 0, 0]); return d
    }
    func hello() { conn?.send(content: header(3), completion: .idempotent) }
    func requestKeyframe() { conn?.send(content: header(2), completion: .idempotent) }
    func sendPose(q: [Float], p: [Float]) {
        var d = header(1)
        for var f in q + p { withUnsafeBytes(of: &f) { d.append(contentsOf: $0) } }
        conn?.send(content: d, completion: .idempotent)
    }
}

/// Collects UDP chunks into whole H.264 frames.
final class Reassembler {
    private var cur: UInt32 = 0
    private var chunks: [Data?] = []
    private var got = 0
    private var key = false
    private var needKey = true
    var onFrame: ((Data) -> Void)?
    var onLoss: (() -> Void)?

    func feed(_ d: Data) {
        guard d.count > 16 else { return }
        let b = [UInt8](d)
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o+1]) << 8 | UInt32(b[o+2]) << 16 | UInt32(b[o+3]) << 24 }
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o+1]) << 8 }
        guard u32(0) == 0x49565243, b[4] == 2 else { return }
        let isKey = b[5] & 1 != 0, fid = u32(8), idx = u16(12), count = u16(14)
        guard count > 0, idx < count else { return }
        if chunks.isEmpty || fid != cur {
            if !chunks.isEmpty && got < chunks.count { needKey = true; onLoss?() }
            if !chunks.isEmpty && fid < cur && cur - fid < 1000 { return }
            cur = fid; chunks = Array(repeating: nil, count: count); got = 0; key = isKey
        }
        guard idx < chunks.count, chunks[idx] == nil else { return }
        chunks[idx] = d.subdata(in: 16..<d.count); got += 1
        if got == chunks.count {
            var frame = Data(); for c in chunks { frame.append(c!) }
            chunks = []
            if key { needKey = false }
            if !needKey { onFrame?(frame) }
        }
    }
}
