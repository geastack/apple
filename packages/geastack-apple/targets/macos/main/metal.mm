// SPDX-License-Identifier: Apache-2.0
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <mutex>
#include <unordered_map>
#include "gea_metal.h"
#include <array>
#include <string>
#include <stdexcept>
#include <utility>
#include "gea_appkit_host.h"

@protocol GeaMetalFramePacing <NSObject>
@property(nonatomic, readonly) BOOL vsyncDisabled;
@optional
@property(nonatomic, readonly) double geaTraceTick, geaTraceLink, geaTraceTarget;
- (dispatch_block_t)geaBeginGPUFrame;
@end

#include "metal_frame_trace.h"

namespace gea::metal {
constexpr unsigned kTex2D = 0x0DE1, kTex3D = 0x806F, kTexArray = 0x8C1A, kTexCube = 0x8513;
constexpr unsigned kFBO = 0x8D40, kReadFBO = 0x8CA8, kColor0 = 0x8CE0, kDepthStencilAttachment = 0x821A;
constexpr unsigned kRGBA = 0x1908, kUnsignedByte = 0x1401, kFloat = 0x1406;
constexpr unsigned kAlpha = 0x1906, kRed = 0x1903, kRG = 0x8227, kRGB = 0x1907;
constexpr unsigned kR8 = 0x8229, kRG8 = 0x822B, kRG32F = 0x8230;
constexpr unsigned kRedInteger = 0x8D94, kRGInteger = 0x8228, kRGBInteger = 0x8D98;
constexpr unsigned kR32I = 0x8235, kR32UI = 0x8236, kRG32I = 0x823B, kRG32UI = 0x823C;
constexpr unsigned kRGBAInteger = 0x8D99, kRGBA32UI = 0x8D70, kRGBA32I = 0x8D82, kInt = 0x1404, kUnsignedInt = 0x1405;
constexpr unsigned kRGBA8 = 0x8058, kSRGB8A8 = 0x8C43, kRGBA32F = 0x8814, kRGBA16F = 0x881A, kR32F = 0x822E, kDepth24Stencil8 = 0x88F0;
constexpr unsigned kMagFilter = 0x2800, kMinFilter = 0x2801, kWrapS = 0x2802, kWrapT = 0x2803, kWrapR = 0x8072, kMaxAnisotropy = 0x84FE;
constexpr unsigned kNearest = 0x2600, kLinear = 0x2601, kNearestMipNearest = 0x2700, kLinearMipNearest = 0x2701, kNearestMipLinear = 0x2702, kLinearMipLinear = 0x2703;
constexpr unsigned kRepeat = 0x2901, kClampToEdge = 0x812F, kMirrored = 0x8370;
constexpr unsigned kColorBit = 0x4000, kDepthBit = 0x100, kStencilBit = 0x400;
namespace backend {
using Image = id<MTLTexture>;
using Encoder = id<MTLRenderCommandEncoder>;
id<MTLDevice> device;
id<MTLCommandQueue> queue;
id<MTLCommandBuffer> commands;
Encoder encoder;
CAMetalLayer *layer;
std::string error;
int fail(std::string reason) {
    error = std::move(reason);
    return 0;
}

struct Texture {
    Image image;
    MTLSamplerDescriptor *sampling;
    id<MTLSamplerState> sampler;
};
struct Attachment {
    int texture;
    unsigned level, slice;
};
constexpr unsigned maxColors = 8;
struct Framebuffer {
    Attachment colors[maxColors]{}, depth{};
    unsigned drawMask = 1;
    int readIndex = 0;
    Attachment readColor() const { return readIndex < 0 ? Attachment{} : colors[readIndex]; }
    Attachment output() const {
        for (unsigned i = 0; i < maxColors; ++i)
            if ((drawMask & (1u << i)) && colors[i].texture) return colors[i];
        return depth;
    }
};
struct Capture {
    bool active = false, paused = false;
    unsigned count = 0, mode = 0;
    struct Range { unsigned id, offset, length; } outputs[4]{};
};
Capture capture;
bool discard = false;
struct Program {
    std::vector<int> strides;
    id<MTLFunction> vertex, fragment, captureOnly;
    id<MTLBuffer> uniforms;
    std::unordered_map<std::string, id<MTLRenderPipelineState>> states;
};
std::unordered_map<int, Program> programs;
std::unordered_map<int, id<MTLBuffer>> buffers;
std::unordered_map<int, Texture> textures;
std::unordered_map<int, Framebuffer> targets;
std::unordered_map<std::string, id<MTLDepthStencilState>> depths;
int current, reading;
constexpr int screen = -1, screenDepth = -2;
id<MTLRenderPipelineState> presenter;
void end() {
    [encoder endEncoding];
    encoder = nil;
}
id<MTLCommandBuffer> command() {
    if (!commands)
        commands = [queue commandBuffer];
    return commands;
}
int submit(bool wait) {
    end();
    auto batch = commands;
    commands = nil;
    [batch commit];
    if (wait) {
        [batch waitUntilCompleted];
        if (batch.error)
            return fail(batch.error.localizedDescription.UTF8String);
    }
    return 1;
}
void layout(double width, double height, double scale) {
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(std::max(1., width * scale), std::max(1., height * scale));
}
__weak NSView *hostRoot;
NSView *metalSurface;
NSView *findCanvas(NSView *view) {
    if ([view isKindOfClass:NSClassFromString(@"GeaCanvasView")]) return view;
    for (NSView *child in view.subviews)
        if (NSView *canvas = findCanvas(child)) return canvas;
    return nil;
}
int attach(void *root, double w, double h, double scale) {
    NSView *parent = (__bridge NSView *)root;
    device = MTLCreateSystemDefaultDevice();
    if (!device)
        return 0;
    NSView *surface = [[NSView alloc] initWithFrame:parent.bounds];
    hostRoot = parent;
    metalSurface = surface;
    surface.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    layer = [CAMetalLayer layer];
    // Match the host scheduler and retain Metal's default on older hosts.
    id<GeaMetalFramePacing> host = (id<GeaMetalFramePacing>)NSApp.delegate;
    if ([host respondsToSelector:@selector(vsyncDisabled)])
        layer.displaySyncEnabled = !host.vsyncDisabled;
    layer.device = device;
    // With nonblocking acquisition the third drawable only queues another
    // refresh of latency. Keep the platform default for inline swaps.
    if (@available(macOS 14.0, *)) {
        if (layer.displaySyncEnabled && [host respondsToSelector:@selector(geaBeginGPUFrame)])
            layer.maximumDrawableCount = 2;
    }
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.opaque = YES;
    surface.layer = layer;
    surface.wantsLayer = YES;
    [parent addSubview:surface positioned:NSWindowBelow relativeTo:nil];
    layout(w, h, scale);
    return 1;
}
const gea_appkit_host_extension extension = {GEA_APPKIT_HOST_EXTENSION_VERSION, "gea-metal", attach, layout};
const bool registered = (gea_appkit_register_host_extension(&extension), true);

MTLPixelFormat format(unsigned gl) {
    switch (gl) {
    case kRGBA8:
        return MTLPixelFormatRGBA8Unorm;
    case kSRGB8A8:
        return MTLPixelFormatRGBA8Unorm_sRGB;
    case kAlpha:
        return MTLPixelFormatR8Unorm;
    case kR8:
        return MTLPixelFormatR8Unorm;
    case kRG8:
        return MTLPixelFormatRG8Unorm;
    case kR32F:
        return MTLPixelFormatR32Float;
    case kRG32F:
        return MTLPixelFormatRG32Float;
    case kRGBA32F:
        return MTLPixelFormatRGBA32Float;
    case kRGBA16F:
        return MTLPixelFormatRGBA16Float;
    case kDepth24Stencil8:
        return MTLPixelFormatDepth32Float_Stencil8;
    case kR32I:
        return MTLPixelFormatR32Sint;
    case kR32UI:
        return MTLPixelFormatR32Uint;
    case kRG32I:
        return MTLPixelFormatRG32Sint;
    case kRG32UI:
        return MTLPixelFormatRG32Uint;
    case kRGBA32I:
        return MTLPixelFormatRGBA32Sint;
    case kRGBA32UI:
        return MTLPixelFormatRGBA32Uint;
    default:
        return MTLPixelFormatInvalid;
    }
}
int storage(int key, unsigned target, unsigned levels, unsigned gl, unsigned w, unsigned h, unsigned depth,
            unsigned samples) {
    if (!format(gl) || samples > 1)
        return fail("unsupported format or sample count");
    end();
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format(gl) width:w height:h mipmapped:NO];
    d.mipmapLevelCount = levels;
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (gl == kAlpha) {
        d.usage = MTLTextureUsageShaderRead;
        d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleZero,
                                                  MTLTextureSwizzleRed);
    }
    if (target == kTexCube)
        d.textureType = MTLTextureTypeCube;
    if (target == kTexArray) {
        d.textureType = MTLTextureType2DArray;
        d.arrayLength = depth;
    }
    if (target == kTex3D) {
        d.textureType = MTLTextureType3D;
        d.depth = depth;
    }
    auto &t = textures[key];
    t.image = [device newTextureWithDescriptor:d];
    t.sampling = [MTLSamplerDescriptor new];
    t.sampling.normalizedCoordinates = YES;
    t.sampler = nil;
    return t.image ? 1 : fail("texture allocation");
}
int resize(int w, int h) {
    targets[0] = {{{screen, 0, 0}}, {screenDepth, 0, 0}};
    return storage(screen, kTex2D, 1, kRGBA8, w, h, 1, 0) && storage(screenDepth, kTex2D, 1, kDepth24Stencil8, w, h, 1, 0);
}
int pixels(int key, unsigned level, unsigned x, unsigned y, unsigned z, unsigned w, unsigned h, unsigned layers, unsigned gl,
           unsigned type, unsigned align, const unsigned char *src) {
    Image image = textures[key].image;
    if (!image || !src || !align)
        return fail("missing texture or pixels");
    unsigned n = gl == kRed || gl == kRedInteger || gl == kAlpha ? 1
                 : gl == kRG || gl == kRGInteger                 ? 2
                 : gl == kRGB || gl == kRGBInteger               ? 3
                                                                 : 4;
    unsigned unit = type == kUnsignedByte ? 1 : 4;
    unsigned row = (w * n * unit + align - 1) / align * align;
    auto fmt = image.pixelFormat;
    unsigned channels = fmt == MTLPixelFormatR8Unorm || fmt == MTLPixelFormatR32Float || fmt == MTLPixelFormatR32Sint ||
                                fmt == MTLPixelFormatR32Uint
                            ? 1
                        : fmt == MTLPixelFormatRG8Unorm || fmt == MTLPixelFormatRG32Float || fmt == MTLPixelFormatRG32Sint ||
                                fmt == MTLPixelFormatRG32Uint
                            ? 2
                            : 4;
    unsigned bytes = fmt == MTLPixelFormatRGBA16Float ? 2
                     : fmt == MTLPixelFormatRGBA8Unorm || fmt == MTLPixelFormatRGBA8Unorm_sRGB ||
                             fmt == MTLPixelFormatR8Unorm || fmt == MTLPixelFormatRG8Unorm
                         ? 1
                         : 4;
    std::vector<unsigned char> packed;
    if (channels != n || bytes != unit) {
        if (channels < n)
            return fail("texture component mismatch");
        packed.resize(size_t(w) * h * layers * channels * bytes);
        for (size_t y = 0; y < size_t(h) * layers; y++)
            for (unsigned x = 0; x < w; x++)
                for (unsigned c = 0; c < channels; c++) {
                    auto dst = packed.data() + ((y * w + x) * channels + c) * bytes;
                    auto in = src + y * row + x * n * unit;
                    if (type == kInt || type == kUnsignedInt) {
                        uint32_t v = 1;
                        if (c < n)
                            memcpy(&v, in + c * unit, 4);
                        memcpy(dst, &v, 4);
                        continue;
                    }
                    float v = c == 3 ? 1 : 0;
                    if (c < n) {
                        if (type == kFloat)
                            memcpy(&v, in + c * 4, 4);
                        else
                            v = in[c] / 255.f;
                    }
                    if (bytes == 4)
                        memcpy(dst, &v, 4);
                    else if (bytes == 2) {
                        _Float16 half = v;
                        memcpy(dst, &half, 2);
                    } else
                        *dst = std::lround(std::clamp(v, 0.f, 1.f) * 255);
                }
        row = w * channels * bytes;
        src = packed.data();
    }
    unsigned plane = row * h;
    end();
    auto staging = [device newBufferWithBytes:src length:plane * layers options:MTLResourceStorageModeShared];
    auto blit = [command() blitCommandEncoder];
    bool volume = image.textureType == MTLTextureType3D;
    for (unsigned i = 0; i < layers; i++)
        [blit copyFromBuffer:staging
                   sourceOffset:i * plane
              sourceBytesPerRow:row
            sourceBytesPerImage:volume ? plane : 0
                     sourceSize:MTLSizeMake(w, h, 1)
                      toTexture:image
               destinationSlice:volume ? 0 : z + i
               destinationLevel:level
              destinationOrigin:MTLOriginMake(x, y, volume ? z + i : 0)];
    [blit endEncoding];
    return 1;
}
int parameter(int key, unsigned name, float value) {
    auto &t = textures[key];
    auto d = t.sampling;
    t.sampler = nil;
    unsigned v = unsigned(value);
    auto address = v == kRepeat     ? MTLSamplerAddressModeRepeat
                   : v == kMirrored ? MTLSamplerAddressModeMirrorRepeat
                                    : MTLSamplerAddressModeClampToEdge;
    switch (name) {
    case kWrapS:
        d.sAddressMode = address;
        break;
    case kWrapT:
        d.tAddressMode = address;
        break;
    case kWrapR:
        d.rAddressMode = address;
        break;
    case kMagFilter:
        d.magFilter = v == kLinear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        break;
    case kMinFilter:
        d.minFilter = v == kLinear || v == kLinearMipNearest || v == kLinearMipLinear ? MTLSamplerMinMagFilterLinear
                                                                                      : MTLSamplerMinMagFilterNearest;
        d.mipFilter = v == kLinear || v == kNearest ? MTLSamplerMipFilterNotMipmapped
                      : v >= kNearestMipLinear      ? MTLSamplerMipFilterLinear
                                                    : MTLSamplerMipFilterNearest;
        break;
    case kMaxAnisotropy:
        d.maxAnisotropy = std::clamp(v, 1u, 16u);
        break;
    default:
        return fail("unsupported sampler parameter");
    }
    return 1;
}
void configure(MTLRenderPassAttachmentDescriptor *d, Attachment a, bool clear) {
    if (!a.texture)
        return;
    d.texture = textures[a.texture].image;
    d.level = a.level;
    if (d.texture.textureType == MTLTextureType3D)
        d.depthPlane = a.slice;
    else
        d.slice = a.slice;
    d.loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
    d.storeAction = MTLStoreActionStore;
}
int clear(unsigned mask, float r, float g, float b, float a, float depth, unsigned stencil, int, int, int, int w, int h) {
    if (w >= 0 && h >= 0)
        return fail("partial clear unavailable");
    end();
    auto p = [MTLRenderPassDescriptor renderPassDescriptor];
    auto &f = targets[current];
    for (unsigned i = 0; i < maxColors; ++i) {
        if (!(f.drawMask & (1u << i)) || !f.colors[i].texture) continue;
        configure(p.colorAttachments[i], f.colors[i], mask & kColorBit);
        p.colorAttachments[i].clearColor = MTLClearColorMake(r, g, b, a);
    }
    configure(p.depthAttachment, f.depth, mask & kDepthBit);
    configure(p.stencilAttachment, f.depth, mask & kStencilBit);
    p.depthAttachment.clearDepth = depth;
    p.stencilAttachment.clearStencil = stencil;
    encoder = [command() renderCommandEncoderWithDescriptor:p];
    return encoder ? 1 : fail("render encoder");
}

