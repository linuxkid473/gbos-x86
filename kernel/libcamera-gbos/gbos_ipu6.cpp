/* SPDX-License-Identifier: LGPL-2.1-or-later */
/*
 * gbOS IPU6 cameras for Google's Android libcamera HAL (camera.libcamera_hal_base.so, loaded by
 * the vendor's ICameraProvider/legacy/0 service, which dlopen()s every .so in
 * /vendor/lib64/libcamera/pipeline). Written against the headers of AOSP external/libcamera
 * android17-release; structure as gbos_test.cpp (the test camera that proved the plugin path).
 *
 * The sensor, its auto exposure, white balance and focus, and the conversion of raw frames to
 * a picture stay in the ipu6-loopback bridge, a separate process (kernel/ipu6-loopback.c). With
 * the output "channel:<camera id>" it hands each converted frame to this plugin over the frame
 * channel (kernel/ipu6-channel.h): a picture in shared memory plus the frame's exposure and
 * timestamp. The plugin turns that picture into every stream the app asks for (NV12 at any
 * size up to the bridge's, centre-cropped to the stream's aspect), so one camera serves
 * preview, video and stills at once, which the single-format v4l2loopback route could not.
 * Keeping the sensor work out of this process also means a bridge failure never takes the camera
 * service down: the plugin just waits for the bridge to come back.
 *
 * Cameras: INTERNAL "camera0", the front OV5678 (RGB-IR), and "camera1", the rear OV8856, as
 * Google's camera_hal.yaml names them (camera0 front, camera1 back, rotation 0). Each is registered
 * only when its bridge's channel exists, so CAMERA_LIBCAMERA=1 (rear only; the front stays on the
 * USB HAL) and CAMERA_LIBCAMERA=both use the same plugin. Internal only: an external camera crashes
 * Google's adapter (boot-16, see gbos_test.cpp).
 *
 * Sizes: CameraX in Google's camera app takes only its video qualities when there are no encoder
 * profiles (SD 640x480, HD 1280x720, FHD 1920x1080; boot-17/18), and all three are listed.
 *
 * Frame channel v2 (2026-11-29, ipu6-channel.h; Intel's IPU6 HAL through ipu6hal_feeder): at
 * registration each channel is probed for what its camera can do (largest preview, still size,
 * focus motor, exposure and ISO ranges); a v1 bridge (ipu6-loopback) answers with its v1 hello and
 * the camera keeps the v1 behaviour (YUYV 1920x1440, no controls). On a v2 channel the plugin
 * - tells the bridge its streams (the preview aspect picks the bridge's output; a stream above the
 *   largest preview is a still stream) and takes NV12 slots (no YUYV round trip);
 * - serves a request with a still-stream buffer from a still capture (full sensor size: rear
 *   3264x2448, front 2560x1920), asked for when the request reaches the head of the queue;
 *   requests complete in order, so the preview waits for that one frame; without a still within
 *   2.5 s the request is filled from the preview;
 * - forwards the app's controls (AE mode/lock, manual exposure and ISO, EV, AWB mode/lock, AF mode,
 *   trigger and region, frame rate) and reports the bridge's per-frame ISO, frame duration, AE/AF/AWB
 *   states and focus distance. Google's adapter takes AF modes and a tap-to-focus region only from
 *   a camera with a LensFocusDistance control (the rear), and fixes the EV range at 0 (no app sends
 *   exposure compensation through it; ExposureValue is still forwarded for other clients).
 */

#include <algorithm>
#include <atomic>
#include <dlfcn.h>
#include <elf.h>
#include <link.h>
#include <cmath>
#include <deque>
#include <errno.h>
#include <fstream>
#include <linux/dma-buf.h>
#include <map>
#include <memory>
#include <poll.h>
#include <set>
#include <sstream>
#include <stdint.h>
#include <string.h>
#include <string>
#include <typeinfo>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

#include <libcamera/base/event_notifier.h>
#include <libcamera/base/log.h>
#include <libcamera/base/timer.h>
#include <libcamera/control_ids.h>
#include <libcamera/controls.h>
#include <libcamera/formats.h>
#include <libcamera/property_ids.h>
#include <libcamera/request.h>
#include <libcamera/stream.h>

#include "libcamera/internal/camera.h"
#include "libcamera/internal/dma_heaps.h"
#include "libcamera/internal/formats.h"
#include "libcamera/internal/framebuffer.h"
#include "libcamera/internal/mapped_framebuffer.h"
#include "libcamera/internal/pipeline_handler.h"

#include "../ipu6-channel.h"
#include "gbos_convert.h"

/*
 * Google's HAL hands us gralloc buffers as HALFrameBuffer (src/android/hal_framebuffer.h: a
 * FrameBuffer plus its buffer_handle_t), and its minigbm buffer manager knows their real row
 * strides; both are exported by camera.libcamera_hal_base.so. Declared here as there (the AOSP
 * headers need Android's cutils/hardware headers, which the NDK lacks); only the layout and the
 * mangled names matter. A buffer is recognised by its type name, so no typeinfo of ours is
 * compared with the vendor's.
 */
struct native_handle;
typedef const native_handle *buffer_handle_t;

namespace crosLibcamera {
class CameraBufferManager
{
public:
	static size_t GetPlaneStride(buffer_handle_t buffer, size_t plane);
};
} /* namespace crosLibcamera */

class HALFrameBuffer final : public libcamera::FrameBuffer
{
public:
	buffer_handle_t handle() const { return handle_; }

private:
	HALFrameBuffer() = delete;
	buffer_handle_t handle_;
};

namespace libcamera {
void gbosEvLog(bool warn, const std::string &msg);
}
#define GBOS_EV_LOG(warn, msg) do { std::ostringstream o_; o_ << msg; libcamera::gbosEvLog(warn, o_.str()); } while (0)
#include "gbos_ev_hook.h"

