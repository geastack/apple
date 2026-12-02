// SPDX-License-Identifier: Apache-2.0
// Microphone capture for `navigator.mediaDevices.getUserMedia({ audio: true })`
// on macOS: an AVAudioEngine input tap converted to the device sample rate,
// mono 16-bit, and handed to every live capture track (host/media.cpp), which
// feeds MediaRecorder, Web Audio sources and streams alike. The iOS twin is
// targets/ios/main/ios_microphone.mm; macOS has no AVAudioSession, and asks for
// the microphone through AVCaptureDevice instead.
//
// The app's Info.plist must carry NSMicrophoneUsageDescription (macos.json
// `infoPlist`): asking without it makes macOS terminate the process, so the
// backend logs and captures nothing instead.
//
// Device choice: `navigator.mediaDevices.enumerateDevices()` lists CoreAudio's
// input devices (deviceId = the device's persistent UID), and
// `getUserMedia({ audio: { deviceId } })` points the engine's input unit at
// that device. An unknown or unplugged id falls back to the system default.
// `channel` (a Gea extension) records only that input channel of a multi-channel
// interface; without it the converter mixes every channel down to mono.
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <unordered_set>
#include <vector>
#include "audio.h"
#include "host/media.h"

__asm__(".linker_option \"-framework\", \"AVFoundation\"");
__asm__(".linker_option \"-framework\", \"CoreAudio\"");
__asm__(".linker_option \"-framework\", \"AudioToolbox\"");

namespace gea::host::media {
namespace {
std::string stringProperty(AudioObjectID object, AudioObjectPropertySelector selector) {
  AudioObjectPropertyAddress address{selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  CFStringRef value = nullptr;
  UInt32 size = sizeof(value);
  if (AudioObjectGetPropertyData(object, &address, 0, nullptr, &size, &value) != noErr || !value) return {};
  NSString *text = (__bridge_transfer NSString *)value;
  return std::string(text.UTF8String ?: "");
}

bool hasInputStreams(AudioObjectID device) {
  AudioObjectPropertyAddress address{kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput,
                                     kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  return AudioObjectGetPropertyDataSize(device, &address, 0, nullptr, &size) == noErr && size > 0;
}

double inputChannelCount(AudioObjectID device) {
  AudioObjectPropertyAddress address{kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
                                     kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(device, &address, 0, nullptr, &size) != noErr || size == 0) return 0;
  std::vector<unsigned char> storage(size);
  auto *list = reinterpret_cast<AudioBufferList *>(storage.data());
  if (AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, list) != noErr) return 0;
  UInt32 channels = 0;
  for (UInt32 i = 0; i < list->mNumberBuffers; ++i) channels += list->mBuffers[i].mNumberChannels;
  return channels;
}

std::vector<AudioObjectID> allDevices() {
  AudioObjectPropertyAddress address{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, nullptr, &size) != noErr) return {};
  std::vector<AudioObjectID> devices(size / sizeof(AudioObjectID));
  if (devices.empty()) return devices;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, devices.data()) != noErr)
    return {};
  devices.resize(size / sizeof(AudioObjectID));
  return devices;
}

AudioObjectID defaultInput() {
  AudioObjectPropertyAddress address{kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  AudioObjectID device = kAudioObjectUnknown;
  UInt32 size = sizeof(device);
  AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &device);
  return device;
}

/** The input device whose UID is `uid`, or kAudioObjectUnknown. */
AudioObjectID inputWithUid(const std::string &uid) {
  if (uid.empty()) return kAudioObjectUnknown;
  for (const auto device : allDevices()) {
    if (hasInputStreams(device) && stringProperty(device, kAudioDevicePropertyDeviceUID) == uid) return device;
  }
  return kAudioObjectUnknown;
}

AVAudioEngine *capture;
std::string captureDevice;
int captureChannel = -1;
std::unordered_set<NativeMediaTrackHandle> tracks;
std::mutex tracksMutex;
bool requestingPermission = false;

bool hasTracks() {
  std::lock_guard lock(tracksMutex);
  return !tracks.empty();
}

void stopCapture() {
  if (!capture) return;
  [capture.inputNode removeTapOnBus:0];
  [capture stop];
  capture = nil;
  captureDevice.clear();
  captureChannel = -1;
}