id<MTLFunction> function(const char *source, NSString *name) {
    NSError *issue = nil;
    auto library = [device newLibraryWithSource:[NSString stringWithUTF8String:source] options:nil error:&issue];
    if (!library) {
        fail(issue.localizedDescription.UTF8String);
        return nil;
    }
    return [library newFunctionWithName:name];
}

constexpr char fullscreen[] = R"msl(
#include <metal_stdlib>
using namespace metal;
struct Vertex { float4 position [[position]]; float2 uv; };
vertex Vertex fullscreen(uint id [[vertex_id]]) {
    float2 uv = float2((id<<1)&2,id&2);
    return {float4(uv*2-1,0,1),uv};
}
fragment float4 present(Vertex in [[stage_in]], texture2d<float> image [[texture(0)]]) {
    constexpr sampler s(filter::linear);
    return image.sample(s,in.uv);
}
fragment float4 transfer(Vertex in [[stage_in]], texture2d<float> image [[texture(0)]],
    constant float4 &region [[buffer(0)]], sampler sampling [[sampler(0)]]) {
    return image.sample(sampling,region.xy+region.zw*float2(in.uv.x,1-in.uv.y),level(0));
}
fragment float4 depthCopy(Vertex in [[stage_in]], depth2d<float> image [[texture(0)]]) {
    constexpr sampler s(filter::nearest);
    return float4(image.sample(s,float2(in.uv.x,1-in.uv.y)));
}
)msl";
int program(int key, const char *vs, const char *ps) {
    Program p{};
    if (vs == fullscreen) {
        p.vertex = function(fullscreen, @"fullscreen");
        p.fragment = function(ps, @"main0");
    } else {
        p.vertex = function(vs, @"main0");
        if (strstr(vs,"vertex void geaCaptureOnly(")) {
            p.captureOnly = function(vs, @"geaCaptureOnly");
            if (!p.captureOnly) return 0;
        }
        if (!p.vertex)
            return 0;
        p.fragment = function(ps, @"main0");
    }
    if (!p.vertex || !p.fragment)
        return 0;
    programs[key] = std::move(p);
    return 1;
}
int init(void *, int w, int h, int) {
    if (!device)
        device = MTLCreateSystemDefaultDevice();
    if (!device)
        return fail("no Metal device");
    queue = [device newCommandQueue];
    auto d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = function(fullscreen, @"fullscreen");
    d.fragmentFunction = function(fullscreen, @"present");
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    NSError *problem = nil;
    presenter = [device newRenderPipelineStateWithDescriptor:d error:&problem];
    if (!presenter)
        return fail(problem.localizedDescription.UTF8String);
    std::fprintf(stderr, "Metal: %s %dx%d\n", device.name.UTF8String, w, h);
    return resize(w, h);
}
// A single request for a window drawable can span several scene frames.
// These fields belong to the main thread. Only acquisition runs off-thread.
struct WindowFrame {
    Image image;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    std::shared_ptr<FrameTrace> trace{};
};
static WindowFrame latest;
static bool acquiring = false;

