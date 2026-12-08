#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <wrl/client.h>
#include <atomic>
#include <thread>
#include <mutex>
#include <vector>
#include <memory>
#include <chrono>
#include <cstring>
#include <cstdarg>
#include <cstdio>
#include <string>
#include "openvr_driver.h"
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}
using Microsoft::WRL::ComPtr;

static void Log(const char *f, ...) {
	char b[512]; va_list a; va_start(a, f); vsnprintf(b, sizeof b - 2, f, a); va_end(a);
	strcat(b, "\n"); vr::VRDriverLog()->Log(b);
}

struct Cfg { int wx, wy, ww, wh, rw, rh, port, mbps, fps; };

#pragma pack(push, 1)
struct PoseMsg { uint32_t magic; uint8_t type; uint8_t pad[3]; float q[4]; float p[3]; };
struct VidHdr { uint32_t magic; uint8_t type; uint8_t flags; uint16_t rsv; uint32_t frameId; uint16_t idx; uint16_t count; };
#pragma pack(pop)
static const uint32_t MAGIC = 0x49565243;

// ---------------- UDP ----------------
class Net {
public:
	bool Start(int port) {
		WSADATA w; WSAStartup(MAKEWORD(2, 2), &w);
		s_ = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
		int buf = 4 << 20; setsockopt(s_, SOL_SOCKET, SO_SNDBUF, (char *)&buf, sizeof buf);
		DWORD to = 200; setsockopt(s_, SOL_SOCKET, SO_RCVTIMEO, (char *)&to, sizeof to);
		sockaddr_in a{}; a.sin_family = AF_INET; a.sin_port = htons((u_short)port); a.sin_addr.s_addr = INADDR_ANY;
		if (bind(s_, (sockaddr *)&a, sizeof a) != 0) { Log("ivrclone: bind failed %d", WSAGetLastError()); return false; }
		run_ = true; th_ = std::thread([this] { Loop(); });
		return true;
	}
	void Stop() {
		run_ = false;
		if (th_.joinable()) th_.join();
		if (s_ != INVALID_SOCKET) { closesocket(s_); s_ = INVALID_SOCKET; }
	}
	bool GetPose(float q[4], float p[3]) {
		std::lock_guard<std::mutex> l(m_);
		if (!havePose_) return false;
		memcpy(q, q_, sizeof q_); memcpy(p, p_, sizeof p_); return true;
	}
	bool HasPeer() { std::lock_guard<std::mutex> l(m_); return hasPeer_; }
	bool TakeKeyReq() { return keyReq_.exchange(false); }
	void SendVideo(const uint8_t *d, size_t n, uint32_t fid, bool key) {
		sockaddr_in peer;
		{ std::lock_guard<std::mutex> l(m_); if (!hasPeer_) return; peer = peer_; }
		const size_t MTU = 1200;
		uint16_t count = (uint16_t)((n + MTU - 1) / MTU);
		std::vector<uint8_t> pkt(sizeof(VidHdr) + MTU);
		for (uint16_t i = 0; i < count; i++) {
			size_t off = (size_t)i * MTU, len = n - off < MTU ? n - off : MTU;
			VidHdr h{ MAGIC, 2, (uint8_t)(key ? 1 : 0), 0, fid, i, count };
			memcpy(pkt.data(), &h, sizeof h); memcpy(pkt.data() + sizeof h, d + off, len);
			sendto(s_, (char *)pkt.data(), (int)(sizeof h + len), 0, (sockaddr *)&peer, sizeof peer);
		}
	}
private:
	void Loop() {
		uint8_t buf[512];
		while (run_) {
			sockaddr_in from{}; int fl = sizeof from;
			int n = recvfrom(s_, (char *)buf, sizeof buf, 0, (sockaddr *)&from, &fl);
			if (n < 8) continue;
			uint32_t mg; memcpy(&mg, buf, 4);
			if (mg != MAGIC) continue;
			std::lock_guard<std::mutex> l(m_);
			peer_ = from; hasPeer_ = true;
			if (buf[4] == 1 && n >= (int)sizeof(PoseMsg)) {
				PoseMsg pm; memcpy(&pm, buf, sizeof pm);
				memcpy(q_, pm.q, sizeof q_); memcpy(p_, pm.p, sizeof p_); havePose_ = true;
			} else if (buf[4] == 2) keyReq_ = true;
		}
	}
	SOCKET s_ = INVALID_SOCKET; std::thread th_; std::atomic<bool> run_{ false };
	std::mutex m_; sockaddr_in peer_{}; bool hasPeer_ = false, havePose_ = false;
	float q_[4] = { 1, 0, 0, 0 }, p_[3] = { 0, 1.6f, 0 }; std::atomic<bool> keyReq_{ false };
};