namespace libcamera {

LOG_DEFINE_CATEGORY(GbosIpu6)

void gbosEvLog(bool warn, const std::string &msg)
{
	if (warn)
		LOG(GbosIpu6, Warning) << msg;
	else
		LOG(GbosIpu6, Info) << msg;
}

namespace {

using namespace gbos_ev;

/* The app's ANDROID_CONTROL_AE_EXPOSURE_COMPENSATION of a request made by Google's adapter. */
bool requestEv(const Request *request, int32_t *ev)
{
	if (!gAddEntry || !request->cookie())
		return false;
	const CameraMetadata *settings = reinterpret_cast<const CameraMetadata *>(
		reinterpret_cast<const uint8_t *>(request->cookie()) + kSettingsOffset);
	camera_metadata_ro_entry e{};
	if (!settings->getEntry(kTagAeExposureCompensation, &e) || e.count != 1 || !e.data.i32)
		return false;
	*ev = std::clamp(e.data.i32[0], kEvMin, kEvMax);
	return true;
}

} /* namespace */

namespace {

/* What the libcamera-mode bridge build delivers (installer/bin/1920x1440/): both sensors are 4:3. */
const Size kMaxSize{ 1920, 1440 };
/* Listed sizes up to the preview maximum (the HAL adds camera3Resolutions below the maximum). */
const Size kSizes[] = {
	{ 640, 480 }, { 1280, 720 }, { 1280, 960 }, { 1440, 1080 }, { 1920, 1080 }, { 1920, 1440 },
};
/* Still-capture timeout before a still request is filled from the preview. */
constexpr int kStillTimeoutMs = 2500;
constexpr unsigned int kBufferCount = 4;
constexpr int64_t kFrameDurationUs = 33333;
/* Preview + YUV analysis + video + the HAL's internal still stream for JPEG. */
constexpr unsigned int kMaxStreams = 4;

bool sizeOk(const Size &s, const Size &max)
{
	return s.width >= 2 && s.height >= 2 && !(s.width & 1) && !(s.height & 1) &&
	       s.width <= max.width && s.height <= max.height;
}

int abstractAddress(const std::string &id, struct sockaddr_un *a)
{
	*a = {};
	a->sun_family = AF_UNIX;
	int n = snprintf(a->sun_path + 1, sizeof(a->sun_path) - 1, "%s%s", IPU6_CHANNEL_PREFIX, id.c_str());
	return (int)(offsetof(struct sockaddr_un, sun_path) + 1 + n);
}

/* What a camera can do, from the channel's probe (v1 bridges: these defaults). */
struct Caps {
	bool v2 = false;
	Size maxPreview = kMaxSize;
	Size maxStill;			/* 0x0: none */
	bool af = false;
	float minFocus = 0;
	int32_t expMin = 100, expMax = 66666;
	float isoMin = 100, isoMax = 1600;
	uint32_t rotation = 0;
};

/* Asks the bridge for its capabilities (a v2 probe: no camera start). A v1 bridge sends its v1 hello. */
Caps probe(const std::string &id)
{
	Caps c;
	struct sockaddr_un a;
	socklen_t len = abstractAddress(id, &a);
	int s = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
	if (s < 0)
		return c;
	if (::connect(s, reinterpret_cast<sockaddr *>(&a), len)) {
		close(s);
		return c;
	}
	ipu6_channel_request r{};
	r.magic = IPU6_CHANNEL_REQUEST_MAGIC;
	r.version = IPU6_CHANNEL_VERSION_2;
	r.flags = IPU6_CHANNEL_REQ_PROBE;
	send(s, &r, sizeof(r), MSG_NOSIGNAL);
	struct pollfd p = { s, POLLIN, 0 };
	ipu6_channel_hello2 h{};
	char control[CMSG_SPACE(sizeof(int))] = {};
	struct iovec iov = { &h, sizeof(h) };
	struct msghdr m = {};
	m.msg_iov = &iov;
	m.msg_iovlen = 1;
	m.msg_control = control;
	m.msg_controllen = sizeof(control);
	ssize_t got = poll(&p, 1, 2000) == 1 ? recvmsg(s, &m, MSG_CMSG_CLOEXEC) : -1;
	for (cmsghdr *cm = CMSG_FIRSTHDR(&m); got > 0 && cm; cm = CMSG_NXTHDR(&m, cm))
		if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
			int fd;
			memcpy(&fd, CMSG_DATA(cm), sizeof(int));
			close(fd);
		}
	close(s);
	if (got == (ssize_t)sizeof(h) && h.base.magic == IPU6_CHANNEL_MAGIC &&
	    h.base.version == IPU6_CHANNEL_VERSION_2 && h.max_width >= 2 && h.max_height >= 2) {
		c.v2 = true;
		c.maxPreview = Size(h.max_width & ~1u, h.max_height & ~1u);
		if (h.max_still_width > h.max_width || h.max_still_height > h.max_height)
			c.maxStill = Size(h.max_still_width & ~1u, h.max_still_height & ~1u);
		c.af = (h.caps & IPU6_CHANNEL_CAP_AF) && h.min_focus_dioptres > 0;
		c.minFocus = h.min_focus_dioptres;
		if (h.exposure_max_us > h.exposure_min_us && h.exposure_min_us > 0) {
			c.expMin = h.exposure_min_us;
			c.expMax = h.exposure_max_us;
		}
		if (h.iso_max > h.iso_min && h.iso_min > 0) {
			c.isoMin = h.iso_min;
			c.isoMax = h.iso_max;
		}
		c.rotation = h.rotation;
	}
	return c;
}

/* The bridge listens on "\0gbos-camera:<id>"; /proc/net/unix lists it as "@gbos-camera:<id>". */
bool channelListening(const std::string &id)
{
	std::ifstream f("/proc/net/unix");
	std::string line, want = "@" IPU6_CHANNEL_PREFIX + id;

	while (std::getline(f, line)) {
		size_t at = line.rfind(' ');
		if (at != std::string::npos && line.compare(at + 1, std::string::npos, want) == 0)
			return true;
	}
	return false;
}

struct CameraInfo {
	const char *id;
	int location;
	const char *model;
};

/*
 * Registration order sets the HAL's internal ids (0, 1, ... as registered; camera_hal_manager.cpp).
 * Google's adapter published the only camera, the back test camera, as device@1.0/legacy/1
 * (boot-17), so its public ids follow the facing or the yaml name rather than that order. The
 * USB provider has no cameras when both are here (CAMERA_LIBCAMERA=both), so nothing can clash.
 */
const CameraInfo kCameras[] = {
	{ "camera0", properties::CameraLocationFront, "OV5678 (gbOS IPU6)" },
	{ "camera1", properties::CameraLocationBack, "OV8856 (gbOS IPU6)" },
};

} /* namespace */