// One opt-in report after warm-up. Keep display callbacks separate from
// GPU completions and distinguish window focus from actual occlusion.
struct FrameSample {
    unsigned rendered = 0, presented = 0, skipped = 0, acquired = 0, covered = 0, background = 0;
    double wait = 0, gpu = 0;
    long hz = 0;
};
struct FrameProfile {
    std::mutex lock;
    FrameSample seconds[10]{};
    double start = CACurrentMediaTime() + 2;
    bool reported = false;
    std::vector<double> times;
    FrameSample *sample(double now) {
        const double elapsed = now - start;
        return elapsed >= 0 && elapsed < 10 ? &seconds[int(elapsed)] : nullptr;
    }
    void render(id<MTLCommandBuffer> batch, bool visible, bool key, long hz) {
        std::lock_guard guard(lock);
        const double now = CACurrentMediaTime();
        if (auto *s = sample(now)) {
            s->rendered++;
            s->hz = hz;
            s->gpu += batch.GPUEndTime - batch.GPUStartTime;
            if (!visible) s->covered++;
            if (!key) s->background++;
        } else if (!reported && now >= start + 10.25) {
            reported = true;
            std::sort(times.begin(), times.end());
            std::vector<double> gaps;
            for (size_t i = 1; i < times.size(); ++i)
                gaps.push_back(1000 * (times[i] - times[i-1]));
            std::sort(gaps.begin(), gaps.end());
            std::fprintf(stderr, "[gea.metal] rendered presented skipped acquired covered background wait_ms gpu_ms screen_max_hz\n");
            for (const auto &row : seconds)
                std::fprintf(stderr, "%u %u %u %u %u %u %.3f %.3f %ld\n", row.rendered, row.presented, row.skipped,
                    row.acquired, row.covered, row.background, row.wait * 1000 / std::max(1u,row.acquired),
                    row.gpu * 1000 / std::max(1u,row.rendered), row.hz);
            if (!gaps.empty()) std::fprintf(stderr, "presentation p99=%.2fms max=%.2fms\n", gaps[gaps.size()*99/100], gaps.back());
        }
    }
    void display(double presented, double wait) {
        std::lock_guard guard(lock);
        if (auto *s = sample(presented > 0 ? presented : CACurrentMediaTime())) {
            s->acquired++;
            s->wait += wait;
            if (presented > 0) {
                ++s->presented;
                times.push_back(presented);
            } else ++s->skipped;
        }
    }
};

