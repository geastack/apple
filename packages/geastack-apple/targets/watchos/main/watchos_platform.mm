#import <WatchKit/WatchKit.h>

#include "camera.h"
#include "host/background.h"
#include "power.h"

#include <cmath>
#include <string>

// Platform services iOS has and the watch either lacks or provides
// differently: there is no camera, and battery and haptics come from WatchKit.

namespace gea::platform::camera {

// A watch has no camera. The host bridge (host/camera.cpp) still links, so apps
// that use one build and simply see `isAvailable() == false`, the same as a
// board without a sensor; a <camera> element renders nothing.
bool Camera::isAvailable() { return false; }
bool Camera::hasPermission() { return false; }
bool Camera::requestPermission() { return false; }
bool Camera::open(const std::string &, int, int) { return false; }
void Camera::close() {}
bool Camera::isOpen() { return false; }
int Camera::width() { return 0; }
int Camera::height() { return 0; }
int Camera::orientation() { return 0; }
Facing Camera::currentFacing() { return Facing::Back; }
std::string Camera::currentFacingString() { return "back"; }
int Camera::deviceCount() { return 0; }
DeviceInfo Camera::deviceAt(int) { return {}; }
void Camera::drawPreview(int, int, int, int) {}
int Camera::previewMode() { return 0; }
bool Camera::fillPreview(gea::framework::graphics::pixel::native_t *, int, int, int, bool) { return false; }
void Camera::positionPreviewLayer(int, int, int, int) {}
void Camera::hidePreviewLayer() {}
void Camera::presentNativeOverlay() {}
int Camera::capture(bool) { return -1; }
bool Camera::startRecording(const std::string &, double) { return false; }
double Camera::stopRecording() { return -1.0; }
bool Camera::isRecording() { return false; }
void Camera::setFlash(const std::string &) {}
void Camera::setZoom(double) {}
void Camera::setMirror(bool) {}
void Camera::setExposure(const std::string &, double, double, double) {}
void Camera::setWhiteBalance(const std::string &, double, double) {}
void Camera::setFocus(const std::string &, double, double) {}
void Camera::setTorch(const std::string &, double) {}

}  // namespace gea::platform::camera

namespace gea::platform::power {

namespace {

WKInterfaceDevice *device()
{
	WKInterfaceDevice *current = WKInterfaceDevice.currentDevice;
	if (!current.batteryMonitoringEnabled) current.batteryMonitoringEnabled = YES;
	return current;
}

}  // namespace

bool Power::init()
{
	device();
	return true;
}

// WatchKit reports 0..1, or a negative level when it cannot tell (the
// simulator); report a full battery then rather than an alarming 0%.
int Power::batteryPercent()
{
	const float level = device().batteryLevel;
	if (level < 0) return 100;
	return static_cast<int>(std::lround(level * 100.0f));
}

bool Power::charging()
{
	const WKInterfaceDeviceBatteryState state = device().batteryState;
	return state == WKInterfaceDeviceBatteryStateCharging || state == WKInterfaceDeviceBatteryStateFull;
}

// The Taptic Engine plays fixed patterns rather than a duration and strength,
// so a vibration maps to its closest one: a light click for a short buzz, the
// stronger notification pattern otherwise.
bool Power::vibrate(double durationMs, int strength)
{
	if (durationMs <= 0) return false;
	const WKHapticType haptic = (durationMs < 60 && strength < 50) ? WKHapticTypeClick : WKHapticTypeNotification;
	[device() playHaptic:haptic];
	return true;
}

}  // namespace gea::platform::power

// BackgroundSession: a WKExtendedRuntimeSession keeps the app running, frame
// loop included (watchos_app.swift keeps ticking while one is active), with the
// display off or the wrist down. watchOS takes the session's kind from the
// app's Info.plist WKBackgroundModes, so start() checks the requested type is
// listed there; it must be called while the app is on screen.

@interface GeaWatchRuntimeSession : NSObject <WKExtendedRuntimeSessionDelegate>
@property(nonatomic, strong) WKExtendedRuntimeSession *session;
@property(nonatomic, assign) const char *state;
@end

@implementation GeaWatchRuntimeSession

- (instancetype)init
{
	if ((self = [super init])) _state = "idle";
	return self;
}

- (void)extendedRuntimeSessionDidStart:(WKExtendedRuntimeSession *)session
{
	if (session == _session) _state = "running";
}

- (void)extendedRuntimeSessionWillExpire:(WKExtendedRuntimeSession *)session
{
	if (session == _session) _state = "expiring";
}

- (void)extendedRuntimeSession:(WKExtendedRuntimeSession *)session
	didInvalidateWithReason:(WKExtendedRuntimeSessionInvalidationReason)reason
	                  error:(NSError *)error
{
	if (session != _session) return;
	if (error) NSLog(@"gea: extended runtime session ended (%ld): %@", static_cast<long>(reason), error.localizedDescription);
	_session = nil;
	_state = "ended";
}

@end

namespace {

GeaWatchRuntimeSession *runtimeSession()
{
	static GeaWatchRuntimeSession *shared = [[GeaWatchRuntimeSession alloc] init];
	return shared;
}

bool listedBackgroundMode(const char *type)
{
	NSArray *modes = [NSBundle.mainBundle objectForInfoDictionaryKey:@"WKBackgroundModes"];
	NSString *wanted = [NSString stringWithUTF8String:type ? type : ""];
	return [modes isKindOfClass:NSArray.class] && [modes containsObject:wanted];
}

}  // namespace

namespace gea::platform::background {

bool start(const char *type)
{
	GeaWatchRuntimeSession *shared = runtimeSession();
	if (shared.session) return true;
	if (!listedBackgroundMode(type)) {
		NSLog(@"gea: BackgroundSession.start('%s') needs \"%s\" in watchos.json infoPlist.WKBackgroundModes", type, type);
		return false;
	}
	WKExtendedRuntimeSession *session = [[WKExtendedRuntimeSession alloc] init];
	session.delegate = shared;
	shared.session = session;
	shared.state = "starting";
	[session start];
	return true;
}

void stop()
{
	GeaWatchRuntimeSession *shared = runtimeSession();
	if (!shared.session) return;
	[shared.session invalidate];
	shared.session = nil;
	shared.state = "ended";
}

const char *state()
{
	return runtimeSession().state;
}

}  // namespace gea::platform::background

extern "C" int gea_microphone_capturing(void);

// The frame loop keeps running off screen during a BackgroundSession, and while
// the microphone captures: an app with the "audio" background mode records on
// with the wrist down, and its code must keep reading and sending what it hears.
extern "C" int gea_watchos_background_active(void)
{
	if (gea_microphone_capturing()) return 1;
	const std::string value = gea::platform::background::state();
	return value == "starting" || value == "running" || value == "expiring";
}