class GbosIpu6CameraData : public Camera::Private
{
public:
	GbosIpu6CameraData(PipelineHandler *pipe, const CameraInfo &info, const Caps &caps)
		: Camera::Private(pipe), id_(info.id), caps_(caps), streams_(kMaxStreams)
	{
		max_ = caps.maxPreview;
		if (caps.maxStill.width)
			max_ = Size(std::max(max_.width, caps.maxStill.width), std::max(max_.height, caps.maxStill.height));
		properties_.set(properties::Location, info.location);
		properties_.set(properties::Rotation, 0);	/* as camera_hal.yaml; the bridge applies CAMERA_REAR_ROTATION */
		properties_.set(properties::Model, info.model);
		properties_.set(properties::PixelArraySize, max_);
		properties_.set(properties::PixelArrayActiveAreas, { Rectangle(max_) });

		/*
		 * As gbos_test.cpp: Google's HAL claims FULL (so MANUAL_SENSOR) for every libcamera
		 * camera and needs an ExposureTime range. A v1 bridge runs its own AE and takes no
		 * controls; on a v2 channel the controls below reach the bridge (every control the
		 * adapter sets must be listed, or the request's ControlList refuses it).
		 */
		ControlInfoMap::Map controls;
		controls[&controls::FrameDurationLimits] = caps.v2 ?
			ControlInfo(int64_t(33333), int64_t(66666), int64_t(33333)) :
			ControlInfo(kFrameDurationUs, kFrameDurationUs, kFrameDurationUs);
		controls[&controls::ExposureTime] = ControlInfo(caps.expMin, caps.expMax, 33333);
		if (caps.v2) {
			controls[&controls::AnalogueGain] = ControlInfo(caps.isoMin, caps.isoMax, caps.isoMin);
			controls[&controls::FrameDuration] = ControlInfo(int64_t(33333), int64_t(66666), int64_t(33333));
			controls[&controls::draft::AeMode] = ControlInfo(0, 1, 1);
			controls[&controls::AeLocked] = ControlInfo(false, true, false);
			controls[&controls::AwbLocked] = ControlInfo(false, true, false);
			controls[&controls::AwbMode] = ControlInfo(uint8_t(0), uint8_t(8), uint8_t(1));
			controls[&controls::ExposureValue] = ControlInfo(-2.0f, 2.0f, 0.0f);
			controls[&controls::draft::AePrecaptureTrigger] = ControlInfo(0, 2, 0);
			controls[&controls::AfMode] = ControlInfo(0, 4, caps.af ? 4 : 0);
			controls[&controls::AfTrigger] = ControlInfo(0, 2, 0);
			if (caps.af) {
				/* max = the minimum focus distance in dioptres: the adapter then offers AF. */
				controls[&controls::draft::LensFocusDistance] = ControlInfo(0.0f, caps.minFocus, 0.0f);
				controls[&controls::AfWindows] = ControlInfo(Rectangle{}, Rectangle(max_), Rectangle{});
			}
		}
		acceptIgnoredControls(controls);
		controlInfo_ = ControlInfoMap(std::move(controls), controls::controls);
	}

	/*
	 * Google's Android adapter (camera_device.cpp) sets these on every request whenever
	 * Android's request carries the key, declared or not, and libcamera logs each rejected
	 * one as an error: 14 lines per frame, ~7,400 per boot on the Latitude 7320 (NVMe
	 * boot-1), pushing real lines out of the rotated logs. Declared here and ignored
	 * (takeControls reads only what the bridge takes), with values that keep what the
	 * adapter advertises unchanged (camera_capabilities.cpp): ScalerCrop min = max = the
	 * full frame (max digital zoom stays 1.0; the crop template becomes the full frame
	 * instead of 0,0,0,0), and single-value lists for the four controls it turns into mode
	 * lists (test pattern OFF, 3A AUTO, face detection OFF, noise reduction OFF: as when
	 * undeclared). The others are not read by the capability code.
	 */
	void acceptIgnoredControls(ControlInfoMap::Map &controls)
	{
		auto one = [](ControlValue v) {
			return ControlInfo(Span<const ControlValue>(&v, 1), v);
		};
		controls[&controls::ScalerCrop] = ControlInfo(Rectangle(max_), Rectangle(max_), Rectangle(max_));
		controls[&controls::Mode3A] = one(ControlValue(static_cast<uint8_t>(controls::Mode3AAuto)));
		controls[&controls::draft::TestPatternMode] = one(ControlValue(int32_t(controls::draft::TestPatternModeOff)));
		controls[&controls::draft::FaceDetectMode] = one(ControlValue(int32_t(controls::draft::FaceDetectModeOff)));
		controls[&controls::draft::NoiseReductionMode] = one(ControlValue(int32_t(controls::draft::NoiseReductionModeOff)));
		controls[&controls::draft::AeAntiBandingMode] = ControlInfo(int32_t(0), int32_t(3), int32_t(3));
		controls[&controls::draft::ColorCorrectionMode] = ControlInfo(int32_t(0), int32_t(2), int32_t(1));
		controls[&controls::draft::ColorCorrectionGains] = ControlInfo(0.0f, 32.0f, 1.0f);
		controls[&controls::ColourCorrectionMatrix] = ControlInfo(-16.0f, 16.0f, 0.0f);
		controls[&controls::draft::TonemapMode] = ControlInfo(int32_t(0), int32_t(4), int32_t(1));
		controls[&controls::draft::TonemapCurveRed] = ControlInfo(0.0f, 1.0f, 0.0f);
		controls[&controls::draft::TonemapCurveGreen] = ControlInfo(0.0f, 1.0f, 0.0f);
		controls[&controls::draft::TonemapCurveBlue] = ControlInfo(0.0f, 1.0f, 0.0f);
		controls[&controls::draft::EdgeMode] = ControlInfo(int32_t(0), int32_t(3), int32_t(1));
	}

	~GbosIpu6CameraData()
	{
		disconnect();
	}

	int connect();
	void disconnect();
	bool isStill(const Stream *stream) const;
	void sendControls(bool all);

	std::string id_;
	Caps caps_;
	Size max_;			/* largest listed size: the preview's, or the still's */
	std::vector<Stream> streams_;
	unsigned int nstreams_ = 0;
	Size previewNeed_, stillNeed_;	/* configured: largest non-still stream, largest still stream */
	bool running_ = false;

	int sock_ = -1;
	const uint8_t *map_ = nullptr;
	size_t mapBytes_ = 0;
	ipu6_channel_hello hello_{};
	bool v2_ = false;		/* this connection */
	ipu6_channel_hello2 hello2_{};