static void display(id<MTLCommandBuffer> batch, id<CAMetalDrawable> drawable,
                    const WindowFrame &frame, FrameProfile *profile, double wait) {
    auto p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = drawable.texture;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    auto pass = [batch renderCommandEncoderWithDescriptor:p];
    [pass setRenderPipelineState:frame.pipeline];
    [pass setFragmentTexture:frame.image atIndex:0];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [pass endEncoding];
    if (profile) [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        profile->display(shown.presentedTime, wait);
    }];
    if (auto row = frame.trace) {
        [batch addCompletedHandler:^(id<MTLCommandBuffer> done) {
            row->blitStart = done.GPUStartTime;
            row->blitEnd = done.GPUEndTime;
        }];
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
            row->shown = shown.presentedTime;
            row->notified = CACurrentMediaTime();
        }];
    }
    [batch presentDrawable:drawable];
    if (frame.trace) frame.trace->commit = CACurrentMediaTime();
}

static void requestDrawable(CAMetalLayer *surface, FrameProfile *profile) {
    if (acquiring) return;
    acquiring = true;
    const auto request = latest.trace;
    const double requested = request ? CACurrentMediaTime() : 0;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        @autoreleasepool {
            const double start = (profile || request) ? CACurrentMediaTime() : 0;
            id<CAMetalDrawable> drawable = [surface nextDrawable];
            const double ready = start ? CACurrentMediaTime() : 0;
            const double wait = ready - start;
            dispatch_async(dispatch_get_main_queue(), ^{
                acquiring = false;
                if (!drawable || surface != layer || !latest.image) return;
                // The same Metal queue orders the latest scene write, this
                // read and the following frame. Never reserve a slot while
                // waiting for WindowServer to return a texture.
                @autoreleasepool {
                    if (auto row = latest.trace) {
                        row->encode = CACurrentMediaTime();
                        row->requestFrame = request ? request->number : 0;
                        row->requested = requested;
                        row->worker = start;
                        row->ready = ready;
                    }
                    auto batch = [latest.queue commandBuffer];
                    display(batch, drawable, latest, profile, wait);
                    [batch commit];
                    latest = {};
                }
            });
        }
    });
}

static void submitScene(id<MTLCommandBuffer> batch, const WindowFrame &frame, dispatch_block_t completed,
                        FrameProfile *profile, bool visible, bool key, long hz) {
    auto row = frame.trace;
    [batch addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (row) {
            row->gpuStart = done.GPUStartTime;
            row->gpuEnd = done.GPUEndTime;
        }
        completed();
        if (profile) profile->render(done, visible, key, hz);
    }];
    [batch commit];
    latest = frame;
    requestDrawable(layer, profile);
}

static void presentFrame(id<GeaMetalFramePacing> host, id<MTLCommandBuffer> batch, const WindowFrame &frame) {
    // The host display link already paces synchronized frames on macOS 14+.
    // Blocking its callback on the window also stalls animation and input.
    // Older synchronized hosts depend on the blocking swap for pacing.
    bool paced = !layer.displaySyncEnabled;
    if (@available(macOS 14.0, *)) paced = true;
    if (paced && [host respondsToSelector:@selector(geaBeginGPUFrame)]) {
        static const bool enabled = std::getenv("GEA_METAL_PRESENT_PROFILE") != nullptr;
        static FrameProfile metrics;
        FrameProfile *profile = enabled ? &metrics : nullptr;
        const bool visible = profile && (metalSurface.window.occlusionState & NSWindowOcclusionStateVisible);
        const bool key = profile && metalSurface.window.isKeyWindow;
        const long hz = profile ? metalSurface.window.screen.maximumFramesPerSecond : 0;
        dispatch_block_t completed = [host geaBeginGPUFrame];
        submitScene(batch, frame, completed, profile, visible, key, hz);
    } else {
        @autoreleasepool {
            auto row = frame.trace;
            if (row) {
                row->requestFrame = row->number;
                row->worker = row->requested = CACurrentMediaTime();
            }
            auto drawable = [layer nextDrawable];
            if (row) row->encode = row->ready = CACurrentMediaTime();
            if (drawable) display(batch, drawable, frame, nullptr, 0);
            [batch commit];
        }
    }
}

