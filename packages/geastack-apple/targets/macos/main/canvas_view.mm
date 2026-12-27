#import "canvas_view.h"
#include "pointer_modifiers.h"

#include "ui/tree_internal.h"
#include "canvas.h"
#include "events.h"
#include "host/display_orientation.h"
#include "pixel.h"

#include <algorithm>
#import <IOSurface/IOSurfaceRef.h>
#include <cmath>

extern "C" void gea_macos_touch_set_state(int touching, int x, int y);


@implementation GeaCanvasView {
	// IOSurfaces handed to Core Animation, reused once it is done with them.
	NSMutableArray *_surfaces;
}

- (instancetype)initWithFrame:(NSRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		_nodeId = -1;
		self.wantsLayer = YES;
		self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
	}
	return self;
}

// Stay UNFLIPPED. The canvas pixel buffer is stored top-down (row 0 = top),
// which is what CGContextDrawImage expects when the destination context uses
// default Quartz (bottom-up) coords. Setting isFlipped:YES would make AppKit
// apply an implicit Y-inversion and the image would render upside-down. The
// renderer that positions this view already converts CSS top-left coords to
// AppKit bottom-left when computing our frame, so unflipped is correct.
- (BOOL)isFlipped { return NO; }

// Mouse → framework touch events, mirroring the iOS renderer's dispatchTouch
// flow. Canvas apps (maps, games) read gesture coordinates off onPointerDown/
// Move/Up — the AppKit click recognizer only fires coordinate-less presses, so
// without this a drag never pans and every tap lands at 0,0. The recognizer's
// delegate declines canvas views, so events arrive here exactly once.
- (BOOL)acceptsFirstMouse:(NSEvent *)event
{
	(void)event;
	return YES;
}

// View point (bottom-up) → top-down surface coords, scaled to the canvas
// pixel grid (drawRect stretches the canvas into the view bounds, so input
// must apply the inverse of that stretch to stay aligned).
- (BOOL)canvasPoint:(NSEvent *)event x:(int *)outX y:(int *)outY
{
	if (self.nodeId < 0) return NO;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (self.nodeId >= tree.nodeCount()) return NO;
	const auto *canvas = tree.canvas(self.nodeId);
	const NSRect bounds = self.bounds;
	if (!canvas || bounds.size.width <= 0 || bounds.size.height <= 0) return NO;
	const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
	const double scaleX = canvas->width() / bounds.size.width;
	const double scaleY = canvas->height() / bounds.size.height;
	*outX = std::clamp((int)std::lround(p.x * scaleX), 0, canvas->width() - 1);
	*outY = std::clamp((int)std::lround((bounds.size.height - 1 - p.y) * scaleY), 0, canvas->height() - 1);
	return YES;
}

// Presses and drags on a canvas reach it through the root's press recognizer,
// as on every other element: the same DOM pointer events, page coordinates
// and modifier keys.

// A mouse has a position without a press, which a touch screen does not: a
// hover move goes straight to the canvas as a pointermove with no buttons
// (the touch runtime would take any Move for a drag), so a game's cursor
// follows the mouse.
- (void)updateTrackingAreas
{
	[super updateTrackingAreas];
	for (NSTrackingArea *area in self.trackingAreas)
		if (area.owner == self) [self removeTrackingArea:area];
	[self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
	                                                   options:(NSTrackingMouseMoved | NSTrackingActiveInKeyWindow |
	                                                            NSTrackingInVisibleRect)
	                                                     owner:self
	                                                  userInfo:nil]];
}

- (void)mouseMoved:(NSEvent *)event
{
	int x = 0;
	int y = 0;
	if (![self canvasPoint:event x:&x y:&y]) return;
	gea::framework::events::PointerEvent pe{};
	pe.type = gea::framework::events::PointerEventType::TouchMove;
	gea::macos::applyPointerModifiers(pe);
	pe.button = -1;
	pe.buttons = 0;
	pe.targetId = self.nodeId;
	pe.pointerId = 1;
	pe.primary = true;
	pe.x = pe.clientX = pe.pageX = pe.screenX = x;
	pe.y = pe.clientY = pe.pageY = pe.screenY = y;
	gea::embedded::ui::Tree::instance().dispatchEvent(pe);
}

// The canvas pixels as an RGBA image that owns its bytes, or NULL.
- (CGImageRef)copyCanvasImage CF_RETURNS_RETAINED
{
	if (self.nodeId < 0) return NULL;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (self.nodeId >= tree.nodeCount()) return NULL;
	const auto *canvas = tree.canvas(self.nodeId);
	if (!canvas) return NULL;
	const gea::framework::graphics::pixel::native_t *src = canvas->pixels();
	const int w = canvas->width();
	const int h = canvas->height();
	if (!src || w <= 0 || h <= 0) return NULL;

	const size_t bytes = (size_t)w * (size_t)h * 4;
	CFMutableDataRef data = CFDataCreateMutable(kCFAllocatorDefault, (CFIndex)bytes);
	if (!data) return NULL;
	CFDataSetLength(data, (CFIndex)bytes);
	std::uint8_t *dst = CFDataGetMutableBytePtr(data);
	for (int i = 0; i < w * h; i++) {
		int r, g, b, a;
		gea::framework::graphics::pixel::unpackNative8(src[i], &r, &g, &b, &a);
		dst[i * 4 + 0] = static_cast<std::uint8_t>(r);
		dst[i * 4 + 1] = static_cast<std::uint8_t>(g);
		dst[i * 4 + 2] = static_cast<std::uint8_t>(b);
		dst[i * 4 + 3] = static_cast<std::uint8_t>(a);
	}

	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
	CFRelease(data);
	const uint32_t bitmapInfo = (uint32_t)kCGImageAlphaLast | (uint32_t)kCGBitmapByteOrder32Big;
	CGImageRef img = CGImageCreate((size_t)w, (size_t)h, 8, 32, (size_t)w * 4,
	                               cs, bitmapInfo,
	                               provider, NULL, false, kCGRenderingIntentDefault);
	CGDataProviderRelease(provider);
	CGColorSpaceRelease(cs);
	return img;
}