	/* The app's controls as last seen, and as last sent to the bridge. */
	ipu6_channel_control want_{}, sent_{};
	uint32_t afTriggerId_ = 0;
	bool pendingTrigger_ = false;

	/* Still capture for the request at the head of the queue. */
	uint32_t stillCookie_ = 0;	/* 0: none asked */
	uint32_t nextCookie_ = 1;
	std::unique_ptr<Timer> stillTimer_;
	bool haveLast_ = false;
	ipu6_channel_frame2 last_{};	/* latest preview frame (fallback source) */
	uint8_t lastAfState_ = 0;
	std::unique_ptr<EventNotifier> notifier_;
	std::unique_ptr<Timer> retry_;
	std::deque<Request *> pending_;
	uint64_t frames_ = 0, dropped_ = 0;
};

/* A stream above the largest preview is served from still captures (v2 bridges with a still). */
bool GbosIpu6CameraData::isStill(const Stream *stream) const
{
	const Size size = stream->configuration().size;
	return v2_ && (hello2_.caps & IPU6_CHANNEL_CAP_STILL) &&
	       (size.width > caps_.maxPreview.width || size.height > caps_.maxPreview.height);
}

/* Connect to the bridge and map its pictures. 0, or -errno (the caller retries). */
int GbosIpu6CameraData::connect()
{
	struct sockaddr_un a;
	socklen_t len = abstractAddress(id_, &a);

	int s = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
	if (s < 0)
		return -errno;
	if (::connect(s, reinterpret_cast<sockaddr *>(&a), len)) {
		int e = -errno;
		close(s);
		return e;
	}
	/* v2: say what the streams need first (a v1 bridge reads and ignores it). */
	if (caps_.v2) {
		ipu6_channel_request r{};
		r.magic = IPU6_CHANNEL_REQUEST_MAGIC;
		r.version = IPU6_CHANNEL_VERSION_2;
		r.flags = IPU6_CHANNEL_REQ_NV12;
		r.width = previewNeed_.width;
		r.height = previewNeed_.height;
		r.still_width = stillNeed_.width;
		r.still_height = stillNeed_.height;
		send(s, &r, sizeof(r), MSG_NOSIGNAL);
	}
	/* The hello comes at once (the bridge accepts within a frame or a second when stopped). */
	struct pollfd p = { s, POLLIN, 0 };
	if (poll(&p, 1, 2000) != 1) {
		close(s);
		return -ETIMEDOUT;
	}
	ipu6_channel_hello2 h2{};
	ipu6_channel_hello &h = h2.base;
	char control[CMSG_SPACE(sizeof(int))] = {};
	struct iovec iov = { &h2, sizeof(h2) };
	struct msghdr m = {};
	m.msg_iov = &iov;
	m.msg_iovlen = 1;
	m.msg_control = control;
	m.msg_controllen = sizeof(control);
	ssize_t got = recvmsg(s, &m, MSG_CMSG_CLOEXEC);
	int memfd = -1;
	for (cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c))
		if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS)
			memcpy(&memfd, CMSG_DATA(c), sizeof(int));
	bool v2 = got == (ssize_t)sizeof(h2) && h.version == IPU6_CHANNEL_VERSION_2;
	bool nv12 = v2 && h2.format == IPU6_CHANNEL_FMT_NV12;
	uint64_t need = (uint64_t)h.header_bytes + (uint64_t)h.slots * h.slot_bytes;
	uint64_t picture = nv12 ? (uint64_t)h2.stride * h.height * 3 / 2 : (uint64_t)h.width * h.height * 2;
	bool stillOk = !v2 || !(h2.caps & IPU6_CHANNEL_CAP_STILL) ||
		(h2.still_width >= 2 && h2.still_height >= 2 && h2.still_stride >= h2.still_width &&
		 h2.still_offset + (uint64_t)h2.still_stride * h2.still_height * 3 / 2 <= h.map_bytes);
	if ((got != (ssize_t)sizeof(h) && !v2) || memfd < 0 || h.magic != IPU6_CHANNEL_MAGIC ||
	    h.version != (v2 ? IPU6_CHANNEL_VERSION_2 : IPU6_CHANNEL_VERSION) || h.slots != IPU6_CHANNEL_SLOTS ||
	    h.width < 2 || h.height < 2 || (h.width & 1) || h.header_bytes < sizeof(ipu6_channel_shared) ||
	    (v2 && h2.format != IPU6_CHANNEL_FMT_NV12 && h2.format != IPU6_CHANNEL_FMT_YUYV) ||
	    (nv12 && h2.stride < h.width) || h.slot_bytes < picture || need > h.map_bytes || !stillOk) {
		LOG(GbosIpu6, Error) << id_ << ": bad frame channel hello";
		if (memfd >= 0)
			close(memfd);
		close(s);
		return -EPROTO;
	}
	void *map = mmap(nullptr, h.map_bytes, PROT_READ, MAP_SHARED, memfd, 0);
	close(memfd);
	if (map == MAP_FAILED) {
		int e = -errno;
		close(s);
		return e;
	}
	sock_ = s;
	map_ = static_cast<const uint8_t *>(map);
	mapBytes_ = h.map_bytes;
	hello_ = h;
	v2_ = v2;
	hello2_ = v2 ? h2 : ipu6_channel_hello2{};
	stillCookie_ = 0;
	haveLast_ = false;
	LOG(GbosIpu6, Info) << id_ << ": frame channel connected (v" << (v2 ? 2 : 1) << "), " << h.width
			    << "x" << h.height << (nv12 ? " NV12" : " YUYV")
			    << (v2 && (h2.caps & IPU6_CHANNEL_CAP_STILL) ?
				" + still " + std::to_string(h2.still_width) + "x" + std::to_string(h2.still_height) : "");
	if (v2)
		sendControls(true);
	return 0;
}

