import UIKit
import MetalKit
import CoreMotion

private let shaderSrc = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
struct Params { float k1; float k2; float sep; float pad; };
vertex VOut vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o; o.pos = float4(p * 2.0 - 1.0, 0, 1); o.uv = float2(p.x, 1.0 - p.y); return o;
}
fragment float4 fs(VOut in [[stage_in]], texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]], constant Params &P [[buffer(0)]]) {
    float2 uv = in.uv; bool right = uv.x >= 0.5;
    float ex = right ? (uv.x - 0.5) * 2.0 : uv.x * 2.0;
    float2 p = float2(ex * 2.0 - 1.0, uv.y * 2.0 - 1.0);
    float cx = right ? -P.sep : P.sep;
    float2 q = float2(p.x - cx, p.y);
    float r2 = dot(q, q); float f = 1.0 + P.k1 * r2 + P.k2 * r2 * r2;
    float2 s = float2(q.x * f + cx, q.y * f);
    if (abs(s.x) > 1.0 || abs(s.y) > 1.0) return float4(0, 0, 0, 1);
    float2 e = s * 0.5 + 0.5;
    float2 vuv = float2(right ? 0.5 + e.x * 0.5 : e.x * 0.5, e.y);
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float y = (ty.sample(sm, vuv).r - 16.0 / 255.0) * (255.0 / 219.0);
    float2 c = (tc.sample(sm, vuv).rg - 128.0 / 255.0) * (255.0 / 224.0);
    return float4(y + 1.402 * c.y, y - 0.344136 * c.x - 0.714136 * c.y, y + 1.772 * c.x, 1);
}
"""

private struct Params { var k1: Float; var k2: Float; var sep: Float; var pad: Float = 0 }
private typealias M3 = [Float] // row-major 3x3

private func mul(_ a: M3, _ b: M3) -> M3 {
    var r = [Float](repeating: 0, count: 9)
    for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { r[i*3+j] += a[i*3+k] * b[k*3+j] } } }
    return r
}
private func fromQuat(_ x: Float, _ y: Float, _ z: Float, _ w: Float) -> M3 {
    [1-2*(y*y+z*z), 2*(x*y-z*w), 2*(x*z+y*w),
     2*(x*y+z*w), 1-2*(x*x+z*z), 2*(y*z-x*w),
     2*(x*z-y*w), 2*(y*z+x*w), 1-2*(x*x+y*y)]
}
private func toQuat(_ m: M3) -> [Float] { // returns w,x,y,z
    let t = m[0] + m[4] + m[8]
    var w: Float, x: Float, y: Float, z: Float
    if t > 0 { let s = sqrt(t + 1) * 2; w = s/4; x = (m[7]-m[5])/s; y = (m[2]-m[6])/s; z = (m[3]-m[1])/s }
    else if m[0] > m[4] && m[0] > m[8] { let s = sqrt(1 + m[0] - m[4] - m[8]) * 2; w = (m[7]-m[5])/s; x = s/4; y = (m[1]+m[3])/s; z = (m[2]+m[6])/s }
    else if m[4] > m[8] { let s = sqrt(1 + m[4] - m[0] - m[8]) * 2; w = (m[2]-m[6])/s; x = (m[1]+m[3])/s; y = s/4; z = (m[5]+m[7])/s }
    else { let s = sqrt(1 + m[8] - m[0] - m[4]) * 2; w = (m[3]-m[1])/s; x = (m[2]+m[6])/s; y = (m[5]+m[7])/s; z = s/4 }
    return [w, x, y, z]
}

final class StreamViewController: UIViewController, MTKViewDelegate {
    private let host: String
    private var params: Params
    private let net = Net(), re = Reassembler(), dec = H264Decoder()
    private let mm = CMMotionManager()
    private var mtk: MTKView!
    private var queue: MTLCommandQueue!
    private var pipe: MTLRenderPipelineState!
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var yaw0: Float?
    private var recenterFlag = true
    private var lastKeyReq = Date.distantPast
    private var landscapeRight = true // home button on the right -> top of phone points left

    init(host: String, k1: Float, k2: Float, sep: Float) {
        self.host = host; params = Params(k1: k1, k2: k2, sep: sep); super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let dev = MTLCreateSystemDefaultDevice() else { return }
        queue = dev.makeCommandQueue()
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
        mtk = MTKView(frame: view.bounds, device: dev); mtk.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mtk.delegate = self; mtk.preferredFramesPerSecond = 60; mtk.framebufferOnly = true
        view.addSubview(mtk)
        if let lib = try? dev.makeLibrary(source: shaderSrc, options: nil) {
            let d = MTLRenderPipelineDescriptor(); d.vertexFunction = lib.makeFunction(name: "vs"); d.fragmentFunction = lib.makeFunction(name: "fs")
            d.colorAttachments[0].pixelFormat = mtk.colorPixelFormat
            pipe = try? dev.makeRenderPipelineState(descriptor: d)
        }
        let triple = UITapGestureRecognizer(target: self, action: #selector(exitVR)); triple.numberOfTapsRequired = 3
        let dbl = UITapGestureRecognizer(target: self, action: #selector(recenter)); dbl.numberOfTapsRequired = 2
        dbl.require(toFail: triple); view.addGestureRecognizer(triple); view.addGestureRecognizer(dbl)
        UIApplication.shared.isIdleTimerDisabled = true

        re.onFrame = { [weak self] f in self?.dec.decode(f) }
        re.onLoss = { [weak self] in self?.askKey() }
        dec.onError = { [weak self] in self?.askKey() }
        dec.onImage = { [weak self] img in self?.lock.lock(); self?.latest = img; self?.lock.unlock() }
        net.onPacket = { [weak self] d in self?.re.feed(d) }
        net.start(host: host)
        askKey()

        mm.deviceMotionUpdateInterval = 1.0 / 90
        mm.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: OperationQueue()) { [weak self] m, _ in
            if let a = m?.attitude.quaternion { self?.pose(a) }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let o = view.window?.windowScene?.interfaceOrientation { landscapeRight = (o == .landscapeRight) }
    }

    private func askKey() {
        if Date().timeIntervalSince(lastKeyReq) > 0.3 { lastKeyReq = Date(); net.requestKeyframe() }
    }

    private func pose(_ a: CMQuaternion) {
        let rcm = fromQuat(Float(a.x), Float(a.y), Float(a.z), Float(a.w))
        let C: M3 = [1, 0, 0, 0, 0, 1, 0, -1, 0]               // CoreMotion (z up) -> SteamVR (y up, -z forward)
        let M: M3 = landscapeRight ? [0, 1, 0, -1, 0, 0, 0, 0, 1] : [0, -1, 0, 1, 0, 0, 0, 0, 1] // device -> head
        var r = mul(mul(C, rcm), M)
        let fx = -r[2], fz = -r[8]
        let yaw = atan2(-fx, -fz)
        if recenterFlag || yaw0 == nil { yaw0 = yaw; recenterFlag = false }
        let c = cos(-(yaw0 ?? 0)), s = sin(-(yaw0 ?? 0))
        let ry: M3 = [c, 0, s, 0, 1, 0, -s, 0, c]
        r = mul(ry, r)
        net.sendPose(q: toQuat(r), p: [0, 1.6, 0])
    }

    @objc private func recenter() { recenterFlag = true }
    @objc private func exitVR() {
        mm.stopDeviceMotionUpdates(); net.stop(); dec.stop(); UIApplication.shared.isIdleTimerDisabled = false
        dismiss(animated: false)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        lock.lock(); let pb = latest; lock.unlock()
        guard let pb = pb, let pipe = pipe, let cache = cache, let drawable = view.currentDrawable, let rpd = view.currentRenderPassDescriptor,
              let cb = queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        var yT: CVMetalTexture?, cT: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, CVPixelBufferGetWidthOfPlane(pb, 0), CVPixelBufferGetHeightOfPlane(pb, 0), 0, &yT)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, CVPixelBufferGetWidthOfPlane(pb, 1), CVPixelBufferGetHeightOfPlane(pb, 1), 1, &cT)
        guard let y = yT, let c = cT, let yt = CVMetalTextureGetTexture(y), let ct = CVMetalTextureGetTexture(c) else { enc.endEncoding(); return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(yt, index: 0); enc.setFragmentTexture(ct, index: 1)
        var p = params; enc.setFragmentBytes(&p, length: MemoryLayout<Params>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding(); cb.present(drawable)
        cb.addCompletedHandler { _ in _ = y; _ = c }
        cb.commit()
    }
}