// ---------------- capture + encode ----------------
class Streamer {
public:
	Streamer(const Cfg &c, Net &n) : c_(c), net_(n) {}
	void Start() { run_ = true; th_ = std::thread([this] { Loop(); }); }
	void Stop() { run_ = false; if (th_.joinable()) th_.join(); }
private:
	bool MakeDup() {
		dup_.Reset();
		HRESULT hr = out1_->DuplicateOutput(dev_.Get(), &dup_);
		return SUCCEEDED(hr);
	}
	void Loop() {
		ComPtr<IDXGIFactory1> fac; CreateDXGIFactory1(IID_PPV_ARGS(&fac));
		ComPtr<IDXGIAdapter1> ad; ComPtr<IDXGIOutput> out; LONG ox = 0, oy = 0; bool found = false;
		for (UINT i = 0; !found; i++) {
			ComPtr<IDXGIAdapter1> a; if (fac->EnumAdapters1(i, &a) == DXGI_ERROR_NOT_FOUND) break;
			for (UINT j = 0;; j++) {
				ComPtr<IDXGIOutput> o; if (a->EnumOutputs(j, &o) == DXGI_ERROR_NOT_FOUND) break;
				DXGI_OUTPUT_DESC d; o->GetDesc(&d); RECT r = d.DesktopCoordinates;
				if (c_.wx >= r.left && c_.wx < r.right && c_.wy >= r.top && c_.wy < r.bottom) { ad = a; out = o; ox = r.left; oy = r.top; found = true; break; }
			}
		}
		if (!found) { Log("ivrclone: no output contains window"); return; }
		D3D_FEATURE_LEVEL fl;
		if (FAILED(D3D11CreateDevice(ad.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev_, &fl, &ctx_))) { Log("ivrclone: D3D11 failed"); return; }
		out.As(&out1_);
		D3D11_TEXTURE2D_DESC sd{}; sd.Width = c_.ww; sd.Height = c_.wh; sd.MipLevels = 1; sd.ArraySize = 1;
		sd.Format = DXGI_FORMAT_B8G8R8A8_UNORM; sd.SampleDesc.Count = 1; sd.Usage = D3D11_USAGE_STAGING; sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
		ComPtr<ID3D11Texture2D> staging; dev_->CreateTexture2D(&sd, nullptr, &staging);

		const AVCodec *codec = avcodec_find_encoder_by_name("h264_nvenc");
		bool nv = codec != nullptr;
		if (!codec) codec = avcodec_find_encoder_by_name("h264_amf");
		if (!codec) codec = avcodec_find_encoder_by_name("libx264");
		if (!codec) { Log("ivrclone: no H.264 encoder"); return; }
		AVCodecContext *e = avcodec_alloc_context3(codec);
		e->width = c_.ww; e->height = c_.wh; e->time_base = { 1, c_.fps }; e->framerate = { c_.fps, 1 };
		e->pix_fmt = AV_PIX_FMT_NV12; e->bit_rate = (int64_t)c_.mbps * 1000000; e->rc_max_rate = e->bit_rate; e->rc_buffer_size = (int)(e->bit_rate / c_.fps);
		e->gop_size = c_.fps * 2; e->max_b_frames = 0; e->flags |= AV_CODEC_FLAG_LOW_DELAY;
		if (nv) { av_opt_set(e->priv_data, "preset", "p1", 0); av_opt_set(e->priv_data, "tune", "ull", 0); av_opt_set(e->priv_data, "zerolatency", "1", 0); av_opt_set(e->priv_data, "rc", "cbr", 0); av_opt_set(e->priv_data, "forced-idr", "1", 0); }
		else if (!strcmp(codec->name, "libx264")) { av_opt_set(e->priv_data, "preset", "ultrafast", 0); av_opt_set(e->priv_data, "tune", "zerolatency", 0); }
		if (avcodec_open2(e, codec, nullptr) < 0) { Log("ivrclone: encoder open failed (%s)", codec->name); return; }
		Log("ivrclone: using encoder %s", codec->name);
		AVFrame *fr = av_frame_alloc(); fr->format = AV_PIX_FMT_NV12; fr->width = c_.ww; fr->height = c_.wh; av_frame_get_buffer(fr, 0);
		AVPacket *pk = av_packet_alloc();
		SwsContext *sws = sws_getContext(c_.ww, c_.wh, AV_PIX_FMT_BGRA, c_.ww, c_.wh, AV_PIX_FMT_NV12, SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);

		int64_t pts = 0; uint32_t fid = 0; auto last = std::chrono::steady_clock::now(); auto minGap = std::chrono::microseconds(1000000 / c_.fps);
		while (run_) {
			if (!net_.HasPeer()) { std::this_thread::sleep_for(std::chrono::milliseconds(50)); continue; }
			if (!dup_ && !MakeDup()) { std::this_thread::sleep_for(std::chrono::milliseconds(500)); continue; }
			DXGI_OUTDUPL_FRAME_INFO info; ComPtr<IDXGIResource> res;
			HRESULT hr = dup_->AcquireNextFrame(50, &info, &res);
			if (hr == DXGI_ERROR_WAIT_TIMEOUT) continue;
			if (hr == DXGI_ERROR_ACCESS_LOST) { dup_.Reset(); continue; }
			if (FAILED(hr)) continue;
			auto now = std::chrono::steady_clock::now();
			if (now - last >= minGap) {
				last = now;
				ComPtr<ID3D11Texture2D> tex; res.As(&tex);
				D3D11_BOX box{ (UINT)(c_.wx - ox), (UINT)(c_.wy - oy), 0, (UINT)(c_.wx - ox + c_.ww), (UINT)(c_.wy - oy + c_.wh), 1 };
				ctx_->CopySubresourceRegion(staging.Get(), 0, 0, 0, 0, tex.Get(), 0, &box);
				dup_->ReleaseFrame(); res.Reset();
				D3D11_MAPPED_SUBRESOURCE m;
				if (SUCCEEDED(ctx_->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &m))) {
					const uint8_t *src[1] = { (const uint8_t *)m.pData }; int ss[1] = { (int)m.RowPitch };
					av_frame_make_writable(fr);
					sws_scale(sws, src, ss, 0, c_.wh, fr->data, fr->linesize);
					ctx_->Unmap(staging.Get(), 0);
					fr->pts = pts++; fr->pict_type = net_.TakeKeyReq() ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
					if (avcodec_send_frame(e, fr) >= 0)
						while (avcodec_receive_packet(e, pk) == 0) { net_.SendVideo(pk->data, pk->size, fid++, (pk->flags & AV_PKT_FLAG_KEY) != 0); av_packet_unref(pk); }
				}
			} else { dup_->ReleaseFrame(); }
		}
		sws_freeContext(sws); av_packet_free(&pk); av_frame_free(&fr); avcodec_free_context(&e);
		dup_.Reset(); out1_.Reset(); ctx_.Reset(); dev_.Reset();
	}
	Cfg c_; Net &net_; std::thread th_; std::atomic<bool> run_{ false };
	ComPtr<ID3D11Device> dev_; ComPtr<ID3D11DeviceContext> ctx_; ComPtr<IDXGIOutput1> out1_; ComPtr<IDXGIOutputDuplication> dup_;
};