/* The app's controls that changed since the last message (all: everything, after a connect). */
void GbosIpu6CameraData::sendControls(bool all)
{
	if (sock_ < 0 || !v2_ || !(hello2_.caps & IPU6_CHANNEL_CAP_CONTROLS))
		return;
	ipu6_channel_control k = want_;
	k.magic = IPU6_CHANNEL_CONTROL_MAGIC;
	k.set = 0;
	const ipu6_channel_control &w = want_, &o = sent_;
	if (all || w.ae_mode != o.ae_mode || w.exposure_us != o.exposure_us || w.iso != o.iso)
		k.set |= IPU6_CHANNEL_CTL_AE;
	if (all || w.ae_lock != o.ae_lock)
		k.set |= IPU6_CHANNEL_CTL_AE_LOCK;
	if (all || w.awb_mode != o.awb_mode)
		k.set |= IPU6_CHANNEL_CTL_AWB;
	if (all || w.awb_lock != o.awb_lock)
		k.set |= IPU6_CHANNEL_CTL_AWB_LOCK;
	if (caps_.af && (all || w.af_mode != o.af_mode || w.focus_distance != o.focus_distance))
		k.set |= IPU6_CHANNEL_CTL_AF_MODE;
	if (caps_.af && (all || memcmp(w.region, o.region, sizeof(w.region))))
		k.set |= IPU6_CHANNEL_CTL_AF_REGION;
	if (all || w.ev != o.ev)
		k.set |= IPU6_CHANNEL_CTL_EV;
	if (all || w.frame_duration_min_us != o.frame_duration_min_us ||
	    w.frame_duration_max_us != o.frame_duration_max_us)
		k.set |= IPU6_CHANNEL_CTL_FPS;
	if (pendingTrigger_ && caps_.af) {
		k.set |= IPU6_CHANNEL_CTL_AF_TRIGGER;
		pendingTrigger_ = false;
	}
	if (!k.set)
		return;
	if (send(sock_, &k, sizeof(k), MSG_DONTWAIT | MSG_NOSIGNAL) == (ssize_t)sizeof(k))
		sent_ = want_;
}

void GbosIpu6CameraData::disconnect()
{
	notifier_.reset();
	if (map_)
		munmap(const_cast<uint8_t *>(map_), mapBytes_);
	map_ = nullptr;
	if (sock_ >= 0)
		close(sock_);
	sock_ = -1;
}

class GbosIpu6CameraConfiguration : public CameraConfiguration
{
public:
	GbosIpu6CameraConfiguration(Size max)
		: max_(max)
	{
	}

	Size max_;

	Status validate() override
	{
		if (config_.empty())
			return Invalid;
		Status status = Valid;
		if (config_.size() > kMaxStreams) {
			config_.resize(kMaxStreams);
			status = Adjusted;
		}
		for (StreamConfiguration &cfg : config_) {
			if (!sizeOk(cfg.size, max_)) {
				Size s = cfg.size.boundedTo(max_);
				s.width &= ~1u;
				s.height &= ~1u;
				cfg.size = sizeOk(s, max_) ? s : max_;
				status = Adjusted;
			}
			/*
			 * Google's HAL asks for its JPEG source as an MJPEG StillCapture stream
			 * (buildStreamConfigsNoMap) and treats any Adjusted result as a failure
			 * (boot-21: "Set of requested inputs/outputs not supported by HAL"), yet its
			 * encoder and thumbnailer read NV12, in YCbCr_420_888 buffers it allocates
			 * itself. So MJPEG becomes NV12 without reporting an adjustment.
			 */
			if (cfg.pixelFormat == formats::MJPEG) {
				cfg.pixelFormat = formats::NV12;
			} else if (cfg.pixelFormat != formats::NV12) {
				cfg.pixelFormat = formats::NV12;
				status = Adjusted;
			}
			const PixelFormatInfo &info = PixelFormatInfo::info(cfg.pixelFormat);
			cfg.stride = info.stride(cfg.size.width, 0, 1);
			cfg.frameSize = info.frameSize(cfg.size, 1);
			cfg.bufferCount = kBufferCount;
		}
		return status;
	}
};

class PipelineHandlerGbosIpu6 : public PipelineHandler
{
public:
	PipelineHandlerGbosIpu6(CameraManager *manager)
		: PipelineHandler(manager)
	{
	}

	std::unique_ptr<CameraConfiguration>
	generateConfiguration(Camera *camera, Span<const StreamRole> roles) override;
	int configure(Camera *camera, CameraConfiguration *config) override;
	int exportFrameBuffers(Camera *camera, Stream *stream,
			       std::vector<std::unique_ptr<FrameBuffer>> *buffers) override;
	int start(Camera *camera, const ControlList *controls) override;
	void stopDevice(Camera *camera) override;
	int queueRequestDevice(Camera *camera, Request *request) override;
	bool match(DeviceEnumerator *enumerator) override;

private:
	GbosIpu6CameraData *cameraData(Camera *camera)
	{
		return static_cast<GbosIpu6CameraData *>(camera->_d());
	}
	void tryConnect(GbosIpu6CameraData *data);
	void channelReadable(GbosIpu6CameraData *data);
	void lostChannel(GbosIpu6CameraData *data, const char *why);
	void completeFrame(GbosIpu6CameraData *data, Request *request, const ipu6_channel_frame2 &f,
			   bool still);
	void stillTimeout(GbosIpu6CameraData *data);
	void serveHead(GbosIpu6CameraData *data, const ipu6_channel_frame2 *f);

	static bool created_;
	std::unique_ptr<DmaHeap> dmaHeap_;
};

bool PipelineHandlerGbosIpu6::created_ = false;

std::unique_ptr<CameraConfiguration>
PipelineHandlerGbosIpu6::generateConfiguration(Camera *camera, Span<const StreamRole> roles)
{
	GbosIpu6CameraData *data = cameraData(camera);
	auto config = std::make_unique<GbosIpu6CameraConfiguration>(data->max_);

	for (const StreamRole role : roles) {
		if (role == StreamRole::Raw) {
			LOG(GbosIpu6, Error) << "Raw streams are not supported";
			return nullptr;
		}
		std::map<PixelFormat, std::vector<SizeRange>> formats;
		for (const Size &size : kSizes)
			if (sizeOk(size, data->caps_.maxPreview))
				formats[formats::NV12].push_back(SizeRange(size));
		if (data->caps_.maxStill.width) {
			/* The full still and its 16:9 crop (photos in the app's 16:9 mode). */
			const Size st = data->caps_.maxStill;
			formats[formats::NV12].push_back(SizeRange(Size(st.width, (st.width * 9 / 16) & ~1u)));
			formats[formats::NV12].push_back(SizeRange(st));
		}
		StreamConfiguration cfg{ StreamFormats(formats) };
		cfg.pixelFormat = formats::NV12;
		cfg.size = role == StreamRole::StillCapture ? data->max_ :
			   role == StreamRole::VideoRecording ? Size(1920, 1080) : Size(1280, 720);
		cfg.bufferCount = kBufferCount;
		config->addConfiguration(cfg);
	}
	if (!roles.empty() && config->validate() == CameraConfiguration::Invalid)
		return nullptr;
	return config;
}