int present() {
    end();
    if (!layer)
        return submit(true);
    // The host extension attaches before Gea mounts its component tree.
    if (metalSurface.superview == hostRoot || !metalSurface.window) {
        if (NSView *canvas = findCanvas(hostRoot)) {
            [metalSurface removeFromSuperview];
            metalSurface.frame = canvas.bounds;
            [canvas addSubview:metalSurface];
        }
    }
    auto host = (id<GeaMetalFramePacing>)NSApp.delegate;
    WindowFrame frame{textures[screen].image, queue, presenter, FrameTrace::begin(host)};
    if (frame.trace) {
        NSWindow *window = metalSurface.window;
        frame.trace->covered = !(window.occlusionState & NSWindowOcclusionStateVisible);
        const auto hz = window.screen.maximumFramesPerSecond;
        if (hz > 0) frame.trace->period = 1.0 / hz;
    }
    id<MTLCommandBuffer> batch = command();
    commands = nil;
    presentFrame(host, batch, frame);
    return 1;
}
MTLBlendFactor factor(unsigned gl) {
    if (gl <= 1)
        return MTLBlendFactor(gl);
    if (gl >= 0x300 && gl <= 0x308)
        return MTLBlendFactor(gl - 0x300 + 2);
    return MTLBlendFactor(gl - 0x8001 + 11);
}
MTLBlendOperation operation(unsigned gl) {
    switch (gl) {
    case 0x8007:
        return MTLBlendOperationMin;
    case 0x8008:
        return MTLBlendOperationMax;
    case 0x800A:
        return MTLBlendOperationSubtract;
    case 0x800B:
        return MTLBlendOperationReverseSubtract;
    default:
        return MTLBlendOperationAdd;
    }
}
MTLStencilOperation stencilOp(unsigned gl) {
    switch (gl) {
    case 0:
        return MTLStencilOperationZero;
    case 0x1E01:
        return MTLStencilOperationReplace;
    case 0x1E02:
        return MTLStencilOperationIncrementClamp;
    case 0x1E03:
        return MTLStencilOperationDecrementClamp;
    case 0x150A:
        return MTLStencilOperationInvert;
    case 0x8507:
        return MTLStencilOperationIncrementWrap;
    case 0x8508:
        return MTLStencilOperationDecrementWrap;
    default:
        return MTLStencilOperationKeep;
    }
}
int beginFeedback(unsigned mode, const unsigned *ranges, unsigned count) {
    if (capture.active || count > 4 || !count || !ranges) return fail("invalid feedback bindings");
    Capture next;
    next.active = true;
    next.count = count;
    next.mode = mode;
    for (unsigned i = 0; i < count; ++i) {
        const unsigned *r = ranges + 3*i;
        const auto buffer = buffers.find(r[0]);
        if (buffer == buffers.end() || r[1] > buffer->second.length || r[1]%4)
            return fail("invalid feedback buffer offset");
        const auto available = buffer->second.length - r[1];
        if (r[2] > available) return fail("invalid feedback buffer size");
        next.outputs[i] = {r[0],r[1],r[2] ? r[2] : unsigned(available)};
    }
    end();
    capture = next;
    return 1;
}
int endFeedback() {
    if (!capture.active) return fail("no active feedback");
    end();
    capture = {};
    return 1;
}
int rasterizerDiscard(int enabled) {
    if (discard != bool(enabled)) end();
    discard = enabled;
    return 1;
}
int draw(const DrawState *s, const Attribute *attrs, const float *defaults, const void *constants, int length,
         const void *fragment, int fragmentLength, const int *slots) {
    auto &p = programs[s->program];
    if (!p.vertex)
        return fail("missing program");
    const bool recording = capture.active && !capture.paused;
    if (recording) {
        if (s->indexBuffer || p.strides.size() != capture.count || capture.mode != s->mode)
            return fail("incompatible feedback draw");
        for (unsigned i = 0; i < capture.count; ++i)
            if (uint64_t(s->count)*s->instances*p.strides[i] > capture.outputs[i].length)
                return fail("feedback buffer overflow");
    }
    if (discard && !recording) return 1;
    if (!encoder && !clear(0, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1, -1))
        return 0;
    const auto &target = targets[current];
    MTLPixelFormat formats[maxColors]{};
    for (unsigned i = 0; i < maxColors; ++i) {
        if ((target.drawMask & (1u << i)) && target.colors[i].texture)
            formats[i] = textures[target.colors[i].texture].image.pixelFormat;
    }
    Image depth = textures[target.depth.texture].image;
    auto zfmt = depth.pixelFormat;
    std::string key(reinterpret_cast<const char *>(&s->colorMask), 7 * sizeof(unsigned));
    key.push_back(discard);
    key.append(reinterpret_cast<const char *>(formats), sizeof(formats));
    key.append(reinterpret_cast<const char *>(&zfmt), sizeof(zfmt));
    for (MTLVertexAttribute *a in p.vertex.vertexAttributes) {
        if (!a.active)
            continue;
        if (!attrs || a.attributeIndex >= 24)
            return fail("vertex attribute outside Metal layout");
        const auto &v = attrs[a.attributeIndex];
        key.push_back(v.bufferId != 0);
        key.append(reinterpret_cast<const char *>(&v.components), sizeof(v) - sizeof(v.bufferId));
    }
    auto &state = p.states[key];
    if (!state) {
        auto d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = discard ? p.captureOnly : p.vertex;
        d.rasterizationEnabled = !discard;
        d.fragmentFunction = discard ? nil : p.fragment;
        d.depthAttachmentPixelFormat = zfmt;
        d.stencilAttachmentPixelFormat = zfmt;
        for (unsigned i = 0; i < maxColors; ++i) {
            const auto fmt = formats[i];
            if (!fmt) continue;
            auto out = d.colorAttachments[i];
            out.pixelFormat = fmt;
            out.writeMask = MTLColorWriteMask(((s->colorMask & 1) << 3) | ((s->colorMask & 2) << 1) | ((s->colorMask & 4) >> 1) |
                                              ((s->colorMask & 8) >> 3));
            if (s->eqRGB && fmt) {
                out.blendingEnabled = YES;
                out.rgbBlendOperation = operation(s->eqRGB);
                out.alphaBlendOperation = operation(s->eqAlpha);
                out.sourceRGBBlendFactor = factor(s->srcRGB);
                out.destinationRGBBlendFactor = factor(s->dstRGB);
                out.sourceAlphaBlendFactor = factor(s->srcAlpha);
                out.destinationAlphaBlendFactor = factor(s->dstAlpha);
            }
        }
        auto layout = [MTLVertexDescriptor vertexDescriptor];
        for (MTLVertexAttribute *a in p.vertex.vertexAttributes) {
            if (!a.active)
                continue;
            unsigned i = unsigned(a.attributeIndex);
            auto &v = attrs[i];
            unsigned slot = v.bufferId ? i : 30;
            layout.attributes[i].bufferIndex = slot;
            layout.attributes[i].format =
                v.bufferId ? MTLVertexFormat(MTLVertexFormatFloat + v.components - 1) : MTLVertexFormatFloat4;
            layout.attributes[i].offset = v.bufferId ? v.offset : i * 16;
            layout.layouts[slot].stride = v.bufferId ? v.stride : 32 * 16;
            layout.layouts[slot].stepRate = v.bufferId ? std::max(1u, v.divisor) : 0;
            layout.layouts[slot].stepFunction = !v.bufferId ? MTLVertexStepFunctionConstant
                                                : v.divisor ? MTLVertexStepFunctionPerInstance
                                                            : MTLVertexStepFunctionPerVertex;
        }
        d.vertexDescriptor = layout;
        NSError *problem = nil;
        state = [device newRenderPipelineStateWithDescriptor:d error:&problem];
        if (!state)
            return fail(problem.localizedDescription.UTF8String);
    }
    [encoder setRenderPipelineState:state];
    if (!p.strides.empty()) {
        const unsigned control[3] = {unsigned(recording),s->first,s->count};
        [encoder setVertexBytes:control length:sizeof(control) atIndex:29];
        for (unsigned i = 0; i < p.strides.size(); ++i) {
            auto &out = capture.outputs[i];
            auto buffer = recording ? buffers[out.id] : [device newBufferWithLength:4 options:MTLResourceStorageModePrivate];
            [encoder setVertexBuffer:buffer offset:recording ? out.offset : 0 atIndex:24+i];
            if (recording) {
                unsigned size = s->count*s->instances*p.strides[i];
                out.offset += size;
                out.length -= size;
            }
        }
    }
    for (MTLVertexAttribute *a in p.vertex.vertexAttributes) {
        if (!a.active)
            continue;
        unsigned i = unsigned(a.attributeIndex);
        if (attrs[i].bufferId)
            [encoder setVertexBuffer:buffers[attrs[i].bufferId] offset:0 atIndex:i];
        else
            [encoder setVertexBytes:defaults length:32 * 16 atIndex:30];
    }
    if (!length && fragmentLength) {
        constants = fragment;
        length = fragmentLength;
    }
    if (length > 4096) {
        // A material version alone misses light, camera and matrix changes.
        // Keep one immutable snapshot per pipeline program for in-flight draws.
        if (p.uniforms.length != size_t(length) || std::memcmp(p.uniforms.contents, constants, length))
            p.uniforms = [device newBufferWithBytes:constants length:length options:MTLResourceStorageModeShared];
        if (!p.uniforms) return fail("uniform buffer allocation failed");
        [encoder setVertexBuffer:p.uniforms offset:0 atIndex:28];
        [encoder setFragmentBuffer:p.uniforms offset:0 atIndex:28];
    } else if (length) {
        [encoder setVertexBytes:constants length:length atIndex:28];
        [encoder setFragmentBytes:constants length:length atIndex:28];
    }
    for (int i = 0; slots && i < 64; i++)
        if (slots[i]) {
            auto &t = textures[slots[i]];
            if (!t.image || i % 32 >= 16)
                return fail("invalid texture slot");
            if (!t.sampler)
                t.sampler = [device newSamplerStateWithDescriptor:t.sampling];
            if (i < 32) {
                [encoder setVertexTexture:t.image atIndex:i];
                [encoder setVertexSamplerState:t.sampler atIndex:i];
            } else {
                [encoder setFragmentTexture:t.image atIndex:i - 32];
                [encoder setFragmentSamplerState:t.sampler atIndex:i - 32];
            }
        }
    std::string depthKey(reinterpret_cast<const char *>(&s->depthFunc), 2 * sizeof(unsigned));
    depthKey.append(reinterpret_cast<const char *>(&s->stencilFunc), 7 * sizeof(unsigned));
    auto &ds = depths[depthKey];
    if (!ds) {
        auto d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = s->depthFunc ? MTLCompareFunction(s->depthFunc - 0x200) : MTLCompareFunctionAlways;
        d.depthWriteEnabled = s->depthFunc && s->depthMask;
        if (s->stencilFunc) {
            auto stencil = [MTLStencilDescriptor new];
            stencil.stencilCompareFunction = MTLCompareFunction(s->stencilFunc - 0x200);
            stencil.readMask = s->stencilReadMask;
            stencil.writeMask = s->stencilWriteMask;
            stencil.stencilFailureOperation = stencilOp(s->failOp);
            stencil.depthFailureOperation = stencilOp(s->depthFailOp);
            stencil.depthStencilPassOperation = stencilOp(s->passOp);
            d.frontFaceStencil = stencil;
            d.backFaceStencil = stencil;
        }
        ds = [device newDepthStencilStateWithDescriptor:d];
    }
    if (depth)
        [encoder setDepthStencilState:ds];
    [encoder setStencilReferenceValue:s->stencilRef];
    [encoder setFrontFacingWinding:s->frontFace == 0x901 ? MTLWindingClockwise : MTLWindingCounterClockwise];
    [encoder setCullMode:!s->cullFace ? MTLCullModeNone : s->cullFace == 0x404 ? MTLCullModeFront : MTLCullModeBack];
    [encoder setDepthBias:s->offsetUnits slopeScale:s->offsetFactor clamp:0];
    [encoder setBlendColorRed:s->blendColor[0] green:s->blendColor[1] blue:s->blendColor[2] alpha:s->blendColor[3]];
    [encoder setViewport:MTLViewport{double(s->x), double(s->y), double(s->w), double(s->h), s->nearZ, s->farZ}];
    const Attachment attachment = target.output();
    Image output = textures[attachment.texture].image;
    unsigned level = attachment.level;
    int w = std::max(1, int(output.width >> level)), h = std::max(1, int(output.height >> level));
    int x = s->scissor ? std::max(0, s->sx) : 0, y = s->scissor ? std::max(0, s->sy) : 0;
    if (s->scissor) {
        w = std::min(w, s->sx + s->sw);
        h = std::min(h, s->sy + s->sh);
    }
    if (x >= w || y >= h)
        return 1;
    [encoder setScissorRect:MTLScissorRect{unsigned(x), unsigned(y), unsigned(w - x), unsigned(h - y)}];
    auto mode = s->mode == 4   ? MTLPrimitiveTypeTriangle
                : s->mode == 3 ? MTLPrimitiveTypeLineStrip
                : s->mode == 1 ? MTLPrimitiveTypeLine
                               : MTLPrimitiveTypePoint;
    if (s->indexBuffer)
        [encoder drawIndexedPrimitives:mode
                            indexCount:s->count
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:buffers[s->indexBuffer]
                     indexBufferOffset:s->first
                         instanceCount:s->instances];
    else
        [encoder drawPrimitives:mode vertexStart:s->first vertexCount:s->count instanceCount:s->instances];
    return 1;
}
int transfer(Attachment src, Attachment dst, int x, int y, int x1, int y1, int u, int v, int u1, int v1, unsigned filter) {
    end();
    Image input = textures[src.texture].image, output = textures[dst.texture].image;
    if (!input || !output || input == output || u1 <= u || v1 <= v)
        return fail("invalid color transfer");
    static std::unordered_map<unsigned, id<MTLRenderPipelineState>> pipelines;
    auto &state = pipelines[output.pixelFormat];
    if (!state) {
        auto d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = function(fullscreen, @"fullscreen");
        d.fragmentFunction = function(fullscreen, @"transfer");
        d.colorAttachments[0].pixelFormat = output.pixelFormat;
        NSError *problem = nil;
        state = [device newRenderPipelineStateWithDescriptor:d error:&problem];
        if (!state)
            return fail(problem.localizedDescription.UTF8String);
    }
    auto descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    configure(descriptor.colorAttachments[0], dst, false);
    float w = std::max(1u, unsigned(input.width >> src.level)), h = std::max(1u, unsigned(input.height >> src.level));
    float rect[] = {x / w, y / h, (x1 - x) / w, (y1 - y) / h};
    if (input.textureType != MTLTextureType2D || src.level) {
        input = [input newTextureViewWithPixelFormat:input.pixelFormat
                                         textureType:MTLTextureType2D
                                              levels:NSMakeRange(src.level, 1)
                                              slices:NSMakeRange(src.slice, 1)];
        if (!input)
            return fail("source cannot be viewed as a 2D image");
    }
    auto sampling = [MTLSamplerDescriptor new];
    sampling.minFilter = sampling.magFilter =
        filter == kLinear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    auto pass = [command() renderCommandEncoderWithDescriptor:descriptor];
    [pass setViewport:MTLViewport{double(u), double(v), double(u1 - u), double(v1 - v), 0, 1}];
    [pass setRenderPipelineState:state];
    [pass setFragmentBytes:rect length:sizeof(rect) atIndex:0];
    [pass setFragmentTexture:input atIndex:0];
    [pass setFragmentSamplerState:[device newSamplerStateWithDescriptor:sampling] atIndex:0];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [pass endEncoding];
    return 1;
}
int copy(int key, unsigned level, int dx, int dy, unsigned slice, int x, int y, unsigned w, unsigned h) {
    end();
    auto src = targets[reading].readColor();
    if (!src.texture) return fail("no color read attachment");
    if (textures[src.texture].image.pixelFormat != textures[key].image.pixelFormat)
        return transfer(src, {key, level, slice}, x, y, x + w, y + h, dx, dy, dx + w, dy + h, kNearest);
    auto b = [command() blitCommandEncoder];
    [b copyFromTexture:textures[src.texture].image
              sourceSlice:src.slice
              sourceLevel:src.level
             sourceOrigin:MTLOriginMake(x, y, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:textures[key].image
         destinationSlice:slice
         destinationLevel:level
        destinationOrigin:MTLOriginMake(dx, dy, 0)];
    [b endEncoding];
    return 1;
}
int read(int x, int y, unsigned w, unsigned h, unsigned gl, unsigned type, unsigned alignment, unsigned char *out) {
    if (!out || (gl != kRGBA && gl != kRGBAInteger) || !alignment)
        return fail("invalid read");
    auto src = targets[reading].readColor();
    if (!src.texture) return fail("no color read attachment");
    Image image = textures[src.texture].image;
    if (gl == kRGBAInteger) {
        auto fmt = image.pixelFormat;
        bool sign = type == kInt;
        unsigned n = fmt == (sign ? MTLPixelFormatR32Sint : MTLPixelFormatR32Uint)         ? 1
                     : fmt == (sign ? MTLPixelFormatRG32Sint : MTLPixelFormatRG32Uint)     ? 2
                     : fmt == (sign ? MTLPixelFormatRGBA32Sint : MTLPixelFormatRGBA32Uint) ? 4
                                                                                           : 0;
        if (!n || x < 0 || y < 0 || x + w > image.width || y + h > image.height)
            return fail("integer readback mismatch");
        end();
        unsigned row = (w * n * 4 + 255) & ~255u;
        auto buffer = [device newBufferWithLength:row * h options:MTLResourceStorageModeShared];
        auto b = [command() blitCommandEncoder];
        [b copyFromTexture:image
                         sourceSlice:src.slice
                         sourceLevel:src.level
                        sourceOrigin:MTLOriginMake(x, y, 0)
                          sourceSize:MTLSizeMake(w, h, 1)
                            toBuffer:buffer
                   destinationOffset:0
              destinationBytesPerRow:row
            destinationBytesPerImage:0];
        [b endEncoding];
        if (!submit(true))
            return 0;
        for (unsigned j = 0; j < h; j++)
            for (unsigned i = 0; i < w; i++) {
                uint32_t rgba[] = {0, 0, 0, 1};
                memcpy(rgba, static_cast<unsigned char *>(buffer.contents) + j * row + i * n * 4, n * 4);
                memcpy(out + (j * w + i) * 16, rgba, 16);
            }
        return 1;
    }
    unsigned unit = image.pixelFormat == MTLPixelFormatRGBA32Float   ? 4
                    : image.pixelFormat == MTLPixelFormatRGBA16Float ? 2
                                                                     : 1;
    if (unit == 1 && image.pixelFormat != MTLPixelFormatRGBA8Unorm && image.pixelFormat != MTLPixelFormatRGBA8Unorm_sRGB)
        return fail("readback format mismatch");
    if (x < 0 || y < 0 || x + w > std::max(1u, unsigned(image.width >> src.level)) ||
        y + h > std::max(1u, unsigned(image.height >> src.level)))
        return fail("read outside attachment");
    end();
    unsigned bytes = w * 4 * unit, row = (bytes + 255) & ~255u;
    auto buffer = [device newBufferWithLength:row * h options:MTLResourceStorageModeShared];
    auto b = [command() blitCommandEncoder];
    [b copyFromTexture:image
                     sourceSlice:src.slice
                     sourceLevel:src.level
                    sourceOrigin:MTLOriginMake(x, y, 0)
                      sourceSize:MTLSizeMake(w, h, 1)
                        toBuffer:buffer
               destinationOffset:0
          destinationBytesPerRow:row
        destinationBytesPerImage:0];
    [b endEncoding];
    if (!submit(true))
        return 0;
    unsigned targetUnit = type == kFloat ? 4 : 1;
    for (unsigned i = 0; i < h; i++) {
        auto dst = out + i * ((w * 4 * targetUnit + alignment - 1) / alignment * alignment);
        auto data = static_cast<unsigned char *>(buffer.contents) + i * row;
        if (targetUnit == unit) {
            memcpy(dst, data, bytes);
            continue;
        }
        for (unsigned c = 0; c < w * 4; c++) {
            float v;
            if (unit == 4)
                memcpy(&v, data + c * 4, 4);
            else if (unit == 2) {
                _Float16 half;
                memcpy(&half, data + c * 2, 2);
                v = half;
            } else
                v = data[c] / 255.f;
            if (targetUnit == 4)
                memcpy(dst + c * 4, &v, 4);
            else
                dst[c] = std::lround(std::clamp(v, 0.f, 1.f) * 255);
        }
    }
    return 1;
}
struct Read {
    unsigned stride, bytes, offset, height;
    std::vector<unsigned char> packed;
};
std::unordered_map<unsigned, Read> reads;
} // namespace backend

