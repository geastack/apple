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
#import <AVFoundation/AVFoundation.h>
#include <cstdio>
#include <mutex>
#include <unordered_set>
#include "audio.h"
#include "host/media.h"

__asm__(".linker_option \"-framework\", \"AVFoundation\"");

namespace gea::host::media {
namespace {
AVAudioEngine *capture;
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
}

void startCapture() {
  if (capture || !hasTracks()) return;

  AVAudioEngine *engine = [[AVAudioEngine alloc] init];
  AVAudioInputNode *input = engine.inputNode;
  AVAudioFormat *source = [input outputFormatForBus:0];
  constexpr double sampleRate = gea::platform::audio::deviceSampleRate;
  AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                           sampleRate:sampleRate
                                                             channels:1
                                                          interleaved:YES];
  AVAudioConverter *converter = source.sampleRate > 0 && source.channelCount
                                    ? [[AVAudioConverter alloc] initFromFormat:source toFormat:format]
                                    : nil;
  if (!converter) {
    std::fprintf(stderr, "[gea macos] microphone: no input device\n");
    return;
  }
  [input installTapOnBus:0
              bufferSize:2048
                  format:source
                   block:^(AVAudioPCMBuffer *buffer, AVAudioTime *) {
                     auto capacity = (AVAudioFrameCount)(buffer.frameLength * sampleRate / source.sampleRate) + 32;
                     AVAudioPCMBuffer *pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:capacity];
                     __block BOOL sent = NO;
                     [converter convertToBuffer:pcm
                                          error:NULL
                             withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount, AVAudioConverterInputStatus *status) {
                               *status = sent ? AVAudioConverterInputStatus_NoDataNow : AVAudioConverterInputStatus_HaveData;
                               if (sent) return nil;
                               sent = YES;
                               return buffer;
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

void platform_attach_track(NativeMediaTrackHandle track) {
  if (NSThread.isMainThread) attach(track);
  else dispatch_async(dispatch_get_main_queue(), ^{ attach(track); });
}

void platform_detach_track(NativeMediaTrackHandle track) {
  if (NSThread.isMainThread) detach(track);
  else dispatch_async(dispatch_get_main_queue(), ^{ detach(track); });
}
}  // namespace gea::host::media