int PipelineHandlerGbosIpu6::configure(Camera *camera, CameraConfiguration *config)
{
	GbosIpu6CameraData *data = cameraData(camera);

	data->previewNeed_ = Size();
	data->stillNeed_ = Size();
	for (unsigned int i = 0; i < config->size(); i++) {
		config->at(i).setStream(&data->streams_[i]);
		const Size s = config->at(i).size;
		bool still = s.width > data->caps_.maxPreview.width || s.height > data->caps_.maxPreview.height;
		Size &need = still ? data->stillNeed_ : data->previewNeed_;
		if ((uint64_t)s.width * s.height > (uint64_t)need.width * need.height)
			need = s;
		LOG(GbosIpu6, Info) << data->id_ << ": stream " << i << " " << config->at(i).toString()
				    << (still ? " (still)" : "");
	}
	data->nstreams_ = config->size();
	return 0;
}

int PipelineHandlerGbosIpu6::exportFrameBuffers([[maybe_unused]] Camera *camera, Stream *stream,
						std::vector<std::unique_ptr<FrameBuffer>> *buffers)
{
	if (!dmaHeap_)
		dmaHeap_ = std::make_unique<DmaHeap>();
	if (!dmaHeap_->isValid())
		return -ENOBUFS;
	const StreamConfiguration &config = stream->configuration();
	const PixelFormatInfo &info = PixelFormatInfo::info(config.pixelFormat);
	std::vector<unsigned int> planeSizes;
	for (size_t i = 0; i < info.planes.size(); i++)
		planeSizes.push_back(info.planeSize(config.size, i));
	return dmaHeap_->exportBuffers(config.bufferCount, planeSizes, buffers, DmaHeap::Type::System);
}

void PipelineHandlerGbosIpu6::tryConnect(GbosIpu6CameraData *data)
{
	if (!data->running_ || data->sock_ >= 0)
		return;
	int r = data->connect();
	if (r) {
		/* The bridge may be restarting (its supervisor waits 5 s); requests wait meanwhile. */
		if (!data->retry_) {
			data->retry_ = std::make_unique<Timer>();
			data->retry_->timeout.connect(this, [this, data] { tryConnect(data); });
		}
		data->retry_->start(std::chrono::milliseconds(500));
		LOG(GbosIpu6, Debug) << data->id_ << ": frame channel not ready (" << strerror(-r) << "); retrying";
		return;
	}
	data->notifier_ = std::make_unique<EventNotifier>(data->sock_, EventNotifier::Read);
	data->notifier_->activated.connect(this, [this, data] { channelReadable(data); });
}

void PipelineHandlerGbosIpu6::lostChannel(GbosIpu6CameraData *data, const char *why)
{
	LOG(GbosIpu6, Warning) << data->id_ << ": frame channel " << why << "; reconnecting";
	data->disconnect();
	tryConnect(data);
}

void PipelineHandlerGbosIpu6::channelReadable(GbosIpu6CameraData *data)
{
	for (;;) {
		ipu6_channel_frame2 f{};
		ssize_t n = recv(data->sock_, &f, sizeof(f), MSG_DONTWAIT);
		if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
			return;
		if (n <= 0) {
			lostChannel(data, n == 0 ? "closed by the bridge" : "failed");
			return;
		}
		if (n != (ssize_t)(data->v2_ ? sizeof(f) : sizeof(f.base)) || f.base.magic != IPU6_CHANNEL_MAGIC)
			continue;
		if (f.flags & (IPU6_CHANNEL_FRAME_STILL | IPU6_CHANNEL_FRAME_STILL_FAILED)) {
			if (!data->stillCookie_ || f.cookie != data->stillCookie_ || data->pending_.empty())
				continue;	/* late answer to a request that already timed out */
			if (data->stillTimer_)
				data->stillTimer_->stop();
			data->stillCookie_ = 0;
			Request *request = data->pending_.front();
			data->pending_.pop_front();
			if (f.flags & IPU6_CHANNEL_FRAME_STILL) {
				completeFrame(data, request, f, true);
			} else {
				LOG(GbosIpu6, Warning) << data->id_ << ": still failed in the bridge; from the preview";
				completeFrame(data, request, data->last_, false);
			}
			continue;
		}
		if (f.base.slot >= data->hello_.slots)
			continue;
		data->last_ = f;
		data->haveLast_ = true;
		serveHead(data, &f);
	}
}

/* A request needs a still when one of its buffers is on a still stream. */
static bool needsStill(GbosIpu6CameraData *data, Request *request)
{
	for (auto const &[stream, buffer] : request->buffers())
		if (data->isStill(stream))
			return true;
	return false;
}

/* A preview frame arrived (or f null: re-check): complete the head request with it, or ask for its still. */
void PipelineHandlerGbosIpu6::serveHead(GbosIpu6CameraData *data, const ipu6_channel_frame2 *f)
{
	if (data->pending_.empty()) {
		if (f)
			data->dropped_++;	/* no request queued: the app is behind; take the next frame */
		return;
	}
	Request *request = data->pending_.front();
	if (needsStill(data, request)) {
		if (!data->stillCookie_) {
			ipu6_channel_control k{};
			k.magic = IPU6_CHANNEL_CONTROL_MAGIC;
			k.set = IPU6_CHANNEL_CTL_STILL;
			k.cookie = data->stillCookie_ = data->nextCookie_++;
			if (!data->nextCookie_)
				data->nextCookie_ = 1;
			send(data->sock_, &k, sizeof(k), MSG_DONTWAIT | MSG_NOSIGNAL);
			if (!data->stillTimer_) {
				data->stillTimer_ = std::make_unique<Timer>();
				data->stillTimer_->timeout.connect(this, [this, data] { stillTimeout(data); });
			}
			data->stillTimer_->start(std::chrono::milliseconds(kStillTimeoutMs));
		}
		return;	/* requests complete in order: the preview waits for this still */
	}
	if (!f)
		return;
	data->pending_.pop_front();
	completeFrame(data, request, *f, false);
}