int fullscreenProgram(int key, const char *source, const char *entry) {
    backend::Program p{};
    p.vertex = backend::function(backend::fullscreen, @"fullscreen");
    p.fragment = backend::function(source ? source : backend::fullscreen, [NSString stringWithUTF8String:entry]);
    if (!p.vertex || !p.fragment) return 0;
    backend::programs[key] = std::move(p);
    return 1;
}

int feedbackLayout(int key,const std::vector<int> &strides) {
    if (strides.empty() || strides.size()>4) return 0;
    for (int stride : strides) if (stride <= 0 || stride > 256 || stride%4) return 0;
    backend::programs.at(key).strides = strides;
    return 1;
}

void install(Driver &d) {
    d.Error = []() { return backend::error.c_str(); };
    d.Init = backend::init;
    d.RaySupport = []() { return 0u; };
    d.Resize = backend::resize;
    d.Program = backend::program;
    d.PointProgram = [](int, const char *, const char *, const char *) {
        return backend::fail("geometry shader not supported");
    };
    d.DeleteProgram = [](int key) {
        backend::programs.erase(key);
        return 1;
    };
    d.Buffer = [](int key, int length, const void *data) {
        auto &b = backend::buffers[key];
        b = data ? [backend::device newBufferWithBytes:data length:length options:MTLResourceStorageModeShared]
                 : [backend::device newBufferWithLength:length options:MTLResourceStorageModeShared];
        return b ? 1 : backend::fail("buffer allocation");
    };
    d.DeleteBuffer = [](int key) {
        backend::buffers.erase(key);
        return 1;
    };
    d.Draw = backend::draw;
    d.Flush = []() { return backend::submit(false); };
    d.Present = backend::present;
    d.Storage = backend::storage;
    d.Pixels = backend::pixels;
    d.TexParameter = backend::parameter;
    d.GenerateMipmaps = [](int key) {
        backend::end();
        auto b = [backend::command() blitCommandEncoder];
        [b generateMipmapsForTexture:backend::textures[key].image];
        [b endEncoding];
        return 1;
    };
    d.DeleteTexture = [](int key) {
        backend::end();
        backend::textures.erase(key);
        return 1;
    };
    d.BindFramebuffer = [](unsigned target, int key) {
        if (target != kReadFBO && backend::current != key) {
            backend::end();
            backend::current = key;
        }
        if (target == kReadFBO || target == kFBO)
            backend::reading = key;
        return 1;
    };
    d.Attach = [](unsigned target, unsigned which, int key, unsigned level, unsigned slice) {
        backend::end();
        auto &f = backend::targets[target == kReadFBO ? backend::reading : backend::current];
        if (which >= kColor0 && which < kColor0 + backend::maxColors)
            f.colors[which - kColor0] = {key, level, slice};
        else if (which == kDepthStencilAttachment || which == 0x8D00 || which == 0x8D20)
            f.depth = {key, level, slice};
        else return backend::fail("invalid framebuffer attachment");
        return 1;
    };
    d.DrawBuffers = [](unsigned count, const unsigned *list) {
        if (count > backend::maxColors || (count && !list)) return backend::fail("invalid draw buffer count");
        unsigned mask = 0;
        for (unsigned i = 0; i < count; ++i) {
            if (!list[i]) continue;
            if (list[i] != kColor0 + i && !(backend::current == 0 && i == 0 && list[i] == 0x405))
                return backend::fail("invalid draw buffer location");
            mask |= 1u << i;
        }
        auto &f = backend::targets[backend::current];
        if (mask != f.drawMask) backend::end();
        f.drawMask = mask;
        return 1;
    };
    d.ReadBuffer = [](unsigned which) {
        if (!backend::reading && which == 0x405) which = kColor0;
        if (which && (which < kColor0 || which >= kColor0 + backend::maxColors))
            return backend::fail("invalid read buffer");
        backend::targets[backend::reading].readIndex = which ? int(which - kColor0) : -1;
        return 1;
    };
    d.DeleteFramebuffer = [](int key) {
        backend::end();
        backend::targets.erase(key);
        return 1;
    };
    d.Clear = backend::clear;
    d.CopyTexture = backend::copy;
    d.ReadPixels = backend::read;
    d.QueueRead = [](unsigned key, int x, int y, unsigned w, unsigned h, unsigned gl, unsigned type, unsigned stride,
                     unsigned offset) {
        unsigned bytes = w * (type == kFloat ? 16 : 4);
        if (stride < bytes)
            return backend::fail("read stride too short");
        auto &data = backend::reads[key];
        data = {stride, bytes, offset, h, {}};
        data.packed.resize(bytes * h);
        return backend::read(x, y, w, h, gl, type, 1, data.packed.data());
    };
    d.ResolveRead = [](unsigned key, unsigned n, unsigned char *dst) {
        auto &data = backend::reads[key];
        if (!data.height || n < data.offset + (data.height - 1) * data.stride + data.bytes)
            return backend::fail("read length");
        for (unsigned i = 0; i < data.height; i++)
            memcpy(dst + data.offset + i * data.stride, data.packed.data() + i * data.bytes, data.bytes);
        backend::reads.erase(key);
        return 1;
    };
    d.Blit = [](int x, int y, int x1, int y1, int u, int v, int u1, int v1, unsigned mask, unsigned filter) {
        auto dst = backend::targets[backend::current].colors[0];
        if (mask != kColorBit)
            return backend::fail("depth blit unavailable");
        if (x1 - x != u1 - u || y1 - y != v1 - v || x1 <= x || y1 <= y)
            return backend::transfer(backend::targets[backend::reading].readColor(), dst, x, y, x1, y1, u, v, u1, v1, filter);
        return backend::copy(dst.texture, dst.level, u, v, dst.slice, x, y, x1 - x, y1 - y);
    };
}
} // namespace gea::metal