// ---------------- OpenVR device ----------------
class Display : public vr::IVRDisplayComponent {
public:
	explicit Display(const Cfg &c) : c_(c) {}
	bool IsDisplayOnDesktop() override { return true; }
	bool IsDisplayRealDisplay() override { return false; }
	void GetRecommendedRenderTargetSize(uint32_t *w, uint32_t *h) override { *w = c_.rw; *h = c_.rh; }
	void GetEyeOutputViewport(vr::EVREye e, uint32_t *x, uint32_t *y, uint32_t *w, uint32_t *h) override {
		*y = 0; *w = c_.ww / 2; *h = c_.wh; *x = (e == vr::Eye_Left) ? 0 : c_.ww / 2;
	}
	void GetProjectionRaw(vr::EVREye, float *l, float *r, float *t, float *b) override { *l = -1.f; *r = 1.f; *t = -1.f; *b = 1.f; }
	vr::DistortionCoordinates_t ComputeDistortion(vr::EVREye, float u, float v) override {
		vr::DistortionCoordinates_t d{};
		d.rfRed[0] = d.rfGreen[0] = d.rfBlue[0] = u; d.rfRed[1] = d.rfGreen[1] = d.rfBlue[1] = v; return d;
	}
	void GetWindowBounds(int32_t *x, int32_t *y, uint32_t *w, uint32_t *h) override { *x = c_.wx; *y = c_.wy; *w = c_.ww; *h = c_.wh; }
	bool ComputeInverseDistortion(vr::HmdVector2_t *, vr::EVREye, uint32_t, float, float) override { return false; }
private:
	Cfg c_;
};