void PipelineHandlerGbosIpu6::stillTimeout(GbosIpu6CameraData *data)
{
	if (!data->stillCookie_ || data->pending_.empty())
		return;
	LOG(GbosIpu6, Warning) << data->id_ << ": no still within " << kStillTimeoutMs << " ms; from the preview";
	data->stillCookie_ = 0;
	Request *request = data->pending_.front();
	data->pending_.pop_front();
	if (data->haveLast_)
		completeFrame(data, request, data->last_, false);
	else {
		for (auto const &[stream, buffer] : request->buffers()) {
			buffer->_d()->cancel();
			completeBuffer(request, buffer);
		}
		completeRequest(request);
	}
}

namespace {

/*
 * Bytes per row of an NV12 buffer: the gralloc stride for the HAL's buffers, else (our DmaHeap
 * buffers, packed) the width. The UV plane has the same stride as luma in NV12.
 */
unsigned int rowStride(const FrameBuffer *buffer, size_t plane0, size_t planes, const Size &size)
{
	static const char *const kHal = typeid(HALFrameBuffer).name();
	unsigned int stride = 0;

	if (!strcmp(typeid(*buffer).name(), kHal)) {
		const HALFrameBuffer *hal = static_cast<const HALFrameBuffer *>(buffer);
		stride = (unsigned int)crosLibcamera::CameraBufferManager::GetPlaneStride(hal->handle(), 0);
	}
	if (stride < size.width || stride > size.width * 4u) {
		/* Not a HAL buffer (or no answer): packed, as exportFrameBuffers makes them. */
		stride = size.width;
		if (planes == 1 && plane0 >= (size_t)size.width * size.height * 3 / 2)
			stride = (unsigned int)(plane0 * 2 / 3 / size.height);
		else if (planes > 1 && plane0 >= (size_t)size.width * size.height)
			stride = (unsigned int)(plane0 / size.height);
		stride = std::max(stride & ~1u, size.width);
	}
	return stride;
}

/* CPU access to a dma-buf the GPU or display may also use. */
void dmabufSync(const FrameBuffer *buffer, uint64_t flags)
{
	std::set<int> fds;
	for (const FrameBuffer::Plane &p : buffer->planes())
		fds.insert(p.fd.get());
	for (int fd : fds) {
		struct dma_buf_sync s = { flags | DMA_BUF_SYNC_WRITE };
		ioctl(fd, DMA_BUF_IOCTL_SYNC, &s);
	}
}

} /* namespace */

void PipelineHandlerGbosIpu6::completeFrame(GbosIpu6CameraData *data, Request *request,
					    const ipu6_channel_frame2 &f2, bool still)
{
	const ipu6_channel_frame &f = f2.base;
	const ipu6_channel_shared *sh = reinterpret_cast<const ipu6_channel_shared *>(data->map_);
	const uint8_t *src = still ? data->map_ + data->hello2_.still_offset :
		data->map_ + data->hello_.header_bytes + (size_t)f.slot * data->hello_.slot_bytes;
	const uint64_t *seqp = still ? &sh->still_seq : &sh->seq[f.slot];
	bool torn = __atomic_load_n(seqp, __ATOMIC_ACQUIRE) != f.seq;
	const bool nv12 = still || (data->v2_ && data->hello2_.format == IPU6_CHANNEL_FMT_NV12);
	const unsigned int sw = still ? data->hello2_.still_width : data->hello_.width;
	const unsigned int sh_ = still ? data->hello2_.still_height : data->hello_.height;
	const unsigned int sstride = still ? data->hello2_.still_stride : data->hello2_.stride;

	for (auto const &[stream, buffer] : request->buffers()) {
		const Size size = stream->configuration().size;
		dmabufSync(buffer, DMA_BUF_SYNC_START);
		{
			MappedFrameBuffer mapped(buffer, MappedFrameBuffer::MapFlag::Write);
			auto planes = mapped.planes();
			if (!mapped.isValid() || planes.empty()) {
				LOG(GbosIpu6, Error) << data->id_ << ": cannot map a frame buffer";
			} else {
				unsigned int stride = rowStride(buffer, planes[0].size(), planes.size(), size);
				uint8_t *y = planes[0].data();
				uint8_t *uv = planes.size() > 1 ? planes[1].data() : y + (size_t)stride * size.height;
				size_t need = (size_t)stride * (size.height - 1) + size.width;
				size_t needUv = (size_t)stride * (size.height / 2 - 1) + size.width;
				size_t haveUv = planes.size() > 1 ? planes[1].size() :
					planes[0].size() - (size_t)stride * size.height;
				if (planes[0].size() < need || haveUv < needUv) {
					LOG(GbosIpu6, Error) << data->id_ << ": buffer too small for " << size
							     << " at stride " << stride;
				} else {
					if (nv12)
						gbos_nv12_to_nv12(src, sw, sh_, sstride, y, uv, stride,
								  size.width, size.height);
					else
						gbos_yuyv_to_nv12(src, sw, sh_, y, uv, stride, size.width,
								  size.height);
				}
			}
		}
		dmabufSync(buffer, DMA_BUF_SYNC_END);
	}
	/* A slot rewritten while we read it: the bridge lapped us (4 frames behind). Rare; keep it. */
	if (torn || __atomic_load_n(seqp, __ATOMIC_ACQUIRE) != f.seq)
		LOG(GbosIpu6, Debug) << data->id_ << ": frame " << f.seq << " overwritten while copied";
	if (still)
		LOG(GbosIpu6, Info) << data->id_ << ": still " << sw << "x" << sh_ << " delivered";

	/*
	 * Google's adapter passes these through to Android as they are: AnalogueGain as the
	 * sensitivity (ISO), FrameDuration in nanoseconds, AE/AF/AWB states in Android's values.
	 */
	ControlList metadata;
	metadata.set(controls::SensorTimestamp, static_cast<int64_t>(f.timestamp_ns));
	metadata.set(controls::ExposureTime, f.exposure_us);
	metadata.set(controls::AnalogueGain, data->v2_ && f2.iso > 0 ? (float)f2.iso : f.analogue_gain * 100.0f);
	metadata.set(controls::FrameDuration, static_cast<int64_t>(f.frame_duration_us) * 1000);
	if (data->v2_) {
		metadata.set(controls::draft::AeState, f2.ae_state);
		metadata.set(controls::draft::AwbState, f2.awb_state);
		metadata.set(controls::AeLocked, data->want_.ae_lock != 0);
		metadata.set(controls::AwbLocked, data->want_.awb_lock != 0);
		if (data->caps_.af) {
			metadata.set(controls::AfState, f2.af_state);
			metadata.set(controls::AfMode, f2.af_mode);
			metadata.set(controls::draft::LensFocusDistance, f2.focus_distance);
			metadata.set(controls::draft::LensState,
				     (f2.flags & IPU6_CHANNEL_FRAME_LENS_MOVING) ? 1 : 0);
			if (f2.af_state != data->lastAfState_)
				LOG(GbosIpu6, Debug) << data->id_ << ": AF state " << (int)f2.af_state;
			data->lastAfState_ = f2.af_state;
		}
	}
	metadataAvailable(request, metadata);
	for (auto const &[stream, buffer] : request->buffers())
		completeBuffer(request, buffer);
	completeRequest(request);
	if (++data->frames_ == 30 || data->frames_ % 900 == 0)
		LOG(GbosIpu6, Info) << data->id_ << ": " << data->frames_ << " frames delivered, "
				    << data->dropped_ << " bridge frames skipped (no request queued)";
}