// The desktop GLContext compiler adapters share the existing driver ABI.
// Buffer writes are encoded in queue order, so a later upload cannot change
// the bytes seen by a draw that has already been encoded.
namespace gea::metal::backend {
bool range(id<MTLBuffer> buffer, double offset, double size) {
    return buffer && offset >= 0 && size >= 0 && offset <= buffer.length &&
           size <= buffer.length - offset && offset == floor(offset) && size == floor(size);
}
int copyBytes(id<MTLBuffer> src, double from, id<MTLBuffer> dst, double to, double size) {
    if (!range(src, from, size) || !range(dst, to, size)) return fail("invalid buffer copy");
    if (!size) return 1;
    end();
    auto blit = [command() blitCommandEncoder];
    [blit copyFromBuffer:src sourceOffset:NSUInteger(from) toBuffer:dst destinationOffset:NSUInteger(to) size:NSUInteger(size)];
    [blit endEncoding];
    return 1;
}
int subBuffer(int id, int offset, int size, void *data) {
    auto dst = buffers[id];
    if (!range(dst, offset, size) || (size && !data)) return fail("invalid buffer upload");
    if (!size) return 1;
    auto staging = [device newBufferWithBytes:data length:size options:MTLResourceStorageModeShared];
    return copyBytes(staging, 0, dst, offset, size);
}
int copyBuffer(int src, double from, int dst, double to, double size) {
    return copyBytes(buffers[src], from, buffers[dst], to, size);
}
int bufferRead(int id, double offset, double size, void *out) {
    auto src = buffers[id];
    if (!range(src, offset, size) || (size && !out)) return fail("invalid buffer read");
    if (!size) return 1;
    command();
    if (!submit(true)) return 0;
    memcpy(out, static_cast<const char *>(src.contents) + NSUInteger(offset), NSUInteger(size));
    return 1;
}
int pauseFeedback(int pause) {
    if (!capture.active || capture.paused == bool(pause)) return fail("invalid feedback pause");
    end();
    capture.paused = pause;
    return 1;
}
unsigned checkFramebuffer(int target) {
    const auto &f = targets[target == kReadFBO ? reading : current];
    bool attached = false;
    auto valid = [&](Attachment a) {
        if (!a.texture) return true;
        attached = true;
        const auto it = textures.find(a.texture);
        if (it == textures.end()) return false;
        auto image = it->second.image;
        return image && a.level < image.mipmapLevelCount &&
               a.slice < (image.textureType == MTLTextureTypeCube ? 6 : std::max(image.depth, image.arrayLength));
    };
    for (auto color : f.colors) if (!valid(color)) return 0x8CD6;
    if (!valid(f.depth)) return 0x8CD6;
    return attached ? 0x8CD5 : 0x8CD7;
}
id<MTLSharedEvent> signal;
unsigned serial;
unsigned fence() {
    end();
    if (!signal) signal = [device newSharedEvent];
    if (!signal) return fail("Metal shared event unavailable");
    [command() encodeSignalEvent:signal value:++serial];
    return submit(false) ? serial : 0;
}
int wait() {
    command();
    return submit(true);
}
int complete(unsigned value, int blocking) {
    if (!signal || !value || value > serial) return fail("unknown fence");
    if (blocking && signal.signaledValue < value && !wait()) return 0;
    return signal.signaledValue >= value ? 1 : 2;
}
} // namespace gea::metal::backend