class Hmd : public vr::ITrackedDeviceServerDriver {
public:
	Hmd(const Cfg &c, Net &n) : disp_(c), net_(n) {}
	vr::EVRInitError Activate(uint32_t id) override {
		idx_ = id; active_ = true;
		auto ct = vr::VRProperties()->TrackedDeviceToPropertyContainer(id);
		vr::VRProperties()->SetStringProperty(ct, vr::Prop_ModelNumber_String, "IVRClone-Phone");
		vr::VRProperties()->SetFloatProperty(ct, vr::Prop_UserIpdMeters_Float, vr::VRSettings()->GetFloat(vr::k_pch_SteamVR_Section, vr::k_pch_SteamVR_IPD_Float));
		vr::VRProperties()->SetFloatProperty(ct, vr::Prop_DisplayFrequency_Float, 60.f);
		vr::VRProperties()->SetFloatProperty(ct, vr::Prop_UserHeadToEyeDepthMeters_Float, 0.f);
		vr::VRProperties()->SetFloatProperty(ct, vr::Prop_SecondsFromVsyncToPhotons_Float, 0.05f);
		vr::VRProperties()->SetBoolProperty(ct, vr::Prop_IsOnDesktop_Bool, false);
		vr::VRProperties()->SetBoolProperty(ct, vr::Prop_DisplayDebugMode_Bool, true);
		vr::VRProperties()->SetStringProperty(ct, vr::Prop_InputProfilePath_String, "{ivrclone}/input/ivrclone_profile.json");
		vr::VRDriverInput()->CreateBooleanComponent(ct, "/input/system/touch", &h_[0]);
		vr::VRDriverInput()->CreateBooleanComponent(ct, "/input/system/click", &h_[1]);
		th_ = std::thread([this] {
			while (active_) { vr::VRServerDriverHost()->TrackedDevicePoseUpdated(idx_, GetPose(), sizeof(vr::DriverPose_t)); std::this_thread::sleep_for(std::chrono::milliseconds(4)); }
		});
		return vr::VRInitError_None;
	}
	void Deactivate() override { if (active_.exchange(false)) th_.join(); idx_ = vr::k_unTrackedDeviceIndexInvalid; }
	void EnterStandby() override {}
	void *GetComponent(const char *n) override { return strcmp(n, vr::IVRDisplayComponent_Version) == 0 ? &disp_ : nullptr; }
	void DebugRequest(const char *, char *b, uint32_t sz) override { if (sz >= 1) b[0] = 0; }
	vr::DriverPose_t GetPose() override {
		vr::DriverPose_t p = { 0 };
		p.qWorldFromDriverRotation.w = 1.f; p.qDriverFromHeadRotation.w = 1.f; p.qRotation.w = 1.f;
		float q[4], v[3];
		if (net_.GetPose(q, v)) { p.qRotation.w = q[0]; p.qRotation.x = q[1]; p.qRotation.y = q[2]; p.qRotation.z = q[3]; p.vecPosition[0] = v[0]; p.vecPosition[1] = v[1]; p.vecPosition[2] = v[2]; }
		else p.vecPosition[1] = 1.6;
		p.poseIsValid = true; p.deviceIsConnected = true; p.result = vr::TrackingResult_Running_OK; p.shouldApplyHeadModel = false;
		return p;
	}
	const char *Serial() { return "IVRCLONE-0001"; }
private:
	Display disp_; Net &net_; std::atomic<bool> active_{ false }; std::atomic<uint32_t> idx_{ vr::k_unTrackedDeviceIndexInvalid };
	std::thread th_; vr::VRInputComponentHandle_t h_[2]{};
};