// The pixels go to the layer as an IOSurface: the render server reads it in
// place, in the GPU's own premultiplied BGRA, and colour-matches it from sRGB
// on the GPU. A CGImage as contents was converted and copied on the main
// thread every frame, and drawing in drawRect waited on the backing store;
// either kept a live plot from leaving the main thread free for clicks.
- (BOOL)wantsUpdateLayer { return YES; }

- (void)updateLayer
{
	if (self.nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (self.nodeId >= tree.nodeCount()) return;
	const auto *canvas = tree.canvas(self.nodeId);
	if (!canvas) return;
	const gea::framework::graphics::pixel::native_t *src = canvas->pixels();
	const int w = canvas->width();
	const int h = canvas->height();
	if (!src || w <= 0 || h <= 0) return;

	// A surface the render server is not showing or reading; at most four.
	if (!_surfaces) _surfaces = [NSMutableArray array];
	IOSurfaceRef surface = nullptr;
	const id shown = self.layer.contents;
	for (id candidate in _surfaces) {
		IOSurfaceRef s = (__bridge IOSurfaceRef)candidate;
		if (static_cast<int>(IOSurfaceGetWidth(s)) != w || static_cast<int>(IOSurfaceGetHeight(s)) != h) continue;
		if (candidate == shown || IOSurfaceIsInUse(s)) continue;
		surface = s;
		break;
	}
	if (!surface) {
		NSIndexSet *stale = [_surfaces indexesOfObjectsPassingTest:^BOOL(id obj, NSUInteger, BOOL *) {
			IOSurfaceRef s = (__bridge IOSurfaceRef)obj;
			return static_cast<int>(IOSurfaceGetWidth(s)) != w || static_cast<int>(IOSurfaceGetHeight(s)) != h;
		}];
		[_surfaces removeObjectsAtIndexes:stale];
	}
	if (!surface && _surfaces.count < 4) {
		NSDictionary *properties = @{
			(id)kIOSurfaceWidth: @(w),
			(id)kIOSurfaceHeight: @(h),
			(id)kIOSurfaceBytesPerElement: @4,
			(id)kIOSurfacePixelFormat: @(static_cast<std::uint32_t>('BGRA')),
		};
		IOSurfaceRef created = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
		if (created) {
			CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
			if (CFPropertyListRef tag = CGColorSpaceCopyPropertyList(srgb)) {
				IOSurfaceSetValue(created, kIOSurfaceColorSpace, tag);
				CFRelease(tag);
			}
			CGColorSpaceRelease(srgb);
			[_surfaces addObject:(__bridge_transfer id)created];
			surface = created;
		}
	}
	if (!surface || IOSurfaceLock(surface, 0, nullptr) != 0) return;
	auto *base = static_cast<std::uint8_t *>(IOSurfaceGetBaseAddress(surface));
	const std::size_t stride = IOSurfaceGetBytesPerRow(surface);
	// One core cannot convert a large canvas in a frame: rows in slices on all.
	constexpr int kRowsPerSlice = 64;
	const int slices = (h + kRowsPerSlice - 1) / kRowsPerSlice;
	dispatch_apply(static_cast<size_t>(slices), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t slice) {
		const int y0 = static_cast<int>(slice) * kRowsPerSlice;
		const int y1 = std::min(h, y0 + kRowsPerSlice);
		for (int y = y0; y < y1; ++y) {
			const auto *in = src + static_cast<std::size_t>(y) * w;
			std::uint8_t *out = base + static_cast<std::size_t>(y) * stride;
			for (int x = 0; x < w; ++x) {
				int r, g, b, a;
				gea::framework::graphics::pixel::unpackNative8(in[x], &r, &g, &b, &a);
				if (a != 255) {
					r = (r * a + 127) / 255;
					g = (g * a + 127) / 255;
					b = (b * a + 127) / 255;
				}
				out[x * 4 + 0] = static_cast<std::uint8_t>(b);
				out[x * 4 + 1] = static_cast<std::uint8_t>(g);
				out[x * 4 + 2] = static_cast<std::uint8_t>(r);
				out[x * 4 + 3] = static_cast<std::uint8_t>(a);
			}
		}
	});
	IOSurfaceUnlock(surface, 0, nullptr);
	self.layer.contentsGravity = kCAGravityResize;
	self.layer.contents = (__bridge id)surface;
}

// Drawing into a context (a snapshot of the view hierarchy) still works.
- (void)drawRect:(NSRect)dirtyRect
{
	(void)dirtyRect;
	CGImageRef img = [self copyCanvasImage];
	if (!img) return;
	CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
	CGContextDrawImage(ctx, NSRectToCGRect(self.bounds), img);
	CGImageRelease(img);
}

@end