namespace gea::metal {
void *lookup(const Driver &driver, const char *name) {
#define ENTRY(key, fn) if (!strcmp(name, "dx" #key)) return reinterpret_cast<void *>(fn)
#define DRIVER(key) ENTRY(key, driver.key)
    DRIVER(Error);
    DRIVER(RaySupport);
    DRIVER(Resize);
    DRIVER(Program);
    DRIVER(DeleteProgram);
    DRIVER(Buffer);
    DRIVER(DeleteBuffer);
    DRIVER(Draw);
    DRIVER(Flush);
    DRIVER(Present);
    DRIVER(Storage);
    DRIVER(Pixels);
    DRIVER(TexParameter);
    DRIVER(GenerateMipmaps);
    DRIVER(DeleteTexture);
    DRIVER(BindFramebuffer);
    DRIVER(Attach);
    DRIVER(DrawBuffers);
    DRIVER(ReadBuffer);
    DRIVER(DeleteFramebuffer);
    DRIVER(Clear);
    DRIVER(CopyTexture);
    DRIVER(ReadPixels);
    DRIVER(QueueRead);
    DRIVER(ResolveRead);
    DRIVER(Blit);
    ENTRY(Name, +[]() { return backend::device.name.UTF8String; });
    ENTRY(QuerySupport, +[]() { return 0u; });
    ENTRY(Samples, +[](int) { return 1u; });
    ENTRY(SubBuffer, backend::subBuffer);
    ENTRY(CopyBuffer, backend::copyBuffer);
    ENTRY(BufferRead, backend::bufferRead);
    ENTRY(DropRead, +[](unsigned key) { backend::reads.erase(key); return 1; });
    ENTRY(BeginFeedback, backend::beginFeedback);
    ENTRY(PauseFeedback, backend::pauseFeedback);
    ENTRY(EndFeedback, backend::endFeedback);
    ENTRY(RasterizerDiscard, backend::rasterizerDiscard);
    ENTRY(CheckFramebuffer, backend::checkFramebuffer);
    ENTRY(Wait, backend::wait);
    ENTRY(Fence, backend::fence);
    ENTRY(Complete, backend::complete);
#undef DRIVER
#undef ENTRY
    throw std::runtime_error(std::string("Unavailable Metal context function: ") + name);
}
}