class Provider : public vr::IServerTrackedDeviceProvider {
public:
	vr::EVRInitError Init(vr::IVRDriverContext *ctx) override {
		VR_INIT_SERVER_DRIVER_CONTEXT(ctx);
		auto gi = [](const char *s, const char *k, int d) { int v = vr::VRSettings()->GetInt32(s, k); return v > 0 ? v : d; };
		Cfg c{};
		c.wx = vr::VRSettings()->GetInt32("ivrclone_display", "window_x"); c.wy = vr::VRSettings()->GetInt32("ivrclone_display", "window_y");
		c.ww = gi("ivrclone_display", "window_width", 1792) & ~1; c.wh = gi("ivrclone_display", "window_height", 828) & ~1;
		c.rw = gi("ivrclone_display", "render_width", 1344); c.rh = gi("ivrclone_display", "render_height", 1242);
		c.port = gi("driver_ivrclone", "port", 9944); c.mbps = gi("driver_ivrclone", "bitrate_mbps", 30); c.fps = gi("driver_ivrclone", "fps", 60);
		if (!net_.Start(c.port)) return vr::VRInitError_Driver_Failed;
		hmd_ = std::make_unique<Hmd>(c, net_);
		if (!vr::VRServerDriverHost()->TrackedDeviceAdded(hmd_->Serial(), vr::TrackedDeviceClass_HMD, hmd_.get())) return vr::VRInitError_Driver_Unknown;
		streamer_ = std::make_unique<Streamer>(c, net_); streamer_->Start();
		Log("ivrclone: started, udp port %d, %dx%d", c.port, c.ww, c.wh);
		return vr::VRInitError_None;
	}
	const char *const *GetInterfaceVersions() override { return vr::k_InterfaceVersions; }
	void RunFrame() override {}
	bool ShouldBlockStandbyMode() override { return false; }
	void EnterStandby() override {}
	void LeaveStandby() override {}
	void Cleanup() override { if (streamer_) streamer_->Stop(); streamer_.reset(); net_.Stop(); hmd_.reset(); }
private:
	Net net_; std::unique_ptr<Hmd> hmd_; std::unique_ptr<Streamer> streamer_;
};
static Provider g_provider;

extern "C" __declspec(dllexport) void *HmdDriverFactory(const char *name, int *rc) {
	if (strcmp(vr::IServerTrackedDeviceProvider_Version, name) == 0) return &g_provider;
	if (rc) *rc = vr::VRInitError_Init_InterfaceNotFound;
	return nullptr;
}