int PipelineHandlerGbosIpu6::start(Camera *camera, [[maybe_unused]] const ControlList *controls)
{
	GbosIpu6CameraData *data = cameraData(camera);

	data->running_ = true;
	data->frames_ = data->dropped_ = 0;
	data->stillCookie_ = 0;
	if (data->caps_.v2)
		gStreaming++;
	tryConnect(data);
	LOG(GbosIpu6, Info) << data->id_ << ": started"
			    << (data->sock_ >= 0 ? "" : " (waiting for the bridge)");
	return 0;
}

void PipelineHandlerGbosIpu6::stopDevice(Camera *camera)
{
	GbosIpu6CameraData *data = cameraData(camera);

	if (data->running_ && data->caps_.v2)
		gStreaming--;
	data->running_ = false;
	if (data->retry_)
		data->retry_->stop();
	if (data->stillTimer_)
		data->stillTimer_->stop();
	data->stillCookie_ = 0;
	data->disconnect();	/* the bridge goes idle */
	while (!data->pending_.empty()) {
		Request *request = data->pending_.front();
		data->pending_.pop_front();
		for (auto const &[stream, buffer] : request->buffers()) {
			buffer->_d()->cancel();
			completeBuffer(request, buffer);
		}
		completeRequest(request);
	}
	LOG(GbosIpu6, Info) << data->id_ << ": stopped after " << data->frames_ << " frames";
}

/* The app's controls in a request, as the channel's control message (sent when they change). */
static void takeControls(GbosIpu6CameraData *data, const ControlList &c)
{
	ipu6_channel_control &w = data->want_;
	if (auto v = c.get(controls::draft::AeMode))
		w.ae_mode = *v ? 1 : 0;
	if (auto v = c.get(controls::ExposureTime))
		w.exposure_us = *v;
	if (auto v = c.get(controls::AnalogueGain))
		w.iso = (int32_t)*v;
	if (auto v = c.get(controls::AeLocked))
		w.ae_lock = *v;
	if (auto v = c.get(controls::AwbLocked))
		w.awb_lock = *v;
	if (auto v = c.get(controls::AwbMode))
		w.awb_mode = *v;
	if (auto v = c.get(controls::ExposureValue))
		w.ev = (int32_t)std::lround(*v * 3);
	if (auto v = c.get(controls::FrameDurationLimits)) {
		w.frame_duration_min_us = (int32_t)(*v)[0];
		w.frame_duration_max_us = (int32_t)(*v)[1];
	}
	if (auto v = c.get(controls::AfMode))
		w.af_mode = (uint8_t)*v;
	if (auto v = c.get(controls::draft::LensFocusDistance))
		w.focus_distance = *v;
	if (auto v = c.get(controls::AfWindows)) {
		memset(w.region, 0, sizeof(w.region));
		if (!v->empty()) {
			const Rectangle &r = (*v)[0];
			const Size m = data->max_;
			auto norm = [](int64_t x, unsigned int len) {
				return (uint16_t)std::clamp<int64_t>(x * 65535 / std::max(len, 1u), 0, 65535);
			};
			if (r.width && r.height && (r.width < m.width || r.height < m.height)) {
				w.region[0] = norm(r.x, m.width);
				w.region[1] = norm(r.y, m.height);
				w.region[2] = norm((int64_t)r.x + r.width, m.width);
				w.region[3] = norm((int64_t)r.y + r.height, m.height);
			}
		}
	}
	if (auto v = c.get(controls::AfTrigger)) {
		if (*v == 1 || *v == 2) {
			w.af_trigger = (uint8_t)*v;
			w.af_trigger_id = ++data->afTriggerId_;
			data->pendingTrigger_ = true;
		}
	}
}

int PipelineHandlerGbosIpu6::queueRequestDevice(Camera *camera, Request *request)
{
	GbosIpu6CameraData *data = cameraData(camera);

	if (data->caps_.v2) {
		takeControls(data, request->controls());
		int32_t ev;
		if (requestEv(request, &ev)) {
			if (ev != data->want_.ev)
				LOG(GbosIpu6, Info) << data->id_ << ": exposure compensation " << ev << "/3 EV";
			data->want_.ev = ev;
			gLastEv = ev;
		}
		data->sendControls(false);
	}
	data->pending_.push_back(request);
	return 0;
}

bool PipelineHandlerGbosIpu6::match([[maybe_unused]] DeviceEnumerator *enumerator)
{
	if (created_)
		return false;
	created_ = true;

	bool any = false;
	for (const CameraInfo &info : kCameras) {
		if (!channelListening(info.id)) {
			LOG(GbosIpu6, Info) << info.id << ": no bridge on @" IPU6_CHANNEL_PREFIX << info.id
					    << "; camera not registered";
			continue;
		}
		Caps caps = probe(info.id);
		LOG(GbosIpu6, Info) << info.id << ": channel v" << (caps.v2 ? 2 : 1) << ", preview up to "
				    << caps.maxPreview << ", still " << caps.maxStill << (caps.af ? ", AF" : "");
		/* Before the camera's static metadata is built (on registration). */
		if (caps.v2)
			hookExposureCompensation();
		auto data = std::make_unique<GbosIpu6CameraData>(this, info, caps);
		std::set<Stream *> streams;
		for (Stream &stream : data->streams_)
			streams.insert(&stream);
		registerCamera(Camera::create(std::move(data), info.id, streams));
		LOG(GbosIpu6, Info) << info.id << ": registered (" << info.model << ")";
		any = true;
	}
	return any;
}

REGISTER_PIPELINE_HANDLER(PipelineHandlerGbosIpu6)

} /* namespace libcamera */