void startCapture() {
  if (capture || !hasTracks()) return;

  AVAudioEngine *engine = [[AVAudioEngine alloc] init];
  AVAudioInputNode *input = engine.inputNode;
  const std::string wanted = requested_input_device();
  const AudioObjectID chosen = inputWithUid(wanted);
  if (chosen != kAudioObjectUnknown) {
    AudioDeviceID device = chosen;
    const OSStatus status = AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice,
                                                 kAudioUnitScope_Global, 0, &device, sizeof(device));
    if (status != noErr) std::fprintf(stderr, "[gea macos] microphone: could not select %s (%d)\n", wanted.c_str(), (int)status);
  } else if (!wanted.empty()) {
    std::fprintf(stderr, "[gea macos] microphone: %s is not connected; using the system default\n", wanted.c_str());
  }
  AVAudioFormat *source = [input outputFormatForBus:0];
  constexpr double sampleRate = gea::platform::audio::deviceSampleRate;
  AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                           sampleRate:sampleRate
                                                             channels:1
                                                          interleaved:YES];
  // One channel of the device: the tap's buffer is non-interleaved float, so that channel is copied out as a
  // mono buffer and only it is converted. A channel the device lacks falls back to the mixdown.
  const int wantedChannel = requested_input_channel();
  const bool pickChannel = wantedChannel >= 0 && (AVAudioChannelCount)wantedChannel < source.channelCount &&
                           source.commonFormat == AVAudioPCMFormatFloat32 && !source.interleaved;
  if (wantedChannel >= 0 && !pickChannel)
    std::fprintf(stderr, "[gea macos] microphone: channel %d is not available; mixing every channel\n", wantedChannel + 1);
  AVAudioFormat *mono = pickChannel && source.sampleRate > 0
                            ? [[AVAudioFormat alloc] initStandardFormatWithSampleRate:source.sampleRate channels:1]
                            : nil;
  AVAudioFormat *convertFrom = mono ?: source;
  AVAudioConverter *converter = source.sampleRate > 0 && source.channelCount
                                    ? [[AVAudioConverter alloc] initFromFormat:convertFrom toFormat:format]
                                    : nil;
  if (!converter) {
    std::fprintf(stderr, "[gea macos] microphone: no input device\n");
    return;
  }
  const AVAudioChannelCount channelIndex = pickChannel ? (AVAudioChannelCount)wantedChannel : 0;
  [input installTapOnBus:0
              bufferSize:2048
                  format:source
                   block:^(AVAudioPCMBuffer *buffer, AVAudioTime *) {
                     AVAudioPCMBuffer *from = buffer;
                     if (mono) {
                       from = [[AVAudioPCMBuffer alloc] initWithPCMFormat:mono frameCapacity:buffer.frameLength];
                       if (!from || !buffer.floatChannelData) return;
                       std::memcpy(from.floatChannelData[0], buffer.floatChannelData[channelIndex],
                                   sizeof(float) * buffer.frameLength);
                       from.frameLength = buffer.frameLength;
                     }
                     auto capacity = (AVAudioFrameCount)(buffer.frameLength * sampleRate / source.sampleRate) + 32;
                     AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:capacity];
                     __block BOOL sent = NO;
                     [converter convertToBuffer:pcm
                                          error:NULL
                             withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount, AVAudioConverterInputStatus *status) {
                               *status = sent ? AVAudioConverterInputStatus_NoDataNow : AVAudioConverterInputStatus_HaveData;
                               if (sent) return nil;
                               sent = YES;
                               return from;
                             }];
                     if (!pcm.frameLength) return;
                     std::lock_guard lock(tracksMutex);
                     for (const auto track : tracks) track_inject_pcm(track, pcm.int16ChannelData[0], pcm.frameLength);
                   }];
  NSError *error = nil;
  if (![engine startAndReturnError:&error]) {
    [input removeTapOnBus:0];
    std::fprintf(stderr, "[gea macos] microphone: %s\n", error.localizedDescription.UTF8String ?: "did not start");
    return;
  }
  capture = engine;
  captureDevice = wanted;
  captureChannel = wantedChannel;
}

void requestCapture() {
  if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"]) {
    std::fprintf(stderr, "[gea macos] microphone: add NSMicrophoneUsageDescription to the app's Info.plist\n");
    return;
  }
  const AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
  if (status == AVAuthorizationStatusAuthorized) {
    startCapture();
  } else if (status == AVAuthorizationStatusNotDetermined && !requestingPermission) {
    requestingPermission = true;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                             completionHandler:^(BOOL granted) {
                               dispatch_async(dispatch_get_main_queue(), ^{
                                 requestingPermission = false;
                                 if (granted) startCapture();
                               });
                             }];
  } else if (status != AVAuthorizationStatusNotDetermined) {
    std::fprintf(stderr, "[gea macos] microphone: access denied in System Settings\n");
  }
}

void attach(NativeMediaTrackHandle track) {
  {
    std::lock_guard lock(tracksMutex);
    tracks.insert(track);
  }
  requestCapture();
}

void detach(NativeMediaTrackHandle track) {
  {
    std::lock_guard lock(tracksMutex);
    tracks.erase(track);
  }
  if (!hasTracks()) stopCapture();
}
}  // namespace

std::vector<MediaDeviceInfo> platform_input_devices() {
  std::vector<MediaDeviceInfo> out;
  const AudioObjectID fallback = defaultInput();
  for (const auto device : allDevices()) {
    if (!hasInputStreams(device)) continue;
    MediaDeviceInfo info{stringProperty(device, kAudioDevicePropertyDeviceUID), "audioinput",
                         stringProperty(device, kAudioObjectPropertyName), ""};
    if (info.deviceId.empty()) continue;
    std::string model = stringProperty(device, kAudioDevicePropertyModelUID);
    info.groupId = model.empty() ? info.deviceId : model;
    info.channelCount = inputChannelCount(device);
    // The system default first, so enumerate_devices can name the "default" row after it.
    if (device == fallback) out.insert(out.begin(), std::move(info));
    else out.push_back(std::move(info));
  }
  return out;
}

void platform_input_device_changed() {
  auto restart = ^{
    if (!capture || (captureDevice == requested_input_device() && captureChannel == requested_input_channel())) return;
    stopCapture();
    requestCapture();
  };
  if (NSThread.isMainThread) restart();
  else dispatch_async(dispatch_get_main_queue(), restart);
}

void platform_attach_track(NativeMediaTrackHandle track) {
  if (NSThread.isMainThread) attach(track);
  else dispatch_async(dispatch_get_main_queue(), ^{ attach(track); });
}

void platform_detach_track(NativeMediaTrackHandle track) {
  if (NSThread.isMainThread) detach(track);
  else dispatch_async(dispatch_get_main_queue(), ^{ detach(track); });
}
}  // namespace gea::host::media
