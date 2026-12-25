#include <cstdio>
#include "host/files.h"
#include "host/menu_bar.h"
#include "host/menu_bar.h"
#include "host/system.h"
#include "host/timers.h"
#include "host/worker.h"
#include "ui/tree_events.h"
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <GameController/GameController.h>
#import <QuartzCore/CADisplayLink.h>
#include <atomic>
#include <thread>

#if defined(GEA_NATIVE_DEBUGGER) && GEA_NATIVE_DEBUGGER
extern void gea_macos_debugger_start();
#endif

#include "font_registry.h"
#include "macos_native_shell.h"
#include "macos_prerender.h"
#include "macos_renderer.h"
#include "macos_background_test.h"
#include "press_bridge.h"
#include "thermalright_hid_display.h"

// Optional app-owned process cleanup, before the native runtime/static teardown.
// No callback on a skin replacement; this is actual process exit.
extern "C" __attribute__((weak)) void gea_native_application_terminate() {}
namespace {
void geaRetireNativeProcess() noexcept {
 static bool retired = false; // Actual process exit on the application thread.
 if (retired) return;
 retired = true;
 try { gea_native_application_terminate(); }
 catch (...) { std::fputs("Gea: application termination callback failed; retiring SDK callbacks\n", stderr); }
 try { gea::host::retireScheduledCallbacks(); }
 catch (...) { std::fputs("Gea: scheduled callback retirement failed\n", stderr); }
 gea::embedded::ui::retireNativeEventRealm();
 try { gea::host::workers::retireMainContext(); }
 catch (...) { std::fputs("Gea: main Context retirement failed\n", stderr); }
}
struct GeaNativeTerminationGuard {
 ~GeaNativeTerminationGuard(){geaRetireNativeProcess();}
};
}

namespace gea::macos { void installWifiDriver(); int nodeIdForView(NSView *view); }

#include "app.h"
#include "css/declarative.h"
#include "css/engine.h"
#include "display.h"
#if __has_include("platform/prerender_video.h")
#include "platform/prerender_video.h"
#define GEA_MACOS_PRERENDER_VIDEO 1
#endif
#include "platform/file_cache.h"
#include "ui/document.h"
#include "ui/node.h"
#include "ui/node_model.h"
#include "ui/style.h"
#include "ui/tree_internal.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <iostream>
#include <string>
#include <unistd.h>
#include "gea_appkit_host.h"

extern "C" int gea_embedded_now_ms(void);
// Headless text-input driver used by GEA_MACOS_SYNTH_INPUT (press_bridge.mm).
extern "C" int gea_macos_fire_input_for_node(int nodeId, const char *text);

static void gea_macos_smoke_log(const char *message)
{
	const char *path = std::getenv("GEA_MACOS_MAIN_SMOKE_LOG");
	if (!path || path[0] == '\0') return;
	if (FILE *file = std::fopen(path, "a")) {
		std::fprintf(file, "%s\n", message);
		std::fclose(file);
	}
}

// Apple-native apps (those importing @geajs/apple/*) make geatsc emit this
// handle-table bridge header plus Objective-C++ app modules. When present, this
// file is built in apple-native mode: __gea_top_level (run from Application::init)
// builds a real AppKit object graph and calls AppKit::installRootView, which we
// implement at the bottom of this file to swap the window's content view.
#if __has_include("gea/apple/native_bridge.h")
#include "gea/apple/native_bridge.h"
#define GEA_MACOS_HAS_APPLE_NATIVE_BRIDGE 1
#endif

// App-owned controls consume ordinary Gea events. AppKit supplies only the
// window and text services, including keyboard layout and IME composition.
static int geaCustomInputRoot()
{
 auto &tree = gea::embedded::ui::Tree::instance();
 for (int i=0;i<tree.nodeCount();++i)
  if (std::strcmp(tree.getAttribute(i,"data-gea-inputs"),"true")==0) return i;
 return -1;
}
// Keyboard routing is available to ordinary mounted native apps as well as
// app-owned custom editors. Do not widen the pointer/custom-editor contract.
static int geaKeyboardInputRoot() {
 const int custom=geaCustomInputRoot();
 return custom>=0?custom:gea::embedded::ui::Tree::instance().mountedRoot();
}
static int geaKeyboardTarget(int root) {
 auto &tree=gea::embedded::ui::Tree::instance();
 const int active=tree.activeInputId();
 for(int id=active;id>=0 && id<tree.nodeCount();id=tree.node(id).parent)
  if(id==root)return active;
 return root;
}
#include "macos_key_event.h"
#include "macos_content_view.h"
#include "macos_windows.h"

// The app's main window: lets a `data-window-drag` element of the app's own
// top bar move it, as a `<window>`'s does.
@interface GeaMainWindow : NSWindow
@end

@implementation GeaMainWindow
- (void)sendEvent:(NSEvent *)event
{
	if (event.type == NSEventTypeLeftMouseDown &&
	    [GeaWindows dragMainWindow:self withEvent:event root:gea::embedded::ui::Tree::instance().mountedRoot()])
		return;
	if (event.type == NSEventTypeLeftMouseDown) gea::macos::endEditingForExtensionPress(self.contentView, event);
	[super sendEvent:event];
}
@end
// The app's `cssDevicePixelRatio` (window.json): points per CSS px, 1 unless
// the app declares another. The window size stays in points.
static double gMacosCssDevicePixelRatio = 1.0;
// Authored silhouettes own their press layer; a rectangular engine fill would
// paint outside their transparent corners. Ancestors cover image/text hits.
static bool geaOwnsContourPress(int x, int y) {
 auto &tree=gea::embedded::ui::Tree::instance();
 for (int id=tree.hitTestNode(x,y);id>=0;id=tree.node(id).parent)
  if (std::strcmp(tree.getAttribute(id,"data-gea-contour"),"true")==0) return true;
 return false;
}
@implementation GeaContentView
- (instancetype)initWithFrame:(NSRect)frame {
 if ((self = [super initWithFrame:frame])) _geaHostedRoot = -1;
 return self;
}
// The keyboard root of this view: a `<window>`'s node for the content view of
// that window (macos_windows.mm), else the main window's (custom editor or
// mounted root). App-owned editors (data-gea-inputs) belong to the main window.
- (int)geaInputRoot { return self.geaHostedRoot >= 0 ? self.geaHostedRoot : geaKeyboardInputRoot(); }
- (int)geaCustomRoot { return self.geaHostedRoot >= 0 ? -1 : geaCustomInputRoot(); }
// Optional app cursor is scoped to the content bounds; AppKit restores the
// standard pointer over the title bar, other windows, and other applications.
- (void)resetCursorRects {
 [super resetCursorRects];
 static NSCursor *cursor = nil;
 static dispatch_once_t once;
 dispatch_once(&once, ^{
  NSString *path = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"window.json"];
  NSData *data = [NSData dataWithContentsOfFile:path];
  NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![config isKindOfClass:[NSDictionary class]]) return;
  NSDictionary *window = config[@"window"] ?: config;
  NSDictionary *spec = window[@"cursor"];
  if (![spec isKindOfClass:[NSDictionary class]]) return;
  // "none": no system pointer over the content (an app that draws its own).
  if ([spec[@"style"] isEqual:@"none"]) {
   cursor = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithSize:NSMakeSize(1, 1)] hotSpot:NSZeroPoint];
   return;
  }
  if (![spec[@"style"] isEqual:@"angular"]) return;
  CGFloat size = [spec[@"size"] respondsToSelector:@selector(doubleValue)] ? [spec[@"size"] doubleValue] : 28;
  size = std::clamp((double)size, 20.0, 48.0);
  NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(size, size + 6)];
  [image lockFocus];
  NSAffineTransform *transform = [NSAffineTransform transform];
  [transform translateXBy:0 yBy:size + 6];
  [transform scaleXBy:size / 28 yBy:-size / 28];
  [transform concat];
  NSBezierPath *arrow = [NSBezierPath bezierPath];
  [arrow moveToPoint:NSMakePoint(2,2)];
  [arrow lineToPoint:NSMakePoint(23,18)];
  [arrow lineToPoint:NSMakePoint(12,21)];
  [arrow lineToPoint:NSMakePoint(3,29)];
  [arrow closePath];
  [[NSColor colorWithCalibratedRed:0.04 green:0.12 blue:0.16 alpha:1] setFill];
  [arrow fill];
  [[NSColor colorWithCalibratedRed:0.69 green:0.93 blue:0.94 alpha:1] setStroke];
  arrow.lineWidth = 1.6; [arrow stroke];
  NSBezierPath *accent = [NSBezierPath bezierPath];
  [accent moveToPoint:NSMakePoint(5,8)]; [accent lineToPoint:NSMakePoint(16,16)];
  [[NSColor whiteColor] setStroke]; accent.lineWidth = 1; [accent stroke];
  [image unlockFocus];
  cursor = [[NSCursor alloc] initWithImage:image hotSpot:NSMakePoint(2 * size / 28, 2 * size / 28)];
 });
 if (cursor) {
  [self addCursorRect:self.bounds cursor:cursor];
  if (!self.geaCursorMonitor) {
   __weak GeaContentView *weakView = self;
   NSMutableArray<NSCursor *> *frames = [NSMutableArray array];
   for (int i=0;i<16;i++) {
    const double t=i/15.0;
    const double scale=1.0-0.17*std::sin(M_PI*t);
    NSSize size=cursor.image.size;
    NSImage *frame=[[NSImage alloc] initWithSize:size];
    [frame lockFocus];
    const NSPoint hotspot=cursor.hotSpot;
    [cursor.image drawInRect:NSMakeRect(hotspot.x*(1-scale),(size.height-hotspot.y)*(1-scale),size.width*scale,size.height*scale) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [frame unlockFocus];
    [frames addObject:[[NSCursor alloc] initWithImage:frame hotSpot:hotspot]];
   }
   self.geaCursorMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp) handler:^NSEvent *(NSEvent *event) {
    GeaContentView *view=weakView;
    if (!view || event.window!=view.window) return event;
    NSPoint point=[view convertPoint:event.locationInWindow fromView:nil];
    auto &tree=gea::embedded::ui::Tree::instance();
    const bool inside=NSPointInRect(point,view.bounds);
    const int x=std::lround(point.x), y=std::lround(view.bounds.size.height-point.y);
    if (!std::getenv("GEA_MACOS_REPLAY_PLAN") && [view geaCustomRoot]>=0) {
     tree.pointerHover(inside?x:-1,inside?y:-1);
     if (event.type==NSEventTypeLeftMouseDown && inside && !geaOwnsContourPress(x,y)) tree.pointerDown(x,y);
     if (event.type==NSEventTypeLeftMouseUp) { tree.pointerUp(); gea::embedded::ui::StyleSheet::instance().hoverChanged(); }
    }
    if (!inside || event.type!=NSEventTypeLeftMouseDown) return event;
    // Gesture recognizers can consume the up event; never leave a press latched.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,180*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
     if (!(NSEvent.pressedMouseButtons & 1)) {
      gea::embedded::ui::Tree::instance().pointerUp();
      gea::embedded::ui::StyleSheet::instance().hoverChanged();
     }
    });
    for (int i=0;i<16;i++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(i*0.008*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
     GeaContentView *current=weakView;
     if (current.window.isKeyWindow && NSApp.isActive && NSPointInRect([current convertPoint:current.window.mouseLocationOutsideOfEventStream fromView:nil],current.bounds)) [frames[i] set];
    });
    return event;
   }];
  }
 }
}
- (void)updateTrackingAreas {
 [super updateTrackingAreas];
 if (self.geaPointerTracking) [self removeTrackingArea:self.geaPointerTracking];
 self.geaPointerTracking=[[NSTrackingArea alloc] initWithRect:NSZeroRect options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect) owner:self userInfo:nil];
 [self addTrackingArea:self.geaPointerTracking];
}
- (void)mouseExited:(NSEvent *)event {
 if ([self geaCustomRoot]>=0 && !std::getenv("GEA_MACOS_REPLAY_PLAN")) gea::embedded::ui::Tree::instance().pointerHover(-1,-1);
 [super mouseExited:event];
}
- (void)dealloc {
 if (self.geaCursorMonitor) [NSEvent removeMonitor:self.geaCursorMonitor];
}
- (void)geaPollGamepad {
 if (!NSApp.isActive || !self.window.isKeyWindow || [self geaCustomRoot]<0) {
  self.geaGamepadButtons=0; self.geaGamepadRepeat=0; return;
 }
 GCController *controller=nil;
 for (GCController *candidate in GCController.controllers) if (candidate.extendedGamepad) { controller=candidate; break; }
 if (controller!=self.geaActiveController) { self.geaActiveController=controller; self.geaGamepadButtons=0; self.geaGamepadRepeat=0; }
 GCExtendedGamepad *pad=controller.extendedGamepad;
 if (!pad) { self.geaGamepadButtons=0; return; }
 // Axis dead zone, edge-triggered face buttons, delayed directional repeat.
 const bool buttons[]={pad.dpad.up.isPressed || pad.leftThumbstick.yAxis.value>0.55f,
  pad.dpad.down.isPressed || pad.leftThumbstick.yAxis.value < -0.55f,
  pad.dpad.left.isPressed || pad.leftThumbstick.xAxis.value < -0.55f,
  pad.dpad.right.isPressed || pad.leftThumbstick.xAxis.value>0.55f,
  pad.buttonA.isPressed,pad.buttonB.isPressed,pad.buttonY.isPressed,pad.buttonX.isPressed,
  pad.leftShoulder.isPressed,pad.rightShoulder.isPressed,pad.leftTrigger.isPressed,pad.rightTrigger.isPressed,
  pad.leftThumbstickButton.isPressed,pad.rightThumbstickButton.isPressed,pad.buttonMenu.isPressed};
 unsigned int current=0; for(int i=0;i<15;i++) if(buttons[i])current|=1u<<i;
 unsigned int pressed=current & ~self.geaGamepadButtons;
 const NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
 const unsigned int directions=current & 15;
 if(pressed & 15) self.geaGamepadRepeat=now+0.38;
 else if(directions && now>=self.geaGamepadRepeat) { pressed|=directions; self.geaGamepadRepeat=now+0.12; }
 self.geaGamepadButtons=current;
 for(int i=0;i<15;i++) if(pressed & (1u<<i)) [self geaSendKey:2000+i];
}
- (BOOL)isFlipped { return NO; }
// Host extensions put their views in here too, some while the app runs; the
// interface stays above them, and leaves them the mouse where it has nothing.
- (void)addSubview:(NSView *)view {
 if (![self geaPutBelowInterface:view]) [super addSubview:view];
}
- (void)addSubview:(NSView *)view positioned:(NSWindowOrderingMode)place relativeTo:(NSView *)other {
 const BOOL onTop=place==NSWindowAbove && (!other || other==gea::macos::interfaceViewOver(self,view));
 if (!onTop || ![self geaPutBelowInterface:view]) [super addSubview:view positioned:place relativeTo:other];
}
- (BOOL)geaPutBelowInterface:(NSView *)view {
 NSView *interface=self.geaPlacingView ? nil : gea::macos::interfaceViewOver(self,view);
 if (!interface) return NO;
 self.geaPlacingView=YES;
 [super addSubview:view positioned:NSWindowBelow relativeTo:interface];
 self.geaPlacingView=NO;
 return YES;
}
- (NSView *)hitTest:(NSPoint)point { return gea::macos::hitPastInterface(self,point,[super hitTest:point]); }
- (BOOL)acceptsFirstResponder { return [self geaInputRoot]>=0; }
- (BOOL)becomeFirstResponder {const BOOL accepted=[super becomeFirstResponder];if(accepted)gea::macos::nativeRootFocusChanged(self,true,geaKeyboardTarget([self geaInputRoot]));return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)gea::macos::nativeRootFocusChanged(self,false,-1);return accepted;}

- (BOOL)geaDispatchKey:(gea::framework::events::PointerEvent &)event {
 const int root=[self geaInputRoot];if(root<0)return NO;
 // With no focused input inside it, the mounted root leaves the target to the
 // engine, which aims at the app's own element so its onKeyDown runs; aiming
 // at the mount container skipped every app-level key handler. A `<window>`
 // aims at its own first element the same way, then the window itself.
 int target=geaKeyboardTarget(root);
 if(self.geaHostedRoot>=0 && target==root){const int first=gea::embedded::ui::Tree::instance().firstChildOf(root);if(first>=0)target=first;}
 event.targetId=(self.geaHostedRoot<0 && geaCustomInputRoot()<0 && target==root)?-1:target;
 event.target=gea::framework::events::EventTarget(event.targetId);
 event.currentTargetId=root;
 event.currentTarget=gea::framework::events::EventTarget(root);
 gea::embedded::ui::dispatchRootKeyEvent(event, [self geaCustomRoot]>=0);
 return event.defaultPrevented;
}
- (void)geaSendKey:(int)code {
 gea::framework::events::PointerEvent event;
 event.type=gea::framework::events::PointerEventType::KeyDown;event.keyCode=code;event.key=geaKeyNameForKeyCode(code);
 [self geaDispatchKey:event];
}
- (void)keyDown:(NSEvent *)native {
 if([self geaInputRoot]<0){[super keyDown:native];return;}
 auto event=geaNativeKey(native,[self hasMarkedText],false);
 // Preserve the app-owned editor's historical select-all command only there.
 const bool selectAll=[self geaCustomRoot]>=0 && event.metaKey && event.key=="a";
 if(selectAll)event.keyCode=1001;
 if([self geaDispatchKey:event] || selectAll)return;
 // Ordinary native text controls own AppKit text services themselves. Only
 // the explicit app-owned editor root interprets text into Gea attributes.
 if([self geaCustomRoot]<0) {
  // Unhandled navigation and commands retain AppKit's responder defaults.
  // Handled Gea events returned above and cannot also move native focus.
  if(native.keyCode==48) {
   if(event.shiftKey)[self.window selectPreviousKeyView:self];
   else [self.window selectNextKeyView:self];
  } else [super keyDown:native];
  return;
 }
 self.geaInterpretingDispatchedKey=YES;
 @try { [self interpretKeyEvents:@[native]]; }
 @finally { self.geaInterpretingDispatchedKey=NO; }
}
- (void)keyUp:(NSEvent *)native {
 if([self geaInputRoot]<0){[super keyUp:native];return;}
 auto event=geaNativeKey(native,[self hasMarkedText],true);
 [self geaDispatchKey:event];
}
- (void)insertText:(id)text replacementRange:(NSRange)range {
 (void)range;const int root=[self geaCustomRoot];if(root<0)return;
 NSString *value=[text isKindOfClass:[NSAttributedString class]]?[text string]:text;
 auto &tree=gea::embedded::ui::Tree::instance();
 tree.setAttribute(root,"value",value.UTF8String?:"");
 gea::framework::events::PointerEvent event;event.type=gea::framework::events::PointerEventType::Input;event.targetId=root;tree.dispatchEvent(event);
 self.geaMarkedText=nil;
}
- (void)doCommandBySelector:(SEL)selector {
 int code=0;
 if(selector==@selector(deleteBackward:))code=8;
 else if(selector==@selector(deleteForward:))code=46;
 else if(selector==@selector(moveLeft:))code=37;
 else if(selector==@selector(moveRight:))code=39;
 else if(selector==@selector(moveUp:))code=38;
 else if(selector==@selector(moveDown:))code=40;
 else if(selector==@selector(moveToBeginningOfLine:))code=36;
 else if(selector==@selector(moveToEndOfLine:))code=35;
 else if(selector==@selector(insertNewline:))code=13;
 else if(selector==@selector(insertTab:))code=9;
 else if(selector==@selector(cancelOperation:))code=27;
 if(code && !self.geaInterpretingDispatchedKey)[self geaSendKey:code];
}
- (void)paste:(id)sender { (void)sender;NSString *value=[[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];if(value)[self insertText:value replacementRange:NSMakeRange(NSNotFound,0)]; }
- (void)copy:(id)sender {
 (void)sender;const int root=[self geaCustomRoot];if(root<0)return;
 NSString *text=[NSString stringWithUTF8String:gea::embedded::ui::Tree::instance().getAttribute(root,"data-gea-selected-text")];
 if(text.length){NSPasteboard *board=[NSPasteboard generalPasteboard];[board clearContents];[board setString:text forType:NSPasteboardTypeString];}
}
- (void)cut:(id)sender { [self copy:sender];[self geaSendKey:46]; }
- (void)selectAll:(id)sender { (void)sender;[self geaSendKey:1001]; }
- (BOOL)hasMarkedText { return self.geaMarkedText.length>0; }
- (NSRange)markedRange { return [self hasMarkedText]?NSMakeRange(0,self.geaMarkedText.length):NSMakeRange(NSNotFound,0); }
- (NSRange)selectedRange { return NSMakeRange(NSNotFound,0); }
- (void)setMarkedText:(id)text selectedRange:(NSRange)selection replacementRange:(NSRange)replacement {
 (void)selection;(void)replacement;self.geaMarkedText=[text isKindOfClass:[NSAttributedString class]]?text:[[NSAttributedString alloc] initWithString:text];
}
- (void)unmarkText { self.geaMarkedText=nil; }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actual { (void)range;if(actual)*actual=NSMakeRange(NSNotFound,0);return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)point { (void)point;return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actual {
 (void)range;if(actual)*actual=NSMakeRange(NSNotFound,0);return [self.window convertRectToScreen:[self convertRect:self.bounds toView:nil]];
}
@end

static void installStorageProviders()
{
	gea::platform::storage::setMountProvider(+[]() { return true; });
	// A Mac has no card: "/sdcard" is the app's own data directory, the same
	// folder `Files.dataDirectory()` names (on a board both are "/sdcard"), so
	// recordings, caches and app files written there land in Application
	// Support/<app name>. Files the app ships stay readable through the read
	// provider below.
	gea::platform::storage::setPathProvider(+[](const std::string &path) -> std::string {
		if (path != "/sdcard" && !path.starts_with("/sdcard/")) return path;
		const std::string root = gea::host::Files.dataDirectory();
		if (root.empty()) return path;
		return root + path.substr(7);
	});
	gea::platform::storage::setReadPathProvider(+[](const std::string &path) -> std::string {
		if (!path.starts_with("/sdcard/")) return path;
		NSString *relative = [NSString stringWithUTF8String:path.c_str() + 1];
		if (relative == nil || [relative.pathComponents containsObject:@".."]) return path;
		NSString *resource = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:relative];
		if (resource != nil && [NSFileManager.defaultManager isReadableFileAtPath:resource])
			return resource.fileSystemRepresentation;
		return path;
	});
}

@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) GeaContentView *rootView;
@property(nonatomic, strong) NSTimer *frameTimer;
// window.json `vsync: false`: frames run uncapped instead of at the display's cadence.
@property(nonatomic) BOOL vsyncDisabled;
@property(nonatomic) NSUInteger framesInFlight;
@property(nonatomic) BOOL gpuPaced;
@property(nonatomic) CFTimeInterval nextHiddenTick;
@property(nonatomic, strong) CADisplayLink *frameDisplayLink API_AVAILABLE(macos(14.0));
@property(nonatomic, strong) GeaSplitShell *splitShell;
@property(nonatomic, strong) id geaToolbarDelegate; // NSToolbar.delegate is weak; retain it here
@property(nonatomic, assign) BOOL geaDidFinishBoot;
@property(nonatomic, assign) double geaProfileApplicationMs;
- (void)installNativeRootView:(NSView *)view;
- (void)startFrameTimer;
- (void)tick;
- (void)tickAt:(int)timestampMs;
@property(nonatomic) int lastFrameMs;
@property(nonatomic) double geaTraceTick, geaTraceLink, geaTraceTarget;
- (dispatch_block_t)geaBeginGPUFrame;
- (void)updateDisplayLinkRate API_AVAILABLE(macos(14.0));
@end

// Set once the delegate exists so the apple-native AppKit::installRootView entry
// (called from inside Application::init → __gea_top_level) can reach the window.
static __weak AppDelegate *gGeaAppDelegate = nil;

@implementation AppDelegate

- (void)installMainMenu
{
	NSMenu *mainMenu = [[NSMenu alloc] init];

	NSMenuItem *appItem = [[NSMenuItem alloc] init];
	[mainMenu addItem:appItem];
	NSMenu *appMenu = [[NSMenu alloc] init];
	NSString *appName = [[NSProcessInfo processInfo] processName];
	[appMenu addItemWithTitle:[@"About " stringByAppendingString:appName]
	                   action:@selector(orderFrontStandardAboutPanel:)
	            keyEquivalent:@""];
	[appMenu addItem:[NSMenuItem separatorItem]];
	NSMenuItem *hide = [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:appName]
	                                      action:@selector(hide:)
	                               keyEquivalent:@"h"];
	hide.keyEquivalentModifierMask = NSEventModifierFlagCommand;
	NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others"
	                                            action:@selector(hideOtherApplications:)
	                                     keyEquivalent:@"h"];
	hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
	[appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
	[appMenu addItem:[NSMenuItem separatorItem]];
	NSMenuItem *quit = [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:appName]
	                                      action:@selector(terminate:)
	                               keyEquivalent:@"q"];
	quit.keyEquivalentModifierMask = NSEventModifierFlagCommand;
	appItem.submenu = appMenu;

	NSMenuItem *editItem = [[NSMenuItem alloc] init];
	[mainMenu addItem:editItem];
	NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
	[editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
	NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"z"];
	redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
	[editMenu addItem:[NSMenuItem separatorItem]];
	[editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
	[editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
	[editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
	[editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
	editItem.submenu = editMenu;

	NSMenuItem *windowItem = [[NSMenuItem alloc] init];
	[mainMenu addItem:windowItem];
	NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
	[windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
	[windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
	[windowMenu addItem:[NSMenuItem separatorItem]];
	[windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
	windowItem.submenu = windowMenu;
	[NSApp setWindowsMenu:windowMenu];

	[NSApp setMainMenu:mainMenu];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
	(void)note;
	if (self.geaDidFinishBoot) return;
	self.geaDidFinishBoot = YES;
	gea_macos_smoke_log("[gea-macos] applicationDidFinishLaunching");
	gGeaAppDelegate = self;

	// Report the Mac's real link state through the WiFi facade before
	// Application::init — apps gate remote fetches on wifi().connected()
	// (e.g. maps skips tile downloads while it reads false).
	gea::macos::installWifiDriver();
	// macOS has an available host filesystem before app initialization.
	// ImageService gates external reads on this provider just as device targets
	// gate theirs on mounted storage.
	installStorageProviders();
	const bool thermalrightTarget = gea::macos::thermalright::enabled();
	if (!thermalrightTarget) [self installMainMenu];

	// Register any .ttf / .otf the build script copied next to the binary.
	// Done before Application::init so @font-face declarations in the app's
	// CSS resolve to the registered family on first lookup.
	NSString *fontsDir = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"Fonts"];
	gea::macos::registerCustomTtfDirectory(fontsDir);

	// Tell an installed system shell which app this process runs (a no-op
	// without one). The app id comes from CFBundleIdentifier, which
	// Info.plist.in sets to com.gea.<id>.
	{
		NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
		NSString *currentId = [bundleId hasPrefix:@"com.gea."] ? [bundleId substringFromIndex:8] : @"";
		gea::host::system::start(currentId.UTF8String);
	}

	if (thermalrightTarget) {
		NSLog(@"[gea-thermalright] headless display target %dx%d",
		      gea::platform::display::kWidth,
		      gea::platform::display::kHeight);
		// Seed the timer clock with the frame clock before the program's top level
		// runs: a setTimeout scheduled during init otherwise reads the host's
		// steady clock (time since boot) while frames pass time since launch,
		// and its deadline never arrives.
		gea::host::runAnimationFrameCallbacks(gea_embedded_now_ms());
		gea::framework::app::Application::init(gea::platform::display::kWidth,
		                                       gea::platform::display::kHeight);
		[self tick];
		[self startFrameTimer];
		return;
	}

	// Default window size — apps designed for the 410×502 hardware display
	// fit exactly. A per-app `macos.json` (copied into Resources/window.json
	// by the build script) opts into a larger desktop-class layout (e.g.
	// the notes-jsx example uses 1000×640 + transparent title bar so its
	// sidebar vibrancy reaches the top of the window). Env vars still
	// override for layout-debugging without touching the bundle.
	int winW = 410, winH = 502;
	int minW = 200, minH = 200;
	NSString *windowTitle = @"gea";
	BOOL fullSizeContentView = NO;
	BOOL unifiedTitleBar = NO;
	BOOL transparentTitleBar = NO;
	BOOL titleHidden = NO;
	BOOL startFullscreen = NO;
	NSString *appearanceName = nil;

	NSString *cfgPath = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"window.json"];
	NSData *cfgData = [NSData dataWithContentsOfFile:cfgPath];
	if (cfgData) {
		NSError *err = nil;
		id parsed = [NSJSONSerialization JSONObjectWithData:cfgData options:0 error:&err];
		if ([parsed isKindOfClass:[NSDictionary class]]) {
			NSDictionary *cfg = parsed;
			NSDictionary *win = cfg[@"window"] ?: cfg;
			id dpr = cfg[@"cssDevicePixelRatio"];
			if ([dpr respondsToSelector:@selector(doubleValue)] && [dpr doubleValue] > 0) gMacosCssDevicePixelRatio = [dpr doubleValue];
			id w = win[@"width"];   if ([w respondsToSelector:@selector(intValue)]) winW = [w intValue];
			id h = win[@"height"];  if ([h respondsToSelector:@selector(intValue)]) winH = [h intValue];
			id mw = win[@"minWidth"];  if ([mw respondsToSelector:@selector(intValue)]) minW = [mw intValue];
			id mh = win[@"minHeight"]; if ([mh respondsToSelector:@selector(intValue)]) minH = [mh intValue];
			id t  = win[@"title"];  if ([t isKindOfClass:[NSString class]] && [(NSString *)t length] > 0) windowTitle = t;
			id fsc = win[@"fullSizeContentView"]; if ([fsc respondsToSelector:@selector(boolValue)]) fullSizeContentView = [fsc boolValue];
			id ttb = win[@"titleBarTransparent"]; if ([ttb respondsToSelector:@selector(boolValue)]) transparentTitleBar = [ttb boolValue];
			// "unified": the tall title bar of Apple's own apps -- the traffic
			// lights centred in a toolbar-height band that the app's content
			// fills (its top bar sits beside them; `data-window-drag` moves it).
			id tb = win[@"titleBar"];
			if ([tb isKindOfClass:[NSString class]] && [(NSString *)tb isEqualToString:@"unified"]) unifiedTitleBar = YES;
			id tv  = win[@"titleVisibility"];
			if ([tv isKindOfClass:[NSString class]] && [(NSString *)tv isEqualToString:@"hidden"]) titleHidden = YES;
			id ap = win[@"appearance"];
			if ([ap isKindOfClass:[NSString class]]) appearanceName = ap;
			id vs = win[@"vsync"];      if ([vs respondsToSelector:@selector(boolValue)]) self.vsyncDisabled = ![vs boolValue];
			id fs = win[@"fullscreen"]; if ([fs respondsToSelector:@selector(boolValue)]) startFullscreen = [fs boolValue];
		}
	}

	if (const char *e = getenv("GEA_MACOS_WIN_W")) winW = atoi(e);
	if (const char *e = getenv("GEA_MACOS_WIN_H")) winH = atoi(e);
	NSRect frame = NSMakeRect(0, 0, winW, winH);
	NSUInteger styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
	                       NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
	if (unifiedTitleBar) {
		fullSizeContentView = YES;
		transparentTitleBar = YES;
		titleHidden = YES;
	}
	if (fullSizeContentView) styleMask |= NSWindowStyleMaskFullSizeContentView;
	self.window = [[GeaMainWindow alloc] initWithContentRect:frame
	                                          styleMask:styleMask
	                                            backing:NSBackingStoreBuffered
	                                              defer:NO];
	[self.window setTitle:windowTitle];
	self.window.contentMinSize = NSMakeSize(minW, minH);
	self.window.delegate = self;
	if (transparentTitleBar) self.window.titlebarAppearsTransparent = YES;
	if (titleHidden) self.window.titleVisibility = NSWindowTitleHidden;
	if (unifiedTitleBar) {
		// An empty toolbar is what makes the band toolbar-tall and centres the
		// window buttons in it; transparent, it shows the app's content.
		NSToolbar *band = [[NSToolbar alloc] initWithIdentifier:@"gea.titlebar"];
		band.allowsUserCustomization = NO;
		self.window.toolbar = band;
		if (@available(macOS 11.0, *)) self.window.toolbarStyle = NSWindowToolbarStyleUnified;
	}
	if ([appearanceName isEqualToString:@"dark"]) {
		self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
	} else if ([appearanceName isEqualToString:@"light"]) {
		self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
	}
	[self.window center];

	self.rootView = [[GeaContentView alloc] initWithFrame:[self.window.contentView bounds]];
	self.rootView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	[self.rootView setWantsLayer:YES];
	[self.window setContentView:self.rootView];
	gea::macos::background_test::present(self.window);

	NSSize size = self.rootView.bounds.size;
	if (gea::macos::thermalright::enabled()) {
		size = NSMakeSize(gea::platform::display::kWidth, gea::platform::display::kHeight);
	}
	// Host extensions (a package's rendering surface) attach before the
	// program's top level runs, as on iOS and tvOS.
	gea_appkit_host_attach((__bridge void *)self.rootView, size.width, size.height,
	                       self.window.backingScaleFactor > 0 ? self.window.backingScaleFactor : 1.0);
	// The native rounded bezel needs space beyond the title's text bounds.
	// Reserve it during layout so the frame, hit area and flex spacing agree.
	auto &sheet = gea::embedded::ui::StyleSheet::instance();
	sheet.registerUserAgentElementRule("button", "box-sizing", "border-box");
	sheet.registerUserAgentElementRule("button", "padding", "4px 12px");
	gea_macos_smoke_log("[gea-macos] before Application::init");
	// Seed the timer clock with the frame clock before the program's top level
	// runs: a setTimeout scheduled during init otherwise reads the host's
	// steady clock (time since boot) while frames pass time since launch,
	// and its deadline never arrives.
	gea::host::runAnimationFrameCallbacks(gea_embedded_now_ms());
	gea::framework::app::Application::init(static_cast<int>(size.width), static_cast<int>(size.height),
	                                       gMacosCssDevicePixelRatio);
	gea_macos_smoke_log("[gea-macos] after Application::init");

	// If the app's mounted root is a <glass-split>, swap the flat content view
	// for a native NSSplitViewController + NSToolbar shell. The shell installs
	// itself as window.contentViewController (replacing rootView) and renders
	// each pane's gea subtree into a real, resizable AppKit pane.
	if (!gea::macos::thermalright::enabled()) {
		int mountedRoot = gea::embedded::ui::Tree::instance().mountedRoot();
		if (mountedRoot >= 0) {
			self.splitShell = [GeaSplitShell shellForRootNode:mountedRoot window:self.window];
		}
	}

	[self tick];
	[self startFrameTimer];
	// window.json `fullscreen: true` starts fullscreen. With `vsync: false` it is
	// the uncapped arm: a windowed CAMetalLayer gets drawables back only as the
	// compositor runs, a fullscreen one presents directly.
	if (startFullscreen) {
		self.window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
		NSWindow *window = self.window;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
			if (!(window.styleMask & NSWindowStyleMaskFullScreen)) [window toggleFullScreen:nil];
		});
	}
}

static std::atomic<double> gLastTickAt{0};

// GEA_MACOS_STALL_LOG=1: a background thread reports when frames stop for
// more than 250 ms, with the run loop mode the main thread is in.
static void startStallWatchdog()
{
	if (!std::getenv("GEA_MACOS_STALL_LOG")) return;
	std::thread([] {
		bool stalled = false;
		for (;;) {
			std::this_thread::sleep_for(std::chrono::milliseconds(50));
			const double last = gLastTickAt.load();
			if (last == 0) continue;
			const double gap = CFAbsoluteTimeGetCurrent() - last;
			if (gap > 0.25 && !stalled) {
				stalled = true;
				CFStringRef mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain());
				std::fprintf(stderr, "[gea-stall] no frame for %.0f ms, main run loop mode: %s\n", gap * 1000.0,
				             mode ? [(__bridge NSString *)mode UTF8String] : "(none)");
				if (mode) CFRelease(mode);
			} else if (gap <= 0.25 && stalled) {
				stalled = false;
				std::fprintf(stderr, "[gea-stall] frames resumed\n");
			}
		}
	}).detach();
}

// Keep at most two ordinary scene frames in flight. GPU completion gives
// the host permission to render again, independently of window presentation.
- (dispatch_block_t)geaBeginGPUFrame
{
	self.gpuPaced = YES;
	self.framesInFlight++;
	return ^{
		dispatch_async(dispatch_get_main_queue(), ^{
			const BOOL resume = self.framesInFlight == 2;
			self.framesInFlight--;
			if (resume && self.frameTimer && (self.window.occlusionState & NSWindowOcclusionStateVisible) &&
			    !gea::macos::thermalright::enabled()) {
				@autoreleasepool { [self tick]; }
			}
		});
	};
}

- (void)startFrameTimer
{
	static bool watchdogStarted = false;
	if (!watchdogStarted) { watchdogStarted = true; startStallWatchdog(); }
#if defined(GEA_NATIVE_DEBUGGER) && GEA_NATIVE_DEBUGGER
	gea_macos_debugger_start();
#endif
	if (self.frameTimer) return;
	const BOOL thermalrightTarget = gea::macos::thermalright::enabled();
	// window.json `vsync: false` drops the display-link cadence for the fast
	// timer, so a renderer presenting with swap interval 0 runs uncapped.
	const BOOL uncapped = self.vsyncDisabled;
	// Observe the window clock during an uncapped Metal trace. This link
	// never calls tick or gates a GPU submission.
	const char *traceMode = std::getenv("GEA_METAL_FRAME_TRACE");
	if (uncapped && traceMode) {
		if (@available(macOS 14.0, *)) {
			CADisplayLink *probe = [self.window displayLinkWithTarget:self selector:@selector(observeRefresh:)];
			const float hz = self.window.screen.maximumFramesPerSecond;
			if (hz > 0) probe.preferredFrameRateRange = CAFrameRateRangeMake(hz, hz, hz);
			[probe addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
			const int probeSeconds = std::strcmp(traceMode, "minute") == 0 ? 76 : 15;
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, probeSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
				[probe invalidate];
				self.geaTraceLink = self.geaTraceTarget = 0;
			});
		}
	}
	if (!thermalrightTarget && !uncapped) {
		if (@available(macOS 14.0, *)) {
			if (self.frameDisplayLink) return;
			// A timer cannot express the desired display refresh rate. The
			// window's display link requests the screen's native cadence and
			// follows it when the window moves between displays.
			self.frameDisplayLink = [self.window displayLinkWithTarget:self
			                                                   selector:@selector(displayLinkDidFire:)];
			[self updateDisplayLinkRate];
			[self.frameDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
			return;
		}
	}
	// Older macOS versions rely on the blocking presentation swap for pacing.
	// A fast timer avoids losing a whole refresh when a swap spans a timer fire.
	const NSTimeInterval frameInterval = thermalrightTarget
		? (1.0 / static_cast<double>(gea::macos::thermalright::fps()))
		: (1.0 / 960.0);
	AppDelegate * __weak weakSelf = self;
	// Schedule on NSRunLoopCommonModes so the timer keeps firing during
	// NSEventTrackingRunLoopMode (live window-resize drag, menu tracking,
	// etc.) instead of pausing until the user releases the mouse.
	self.frameTimer = [NSTimer timerWithTimeInterval:frameInterval
	                                          repeats:YES
	                                            block:^(NSTimer *t) {
		(void)t;
		if (!uncapped || thermalrightTarget) {
			[weakSelf tick];
			return;
		}
		// A fully covered window gets no presented frames. Continue simulation
		// at the normal background cadence without a GPU completion loop.
		if (weakSelf.gpuPaced && !(weakSelf.window.occlusionState & NSWindowOcclusionStateVisible)) {
			const auto now = CACurrentMediaTime();
			if (weakSelf.framesInFlight < 2 && now >= weakSelf.nextHiddenTick) {
				weakSelf.nextHiddenTick = now + 1.0 / 60.0;
				@autoreleasepool { [weakSelf tick]; }
			}
			return;
		}
		// The run loop fires even a 1/960 s timer only ~120 times a second, so
		// uncapped, each fire runs frames back to back for up to ~6 ms and then
		// returns so input and window events are still serviced.
		const auto burstEnd = std::chrono::steady_clock::now() + std::chrono::milliseconds(6);
		do {
			if (weakSelf.framesInFlight >= 2) break;
			@autoreleasepool { [weakSelf tick]; }
		} while (std::chrono::steady_clock::now() < burstEnd);
	}];
	self.frameTimer.tolerance = thermalrightTarget ? 0.001 : 0.0;
	[[NSRunLoop currentRunLoop] addTimer:self.frameTimer forMode:NSRunLoopCommonModes];
}

- (void)updateDisplayLinkRate
{
	NSScreen *screen = self.window.screen ?: [NSScreen mainScreen];
	const NSInteger maximumFPS = screen.maximumFramesPerSecond;
	const float fps = maximumFPS > 0 ? static_cast<float>(maximumFPS) : 60.0f;
	self.frameDisplayLink.preferredFrameRateRange = CAFrameRateRangeMake(fps, fps, fps);
}

- (void)observeRefresh:(CADisplayLink *)displayLink API_AVAILABLE(macos(14.0))
{
	self.geaTraceLink = displayLink.timestamp;
	self.geaTraceTarget = displayLink.targetTimestamp;
}

- (void)displayLinkDidFire:(CADisplayLink *)displayLink
{
	self.geaTraceLink = displayLink.timestamp;
	self.geaTraceTarget = displayLink.targetTimestamp;
	// CADisplayLink timestamps use the Core Animation clock. Convert once
	// to the same epoch as Gea timers, without sampling callback jitter.
	static const double origin = CACurrentMediaTime() - gea_embedded_now_ms() / 1000.0;
	const int frameMs = static_cast<int>(std::lround((displayLink.timestamp - origin) * 1000.0));
	static const bool profile = std::getenv("GEA_NATIVE_FRAME_PROFILE") != nullptr;
	if (!profile) {
		[self tickAt:frameMs];
		return;
	}
	using Clock = std::chrono::steady_clock;
	const auto begin = Clock::now();
	[self tickAt:frameMs];
	const auto end = Clock::now();
	static auto windowStart = begin;
	static double totalMs = 0.0;
	static double applicationMs = 0.0;
	static double maximumMs = 0.0;
	static unsigned frames = 0;
	const double elapsedMs = std::chrono::duration<double, std::milli>(end - begin).count();
	totalMs += elapsedMs;
	applicationMs += self.geaProfileApplicationMs;
	maximumMs = std::max(maximumMs, elapsedMs);
	++frames;
	const double windowMs = std::chrono::duration<double, std::milli>(end - windowStart).count();
	if (windowMs >= 1000.0) {
		NSScreen *screen = self.window.screen;
		std::fprintf(stderr,
		    "[gea.frame-profile] callbacks_hz=%.1f callback_mean_ms=%.3f application_mean_ms=%.3f callback_max_ms=%.3f "
		    "link_period_ms=%.3f screen_max_hz=%ld screen=%s\n",
		    frames * 1000.0 / windowMs, totalMs / frames, applicationMs / frames, maximumMs,
		    (displayLink.targetTimestamp - displayLink.timestamp) * 1000.0,
		    static_cast<long>(screen.maximumFramesPerSecond), screen.localizedName.UTF8String);
		frames = 0;
		totalMs = applicationMs = maximumMs = 0.0;
		windowStart = end;
	}
}

- (void)windowDidChangeScreen:(NSNotification *)notification
{
	(void)notification;
	if (@available(macOS 14.0, *)) {
		if (self.frameDisplayLink) [self updateDisplayLinkRate];
	}
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
	(void)notification;
	[self.frameTimer invalidate];
	self.frameTimer = nil;
	if (@available(macOS 14.0, *)) {
		[self.frameDisplayLink invalidate];
		self.frameDisplayLink = nil;
	}
	geaRetireNativeProcess();
}

- (void)tick
{
	if (!self.vsyncDisabled) self.geaTraceLink = self.geaTraceTarget = 0;
	[self tickAt:gea_embedded_now_ms()];
}

- (void)tickAt:(int)timestampMs
{
	self.geaTraceTick = CACurrentMediaTime();
	gLastTickAt.store(CFAbsoluteTimeGetCurrent());
	gea::macos::background_test::checkApplication(NSApp);
	// System shell hooks (no-ops without one): a shell asking this process to
	// leave is treated like a closed window; while idle() says another app is
	// on screen this tick draws nothing.
	static bool frameShown = false;
	if (gea::host::system::wantsQuit()) {
		[NSApp terminate:nil];
		return;
	}
	if (gea::host::system::idle(frameShown)) return;
	if (getenv("GEA_MACOS_TICK_DEBUG")) {
		static int tickCount = 0;
		tickCount++;
		if (tickCount <= 10 || tickCount % 60 == 0) {
			std::fprintf(stderr, "[gea-macos] tick %d now=%d\n", tickCount, gea_embedded_now_ms());
		}
	}
	static const bool profile = std::getenv("GEA_NATIVE_FRAME_PROFILE") != nullptr;
	using Clock = std::chrono::steady_clock;
	const auto applicationBegin = profile ? Clock::now() : Clock::time_point{};
	[self.rootView geaPollGamepad];
	// Resize and input-driven ticks may already have advanced the clock.
	if (timestampMs >= self.lastFrameMs || (timestampMs < 0 && self.lastFrameMs >= 0))
		self.lastFrameMs = timestampMs;
	gea::framework::app::Application::frame(self.lastFrameMs);
	if (profile) self.geaProfileApplicationMs = std::chrono::duration<double, std::milli>(Clock::now() - applicationBegin).count();
	auto &tree = gea::embedded::ui::Tree::instance();
	int root = tree.mountedRoot();
	if (root < 0) return;
	frameShown = true;
	// Once the app is mounted the root takes the keyboard, so Escape, arrows
	// and shortcuts reach its key listeners before anything has been clicked
	// (an app that only draws a canvas has nothing a click would focus).
	static bool keyboardGiven = false;
	if (!keyboardGiven && self.window.isKeyWindow) {
		keyboardGiven = true;
		if (self.window.firstResponder == self.window && self.rootView.acceptsFirstResponder)
			[self.window makeFirstResponder:self.rootView];
	}

	// Drive the CSS animation clock. The embedded runtime loop does this in
	// core/packages/core/runtime.cpp (frame()); macOS has its own AppDelegate
	// loop and never compiled that file, so `data-anim` declarative animations
	// and @keyframes rules were registered and then never started or advanced —
	// every animated app rendered its first frame and froze. Mirrors
	// runtime.cpp: scan once for the mounted app, then tick.
	{
		static bool animScanned = false;
		if (!animScanned) {
			animScanned = true;
			gea::css::DeclarativeAnimations::scanAndStart(gea_embedded_now_ms());
		}
	}
	gea::embedded::ui::StyleSheet::instance().startCssAnimations(gea_embedded_now_ms());
	gea::css::AnimationEngine::instance().tick(
	    static_cast<std::uint32_t>(gea_embedded_now_ms()));

	if (gea::macos::thermalright::enabled()) return;

	// Type into the first <input>/<textarea> without a keyboard. Set
	// GEA_MACOS_SYNTH_INPUT=<text> to run the app's own onInput path (value
	// attribute write + PointerEventType::Input dispatch) once, a few frames in.
	// Unlike GEA_MACOS_SYNTH_CLICK this does NOT exit, so the resulting frame can
	// be screenshotted. Posting real key events needs Accessibility permission,
	// which a scripted run does not have — this is how the text-input path stays
	// regression-testable from a shell. Placed ahead of the split-shell branch so
	// it runs for both shell and flat apps.
	if (const char *inputEnv = getenv("GEA_MACOS_SYNTH_INPUT")) {
		static int inputFrameCount = 0;
		++inputFrameCount;
		if (inputFrameCount == 4) {
			const int node = gea_macos_fire_input_for_node(-1, inputEnv);
			NSLog(@"[gea-synth-input] node=%d text=%s", node, inputEnv);
		}
	}

	// Native split-shell apps: each pane lays out + syncs against its own
	// resizable AppKit container. Skip the flat single-view path entirely.
	// `<window>` elements (macos_windows.mm): while any is mounted, every root
	// -- this window's and each `<window>`'s -- lays out and renders together.
	NSSize size = self.rootView.bounds.size;
	const int w = static_cast<int>(size.width);
	const int h = static_cast<int>(size.height);
	[GeaWindows reconcile];
	if ([GeaWindows hasWindows]) {
		[GeaWindows layoutAndSyncMainView:self.rootView mainShell:self.splitShell mainRoot:root];
		if (self.splitShell) return;
	} else {
	if (self.splitShell) {
		[self.splitShell layoutAndSync];
		return;
	}

	// macOS target convention: the mounted root view fills the window. This
	// gives apps a viewport that tracks resize without per-app code; if an
	// app wants different sizing it puts a sized child inside the root.
	gea::embedded::ui::NodeHandle(root).style().width(w);
	gea::embedded::ui::NodeHandle(root).style().height(h);
	// Lay out and sync only when the tree changed beyond canvas pixels, the
	// window resized or the root changed. A canvas repainting every frame (a
	// live plot) then redraws its own view: laying out and walking the whole
	// tree each frame kept the main thread busy enough that clicks lagged.
	static std::vector<int> changedNodes, redrawnCanvases;
	static NSSize lastSyncSize = NSZeroSize;
	static int lastSyncRoot = -1;
	auto &renderer = gea::macos::MacosRenderer::instance();
	bool fullSync = !tree.takeMainSyncChanges(changedNodes, redrawnCanvases) || root != lastSyncRoot ||
	                !NSEqualSizes(size, lastSyncSize);
	if (!fullSync && !changedNodes.empty()) {
		tree.computeLayout(root, w, h);
		renderer.syncChanged(self.rootView, root, changedNodes);
	}
	if (!fullSync && !renderer.redrawCanvases(redrawnCanvases)) fullSync = true;
	if (fullSync) {
		lastSyncRoot = root;
		lastSyncSize = size;
		tree.computeLayout(root, w, h);
		renderer.sync(self.rootView, root);
	}
	}


 // Opt-in deterministic Gea event replay for recorded demos. No OS events or
 // application state shortcuts; the same tree handlers process every step.
 if (const char *planPath = getenv("GEA_MACOS_REPLAY_PLAN")) {
  static NSArray *steps = nil;
  static NSUInteger nextStep = 0;
  static NSDictionary *pending = nil;
  static int settleFrames = 0;
  static double startedAt = 0;
  auto replayLog = [&](NSDictionary *entry) {
   const char *logPath = getenv("GEA_MACOS_REPLAY_LOG");
   if (!logPath) return;
   NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:0 error:nil];
   FILE *file = std::fopen(logPath, "a");
   if (file) { std::fwrite(json.bytes, 1, json.length, file); std::fputc('\n', file); std::fclose(file); }
  };
  auto replayFail = [&](NSString *reason) {
   replayLog(@{@"error":reason}); NSLog(@"[gea-replay] %@", reason); std::exit(2);
  };
  if (!steps) {
   NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:planPath]];
   NSDictionary *plan = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
   if (![plan isKindOfClass:[NSDictionary class]] || ![plan[@"steps"] isKindOfClass:[NSArray class]]) replayFail(@"Invalid replay plan");
   steps = plan[@"steps"];
  }
  if (!startedAt) {
   const char *marker = getenv("GEA_MACOS_REPLAY_START");
   NSString *value = marker ? [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:marker] encoding:NSUTF8StringEncoding error:nil] : nil;
   startedAt = value.doubleValue;
  }
  if (startedAt) {
   const double elapsed = NSDate.date.timeIntervalSince1970 - startedAt;
   if (pending && ++settleFrames >= 3) {
    NSString *expected = pending[@"expect"];
    std::string text;
    // With `window`, `expect` reads only that `<window>`'s subtree.
    const int expectScope = pending[@"window"] ? [GeaWindows nodeForWindow:[GeaWindows windowNamed:[pending[@"window"] description]]] : -1;
    for (int i=0;i<tree.nodeCount();++i) {
     if (expectScope >= 0) { int a=i; while (a>=0 && a!=expectScope) a=tree.node(a).parent; if (a<0) continue; }
     text += tree.node(i).text; text += " ";
    }
    if (expected.length && text.find(expected.UTF8String) == std::string::npos) replayFail([NSString stringWithFormat:@"Step %@ did not show %@", pending[@"label"], expected]);
    if (NSDictionary *check=pending[@"expectTextIn"]) {
     auto subtreeText = [&](auto &&visit, int node) -> std::string {
      std::string result=tree.node(node).text; result += " ";
      for(int child=tree.node(node).first_child;child>=0;child=tree.node(child).next_sibling) result += visit(visit,child);
      return result;
     };
     bool matched=false;
     for(int i=0;i<tree.nodeCount();++i) if(tree.className(i).find([check[@"class"] UTF8String])!=std::string::npos) {
      std::string raw=subtreeText(subtreeText,i);
      NSString *value=[NSString stringWithUTF8String:raw.c_str()];
      NSMutableArray *words=[NSMutableArray array];
      for(NSString *word in [value componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) if(word.length) [words addObject:word];
      if([[words componentsJoinedByString:@" "] containsString:check[@"contains"]]) matched=true;
     }
     if(!matched) replayFail([NSString stringWithFormat:@"Step %@ did not show %@ in %@",pending[@"label"],check[@"contains"],check[@"class"]]);
    }
    replayLog(@{@"verified":pending[@"label"] ?: @"", @"elapsed":@(elapsed)});
    pending = nil;
   }
   if (!pending && nextStep < steps.count && elapsed >= [steps[nextStep][@"at"] doubleValue]) {
    NSDictionary *step = steps[nextStep++];
    using gea::framework::events::PointerEvent;
    using gea::framework::events::PointerEventType;
    // `window` (a `<window>`'s title, or its index in opening order) aims a
    // click, key, wheel or text step at that window instead of the main one.
    NSWindow *stepWindow = self.window;
    NSView *stepRoot = self.rootView;
    int stepWindowNode = -1;
    if (id windowName = step[@"window"]) {
     stepWindow = [GeaWindows windowNamed:[windowName description]];
     if (!stepWindow) replayFail([NSString stringWithFormat:@"No window %@ for %@", windowName, step[@"label"]]);
     stepRoot = stepWindow.contentView;
     stepWindowNode = [GeaWindows nodeForWindow:stepWindow];
    }
    if ([step[@"kind"] isEqual:@"windows"]) {
     // Logs every open `<window>`: title, windowNumber, size, visible, key.
     // `policy` is the activation policy: "regular" (Dock icon) or "accessory".
     replayLog(@{@"windows":[GeaWindows describe], @"label":step[@"label"] ?: @"",
                 @"policy":NSApp.activationPolicy==NSApplicationActivationPolicyRegular ? @"regular" : @"accessory"});
    } else if ([step[@"kind"] isEqual:@"dragWindow"]) {
     // A drag from (x,y) by (dx,dy) points: the point must be on a
     // `data-window-drag` area (as a real drag's would); the window then moves
     // as performWindowDragWithEvent moves it.
     // Without `window`, the main window (its app's own top bar).
     const int x=[step[@"x"] intValue], y=[step[@"y"] intValue];
     const NSPoint inWindow=[stepRoot convertPoint:NSMakePoint(x,stepRoot.bounds.size.height-y) toView:nil];
     const int node=gea::macos::nodeAtWindowPoint(stepWindow,inWindow,nullptr,nullptr);
     const int drag=node<0 ? -1 : step[@"window"] ? [GeaWindows windowDragElementForNode:node window:stepWindow]
                                                  : [GeaWindows windowDragElementForNode:node root:gea::embedded::ui::Tree::instance().mountedRoot()];
     if (drag<0) replayFail([NSString stringWithFormat:@"No drag area under %@",step[@"label"]]);
     const NSPoint origin=stepWindow.frame.origin;
     [stepWindow setFrameOrigin:NSMakePoint(origin.x+[step[@"dx"] doubleValue],origin.y-[step[@"dy"] doubleValue])];
     replayLog(@{@"drag":step[@"label"] ?: @"", @"element":@(drag)});
    } else if ([step[@"kind"] isEqual:@"resizeWindow"]) {
     // A new content size, as a resize drag ending there (without `window`,
     // the main window).
     [stepWindow setContentSize:NSMakeSize([step[@"width"] doubleValue],[step[@"height"] doubleValue])];
    } else if ([step[@"kind"] isEqual:@"closeWindow"]) {
     // The window's close button, as clicked.
     if (!step[@"window"]) replayFail(@"closeWindow needs a window");
     [stepWindow performClose:nil];
    } else if (NSNumber *keyCode = step[@"keyCode"]) {
     // A real key press through the window, as AppKit delivers one: it reaches
     // whichever view holds the keyboard, then the app's key listeners.
     NSString *characters = step[@"characters"] ?: @"";
     // `modifiers` ("cmd", "shift", "alt", "ctrl", joined with "+") makes it a
     // shortcut: posted to the app's event queue, so it takes the whole path a
     // typed one does (event monitors, menu key equivalents, then the window).
     NSEventModifierFlags flags=0;
     for (NSString *name in [(NSString *)(step[@"modifiers"] ?: @"") componentsSeparatedByString:@"+"]) {
      if ([name isEqual:@"cmd"]) flags|=NSEventModifierFlagCommand;
      else if ([name isEqual:@"shift"]) flags|=NSEventModifierFlagShift;
      else if ([name isEqual:@"alt"]) flags|=NSEventModifierFlagOption;
      else if ([name isEqual:@"ctrl"]) flags|=NSEventModifierFlagControl;
     }
     NSInteger windowNumber=stepWindow ? stepWindow.windowNumber : (NSApp.keyWindow ? NSApp.keyWindow.windowNumber : 0);
     for (NSEventType type : {NSEventTypeKeyDown, NSEventTypeKeyUp}) {
      NSEvent *native=[NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:windowNumber context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:keyCode.unsignedShortValue];
      if (flags) [NSApp postEvent:native atStart:NO];
      else [stepWindow sendEvent:native];
     }
    } else if ([step[@"kind"] isEqual:@"statusMenu"]) {
     // The menu bar icon's right-click menu, as clicked: shows it: logs its
     // items, then (with `choose`) picks the one with that title through its
     // own target/action, exactly as a click in the open menu does.
     NSMenu *menu=(__bridge NSMenu *)gea::host::menu_bar_platform::nativeSecondaryMenu();
     if (!menu) replayFail(@"No menu bar menu");
     NSMutableArray *items=[NSMutableArray array];
     for (NSMenuItem *item in menu.itemArray)
      [items addObject:item.isSeparatorItem ? @"---" : [NSString stringWithFormat:@"%@%@%@", item.title, item.enabled ? @"" : @" (disabled)", item.keyEquivalent.length ? [@" key:" stringByAppendingString:item.keyEquivalent] : @""]];
     replayLog(@{@"statusMenu":step[@"label"] ?: @"", @"items":items});
     if (NSString *choose=step[@"choose"]) {
      const NSInteger index=[menu indexOfItemWithTitle:choose];
      if (index<0) replayFail([NSString stringWithFormat:@"Menu has no %@",choose]);
      [menu performActionForItemAtIndex:index];
     }
    } else if ([step[@"kind"] isEqual:@"trackMenu"]) {
     // Opens the app menu titled `menu` and keeps it tracking for `seconds`,
     // as a user holding it open does: the frames must keep coming meanwhile.
     NSString *title=step[@"menu"] ?: @"";
     NSMenu *open=nil;
     for (NSMenuItem *top in NSApp.mainMenu.itemArray)
      if ([top.submenu.title isEqualToString:title]) open=top.submenu;
     if (!open) replayFail([NSString stringWithFormat:@"No menu %@",title]);
     const double seconds=[step[@"seconds"] doubleValue] > 0 ? [step[@"seconds"] doubleValue] : 2.0;
     NSMenu * __weak weakOpen=open;
     NSTimer *close=[NSTimer timerWithTimeInterval:seconds repeats:NO block:^(NSTimer *t){(void)t;[weakOpen cancelTracking];}];
     [[NSRunLoop mainRunLoop] addTimer:close forMode:NSRunLoopCommonModes];
     // After this frame returns, as a click on the menu bar would.
     NSView *anchor=stepWindow.contentView;
     dispatch_async(dispatch_get_main_queue(), ^{
      std::fprintf(stderr, "[gea-replay] trackMenu %s open\n", title.UTF8String);
      [weakOpen popUpMenuPositioningItem:nil atLocation:NSMakePoint(20,20) inView:anchor];
      std::fprintf(stderr, "[gea-replay] trackMenu %s closed\n", title.UTF8String);
     });
    } else if ([step[@"kind"] isEqual:@"dumpLayout"]) {
     // Logs the engine layout of every node whose class contains `match`.
     NSString *match=step[@"match"] ?: @"";
     NSMutableArray *nodes=[NSMutableArray array];
     // Where each node's view actually is, in top-left window coordinates.
     NSMutableDictionary<NSNumber *, NSValue *> *frames=[NSMutableDictionary dictionary];
     NSView *top=stepWindow.contentView;
     const CGFloat windowHeight=NSHeight(top.bounds);
     NSMutableArray<NSView *> *walk=[NSMutableArray arrayWithObject:top];
     while (walk.count) {
      NSView *v=walk.lastObject; [walk removeLastObject];
      if (NSNumber *n=objc_getAssociatedObject(v,"gea.node_id")) {
       NSRect r=[v convertRect:v.bounds toView:top];
       if (!top.isFlipped) r.origin.y=windowHeight-NSMaxY(r);
       if (!frames[n]) frames[n]=[NSValue valueWithRect:r];
      }
      [walk addObjectsFromArray:v.subviews];
     }
     for (int i=0;i<tree.nodeCount();++i) {
      NSString *name=@(tree.className(i).c_str());
      if (match.length && [name rangeOfString:match].location==NSNotFound) continue;
      const auto &n=tree.node(i);
      NSMutableDictionary *entry=[@{@"id":@(i),@"class":name,@"parent":@(n.parent),@"x":@(n.layout.x),@"y":@(n.layout.y),@"w":@(n.layout.width),@"h":@(n.layout.height),@"sy":@(n.layout.scroll_y),@"sh":@(n.layout.scroll_content_height)} mutableCopy];
      if (NSValue *f=frames[@(i)]) { const NSRect r=f.rectValue; entry[@"view"]=@[@(lround(r.origin.x)),@(lround(r.origin.y)),@(lround(r.size.width)),@(lround(r.size.height))]; }
      // The ancestors, up to the root, with their layout and view frames.
      NSMutableArray *chain=[NSMutableArray array];
      for (int a=n.parent, left=tree.nodeCount(); a>=0 && a<tree.nodeCount() && left>0; a=tree.node(a).parent, --left) {
       const auto &an=tree.node(a);
       NSMutableArray *link=[@[@(a),@(tree.className(a).c_str()),@(an.layout.x),@(an.layout.y),@(an.layout.width),@(an.layout.height)] mutableCopy];
       if (NSValue *f=frames[@(a)]) { const NSRect r=f.rectValue; [link addObject:@[@(lround(r.origin.x)),@(lround(r.origin.y))]]; }
       [chain addObject:link];
      }
      entry[@"chain"]=chain;
      // A canvas: its bitmap's size, and how many of 64 sample points in it
      // are not black (what has been drawn, across the whole bitmap).
      if (const auto *canvas=tree.canvas(i)) {
       entry[@"bitmap"]=@[@(canvas->width()),@(canvas->height())];
       int lit=0;
       if (const auto *px=canvas->pixels()) for (int sy=0;sy<8;++sy) for (int sx=0;sx<8;++sx) {
        int r,g,b,a; gea::framework::graphics::pixel::unpackNative8(px[(canvas->height()*(2*sy+1)/16)*canvas->width()+canvas->width()*(2*sx+1)/16],&r,&g,&b,&a);
        if (r+g+b>24) ++lit;
       }
       entry[@"lit"]=@(lit);
      }
      [nodes addObject:entry];
     }
     // Views over a point (`atX`,`atY`), stale ones included.
     NSMutableArray *at=[NSMutableArray array];
     if (step[@"atX"]) {
      const CGFloat ax=[step[@"atX"] doubleValue], ay=[step[@"atY"] doubleValue];
      NSMutableArray<NSView *> *walk2=[NSMutableArray arrayWithObject:top];
      while (walk2.count) {
       NSView *v=walk2.lastObject; [walk2 removeLastObject];
       NSRect r=[v convertRect:v.bounds toView:top];
       if (!top.isFlipped) r.origin.y=windowHeight-NSMaxY(r);
       if (v!=top && NSPointInRect(NSMakePoint(ax,ay),r) && !v.hidden) {
        NSNumber *n=objc_getAssociatedObject(v,"gea.node_id");
        const int id=n ? n.intValue : -1;
        [at addObject:@{@"cls":NSStringFromClass(v.class),@"node":@(id),@"class":(id>=0&&id<tree.nodeCount()) ? @(tree.className(id).c_str()) : @"",@"frame":@[@(lround(r.origin.x)),@(lround(r.origin.y)),@(lround(r.size.width)),@(lround(r.size.height))],@"super":NSStringFromClass(v.superview.class) ?: @""}];
       }
       [walk2 addObjectsFromArray:v.subviews];
      }
     }
     const NSSize content=stepWindow.contentView.bounds.size;
     const NSSize rootSize=self.rootView.bounds.size;
     replayLog(@{@"dumpLayout":step[@"label"] ?: @"", @"nodes":nodes, @"at":at,
      @"window":@[@(content.width),@(content.height)], @"root":@[@(rootSize.width),@(rootSize.height)],
      @"mount":@[@(gea::embedded::ui::Document::preferredMountWidth()),@(gea::embedded::ui::Document::preferredMountHeight())]});
    } else if ([step[@"kind"] isEqual:@"nsMouse"]) {
     // A real AppKit mouse event (down/drag/up) sent through the window, so it
     // takes the same path as a hand on the mouse, modifiers included.
     NSEventModifierFlags flags=0;
     for (NSString *name in [(NSString *)(step[@"modifiers"] ?: @"") componentsSeparatedByString:@"+"]) {
      if ([name isEqual:@"cmd"]) flags|=NSEventModifierFlagCommand;
      else if ([name isEqual:@"shift"]) flags|=NSEventModifierFlagShift;
      else if ([name isEqual:@"alt"]) flags|=NSEventModifierFlagOption;
      else if ([name isEqual:@"ctrl"]) flags|=NSEventModifierFlagControl;
     }
     NSString *phase=step[@"phase"] ?: @"down";
     const NSEventType type=[phase isEqual:@"down"] ? NSEventTypeLeftMouseDown : [phase isEqual:@"up"] ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDragged;
     const NSPoint inWindow=[self.rootView convertPoint:NSMakePoint([step[@"x"] doubleValue],self.rootView.bounds.size.height-[step[@"y"] doubleValue]) toView:nil];
     // Holding a modifier key reaches AppKit as a flags-changed event before
     // the press, as from a real keyboard; gesture recognizers track it from there.
     if ([phase isEqual:@"down"] && flags) {
      NSEvent *keys=[NSEvent keyEventWithType:NSEventTypeFlagsChanged location:inWindow modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:self.window.windowNumber context:nil characters:@"" charactersIgnoringModifiers:@"" isARepeat:NO keyCode:55];
      [NSApp sendEvent:keys];
     }
     NSEvent *ev=[NSEvent mouseEventWithType:type location:inWindow modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:self.window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:type==NSEventTypeLeftMouseUp?0.0f:1.0f];
     [NSApp sendEvent:ev];
     replayLog(@{@"nsMouse":phase});
    } else if ([step[@"kind"] isEqual:@"scrollBy"]) {
     // Scrolls the scroll view under (x,y) by `dy` points (positive = down),
     // as a finished scroll gesture leaves it: for checking layout and drawing
     // at a scroll position, not the gesture itself.
     const NSPoint inRoot=NSMakePoint([step[@"x"] doubleValue],stepRoot.bounds.size.height-[step[@"y"] doubleValue]);
     const NSPoint inWindow=[stepRoot convertPoint:inRoot toView:nil];
     NSView *content=stepWindow.contentView;
     NSScrollView *sv=[content hitTest:[content.superview convertPoint:inWindow fromView:nil]].enclosingScrollView;
     if (!sv) replayFail(@"scrollBy: no scroll view at that point");
     NSClipView *clip=sv.contentView;
     const CGFloat dy=[step[@"dy"] doubleValue];
     const CGFloat room=MAX(0,NSHeight(sv.documentView.frame)-NSHeight(clip.bounds));
     NSPoint origin=clip.bounds.origin;
     // Gea's document views keep the top at y=0 (setScrollDocumentTopAligned).
     origin.y=MIN(room,MAX(0,origin.y+dy));
     [clip scrollToPoint:origin];
     [sv reflectScrolledClipView:clip];
     replayLog(@{@"scrollBy":step[@"label"] ?: @"", @"y":@(origin.y), @"room":@(room)});
    } else if ([step[@"kind"] isEqual:@"wheel"]) {
     // A trackpad/mouse-wheel scroll at (x,y): a real scroll-wheel NSEvent
     // through the same bridge the app-wide scroll monitor uses, then -- unless
     // a `wheel` listener called preventDefault() -- on to the view under the
     // point, whose responder chain reaches the enclosing NSScrollView.
     // deltaX/deltaY use the DOM convention (positive deltaY scrolls down);
     // phase/momentumPhase: "mayBegin"|"began"|"changed"|"ended"|"cancelled".
     const int x=[step[@"x"] intValue], y=[step[@"y"] intValue];
     const double dx=[step[@"deltaX"] doubleValue], dy=[step[@"deltaY"] doubleValue];
     auto scrollPhase=[](NSString *name) -> int64_t {
      if ([name isEqual:@"mayBegin"]) return kCGScrollPhaseMayBegin;
      if ([name isEqual:@"began"]) return kCGScrollPhaseBegan;
      if ([name isEqual:@"changed"]) return kCGScrollPhaseChanged;
      if ([name isEqual:@"ended"]) return kCGScrollPhaseEnded;
      if ([name isEqual:@"cancelled"]) return kCGScrollPhaseCancelled;
      return 0;
     };
     auto momentumPhase=[](NSString *name) -> int64_t {
      if ([name isEqual:@"began"]) return kCGMomentumScrollPhaseBegin;
      if ([name isEqual:@"changed"]) return kCGMomentumScrollPhaseContinue;
      if ([name isEqual:@"ended"] || [name isEqual:@"cancelled"]) return kCGMomentumScrollPhaseEnd;
      return kCGMomentumScrollPhaseNone;
     };
     const NSPoint inRoot=NSMakePoint(x,stepRoot.bounds.size.height-y);
     const NSPoint inWindow=[stepRoot convertPoint:inRoot toView:nil];
     CGEventRef cg=CGEventCreateScrollWheelEvent2(nullptr,kCGScrollEventUnitPixel,2,static_cast<int32_t>(std::lround(-dy)),static_cast<int32_t>(std::lround(-dx)),0);
     CGEventSetIntegerValueField(cg,kCGScrollWheelEventIsContinuous,1);
     CGEventSetDoubleValueField(cg,kCGScrollWheelEventPointDeltaAxis1,-dy);
     CGEventSetDoubleValueField(cg,kCGScrollWheelEventPointDeltaAxis2,-dx);
     CGEventSetDoubleValueField(cg,kCGScrollWheelEventFixedPtDeltaAxis1,-dy);
     CGEventSetDoubleValueField(cg,kCGScrollWheelEventFixedPtDeltaAxis2,-dx);
     CGEventSetIntegerValueField(cg,kCGScrollWheelEventScrollPhase,scrollPhase(step[@"phase"]));
     CGEventSetIntegerValueField(cg,kCGScrollWheelEventMomentumPhase,momentumPhase(step[@"momentumPhase"]));
     const NSPoint onScreen=[stepWindow convertPointToScreen:inWindow];
     const CGFloat primaryHeight=NSScreen.screens.firstObject.frame.size.height;
     CGEventSetLocation(cg,CGPointMake(onScreen.x,primaryHeight-onScreen.y));
     // Addressed to the window, so AppKit routes it to the view under the
     // point the way it routes a real trackpad scroll.
     CGEventSetIntegerValueField(cg,kCGMouseEventWindowUnderMousePointer,stepWindow.windowNumber);
     CGEventSetIntegerValueField(cg,kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent,stepWindow.windowNumber);
     NSEvent *native=[NSEvent eventWithCGEvent:cg];
     CFRelease(cg);
     const bool consumed=gea::macos::dispatchWheelEvent(native,stepWindow,inWindow);
     NSView *content=stepWindow.contentView;
     NSView *hit=[content hitTest:[content.superview convertPoint:inWindow fromView:nil]];
     if (!consumed) [hit scrollWheel:native];
     replayLog(@{@"wheel":step[@"label"] ?: @"", @"consumed":@(consumed)});
    } else if (step[@"text"] && stepWindowNode >= 0) {
     // A `<window>`'s first text field takes the text, through its onInput.
     int field=-1;
     for (int i=0;i<tree.nodeCount() && field<0;++i) {
      const char *tag=tree.tagName(i);
      if (!tag || (std::strcmp(tag,"input")!=0 && std::strcmp(tag,"textarea")!=0)) continue;
      for (int a=i;a>=0;a=tree.node(a).parent) if (a==stepWindowNode) { field=i; break; }
     }
     if (field<0 || gea_macos_fire_input_for_node(field,[step[@"text"] UTF8String])<0) replayFail([NSString stringWithFormat:@"No text field in window %@",step[@"window"]]);
    } else if (NSString *text = step[@"text"]) {
     // `input` names a class: the first <input>/<textarea> carrying it takes the
     // text through its onInput, as typing into it would.
     if (NSString *cls = step[@"input"]) {
      int field=-1;
      for (int i=0;i<tree.nodeCount() && field<0;++i) {
       const char *tag=tree.tagName(i);
       if (tag && (std::strcmp(tag,"input")==0 || std::strcmp(tag,"textarea")==0) && tree.className(i).find(cls.UTF8String)!=std::string::npos) field=i;
      }
      if (field<0 || gea_macos_fire_input_for_node(field,text.UTF8String)<0) replayFail([NSString stringWithFormat:@"No input with class %@",cls]);
      replayLog(@{@"typed":cls});
     } else {
      const int inputRoot = geaCustomInputRoot();
      if (inputRoot < 0) replayFail(@"No Gea input root");
      tree.setAttribute(inputRoot,"value",text.UTF8String);
      PointerEvent event; event.type=PointerEventType::Input; event.targetId=inputRoot; tree.dispatchEvent(event);
     }
    } else if (stepWindowNode >= 0) {
     // A click in a `<window>`, at (x,y) from its content area's top left:
     // the view under the point names the target, as a real click's does.
     const int x=[step[@"x"] intValue], y=[step[@"y"] intValue];
     const NSPoint inWindow=[stepRoot convertPoint:NSMakePoint(x,stepRoot.bounds.size.height-y) toView:nil];
     int treeX=0, treeY=0;
     const int target=gea::macos::nodeAtWindowPoint(stepWindow,inWindow,&treeX,&treeY);
     int ancestor=target;
     NSString *targetClass=step[@"target"];
     const std::string expected=targetClass ? targetClass.UTF8String : "";
     while (ancestor>=0 && tree.className(ancestor).find(expected)==std::string::npos) ancestor=tree.node(ancestor).parent;
     if (target<0 || ancestor<0) replayFail([NSString stringWithFormat:@"Wrong hit target for %@",step[@"label"]]);
     if (stepWindow.firstResponder!=stepRoot && stepRoot.acceptsFirstResponder) [stepWindow makeFirstResponder:stepRoot];
     for (auto phase : {PointerEventType::TouchStart,PointerEventType::TouchEnd,PointerEventType::Click}) {
      PointerEvent event; event.type=phase; event.targetId=target; event.pointerId=1;
      event.x=treeX; event.y=treeY; event.clientX=treeX; event.clientY=treeY; event.pageX=treeX; event.pageY=treeY;
      tree.dispatchEvent(event);
     }
     // A `data-window-action` control then closes, minimizes or zooms the window.
     if ([GeaWindows performWindowActionForNode:target window:stepWindow]) replayLog(@{@"windowAction":step[@"label"] ?: @""});
    } else {
     const int x=[step[@"x"] intValue], y=[step[@"y"] intValue];
     NSPoint point=NSMakePoint(x,self.rootView.bounds.size.height-y);
     NSView *hit=[self.rootView hitTest:[self.rootView convertPoint:point toView:self.rootView.superview]];
     int target=gea::macos::nodeIdForView(hit), ancestor=target;
     // `target` (a class the hit node or an ancestor carries) is optional; without it any hit passes.
     NSString *targetClass=step[@"target"];
     const std::string expected=targetClass ? targetClass.UTF8String : "";
     while (ancestor>=0 && tree.className(ancestor).find(expected)==std::string::npos) ancestor=tree.node(ancestor).parent;
     if (target<0 || ancestor<0) replayFail([NSString stringWithFormat:@"Wrong hit target for %@",step[@"label"]]);
     // A click leaves the keyboard with the root, as the click recognizer does.
     if (geaCustomInputRoot()<0 && self.window.firstResponder!=self.rootView && self.rootView.acceptsFirstResponder)
      [self.window makeFirstResponder:self.rootView];
     tree.pointerHover(x,y);
     if (!geaOwnsContourPress(x,y)) tree.pointerDown(x,y);
     dispatch_after(dispatch_time(DISPATCH_TIME_NOW,80*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
      gea::embedded::ui::Tree::instance().pointerUp();
     });
     for (auto phase : {PointerEventType::TouchStart,PointerEventType::TouchEnd,PointerEventType::Click}) {
      PointerEvent event; event.type=phase; event.targetId=target; event.pointerId=1;
      event.x=x; event.y=y; event.clientX=x; event.clientY=y; event.pageX=x; event.pageY=y;
      tree.dispatchEvent(event);
     }
    }
    replayLog(@{@"action":step[@"label"] ?: @"", @"elapsed":@(elapsed), @"index":@(nextStep-1)});
    pending=step; settleFrames=0;
   }
  }
 }

	if (const char *clickEnv = getenv("GEA_MACOS_SYNTH_CLICK")) {
		static int frameCount = 0;
		++frameCount;
		if (frameCount == 3) {
			extern void gea_macos_fire_press_for_node(int);
			gea_macos_fire_press_for_node(atoi(clickEnv));
		} else if (frameCount == 8) {
			NSLog(@"[gea-synth] rootView frame=%@ bounds=%@",
			      NSStringFromRect(self.rootView.frame),
			      NSStringFromRect(self.rootView.bounds));
			[self walkAndLogSubviews:self.rootView indent:@"  "];
			exit(0);
		}
	}
	// Dump tree layout + NSView hierarchy on the first frame to stderr. Set
	// GEA_MACOS_LAYOUT_DUMP=1 to enable; lets you see root size, child positions
	// and how they map to NSView frames so layout vs. y-flip bugs are diagnosable.
	if (getenv("GEA_MACOS_LAYOUT_DUMP")) {
		static int dumpFrame = 0;
		++dumpFrame;
		// First few frames after launch, then every 60th frame so we can catch
		// "renders correctly on frame 1, breaks on frame 2" patterns.
		if (dumpFrame <= 5 || dumpFrame % 60 == 0) {
			NSLog(@"[gea-layout] frame=%d rootView=%@ window=%dx%d",
			      dumpFrame, NSStringFromRect(self.rootView.frame), w, h);
			using gea::embedded::ui::NodeType;
			for (int i = 0; i < tree.nodeCount(); i++) {
				const auto &n = tree.node(i);
				NSLog(@"  node[%d] t=%d xy=(%d,%d) wh=(%dx%d)%s",
				      i, (int)n.type,
				      (int)n.layout.x, (int)n.layout.y,
				      (int)n.layout.width, (int)n.layout.height,
				      n.type == NodeType::Text && !n.text.empty() ? n.text.c_str() : "");
			}
			[self walkAndLogSubviews:self.rootView indent:@"  "];
		}
	}
	if (getenv("GEA_MACOS_VERIFY_ONCE")) {
		static BOOL logged = NO;
		if (!logged) {
			logged = YES;
			using gea::embedded::ui::NodeType;
			NSLog(@"[gea-verify] mountedRoot=%d nodeCount=%d subviews=%lu",
			      root, tree.nodeCount(), (unsigned long)self.rootView.subviews.count);
			int buttonNode = -1;
			for (int i = 0; i < tree.nodeCount(); i++) {
				const auto &n = tree.node(i);
				NSLog(@"[gea-verify]   node[%d] type=%d frame=(%d,%d,%dx%d)",
				      i, (int)n.type, (int)n.layout.x, (int)n.layout.y,
				      (int)n.layout.width, (int)n.layout.height);
				if (n.type == NodeType::Button) buttonNode = i;
			}
			[self walkAndLogSubviews:self.rootView indent:@"  "];
			if (buttonNode >= 0) {
				NSLog(@"[gea-verify] firing press for buttonNode=%d twice", buttonNode);
				gea_macos_fire_press_for_node(buttonNode);
				gea_macos_fire_press_for_node(buttonNode);
				for (int i = 0; i < tree.nodeCount(); i++) {
					const auto &n = tree.node(i);
					if (n.type == NodeType::Text && !n.text.empty()) {
						NSLog(@"[gea-verify]   text node[%d] = \"%s\"", i, n.text.c_str());
					}
				}
			}
			exit(0);
		}
	}
}

// While the main window is hidden (a menu bar app's closed panel), an open
// `<window>` element's display link drives frames (macos_windows.mm).
- (BOOL)geaAuxiliaryWindowDrivesFrames
{
	if (@available(macOS 14.0, *)) return [GeaWindows anyVisible];
	return NO;
}

// A Dock icon click brings the `<window>` elements back.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible
{
	(void)sender;
	(void)visible;
	if ([GeaWindows hasWindows]) [GeaWindows showAll];
	return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
	(void)sender;
	if (gea::macos::thermalright::enabled()) return NO;
	// A menu bar app hides its only window whenever the panel closes; that is not a quit.
	if (gea::host::MenuBar.active()) return NO;
	return YES;
}

// Apple-native entry point: replace the window's flat content view with the
// AppKit object graph the TS program built. The view fills the content area and
// tracks window resizes; the app's own view controllers manage internal layout.
- (void)installNativeRootView:(NSView *)view
{
	if (gea::macos::thermalright::enabled()) return;
	if (!view) return;
	self.rootView = nil;  // drop the gea flat content view; unused in this mode
	view.frame = [self.window.contentView bounds];
	view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	[self.window setContentView:view];
	gea::macos::background_test::present(self.window);
}

- (void)windowDidResignKey:(NSNotification *)notification
{
 if (notification.object != self.window) return;
 gea::embedded::ui::dispatchWindowLifecycleEvent(gea::framework::events::PointerEventType::WindowBlur);
}

- (void)windowDidResize:(NSNotification *)notification
{
 if (notification.object != self.window) return;
	if (gea::macos::thermalright::enabled()) return;
	if (!self.splitShell) {
		const NSSize size = self.rootView.bounds.size;
		const int width = static_cast<int>(size.width), height = static_cast<int>(size.height);
		if (width > 0 && height > 0 &&
		    (width != gea::embedded::ui::Document::preferredMountWidth() ||
		     height != gea::embedded::ui::Document::preferredMountHeight())) {
			gea::embedded::ui::Document::setPreferredMountSize(width, height);
			// AppKit layout uses points; a CSS px is `cssDevicePixelRatio` points
			// (one by default), whatever the screen's backing scale.
			gea::embedded::ui::setViewportMetrics(width, height, gMacosCssDevicePixelRatio);
		}
	}
	gea::embedded::ui::dispatchWindowLifecycleEvent(gea::framework::events::PointerEventType::WindowResize);
	// Sync immediately on resize end too; the live-mode timer covers the
	// drag, this handles the final snap.
	if (self.framesInFlight < 2) [self tick];
}

- (void)walkAndLogSubviews:(NSView *)view indent:(NSString *)indent
{
	for (NSView *sv in view.subviews) {
		NSString *extra = @"";
		if ([sv isKindOfClass:[NSTextField class]]) {
			NSTextField *tf = (NSTextField *)sv;
			extra = [NSString stringWithFormat:@" text=\"%@\" font=%@/%g",
			         tf.stringValue, tf.font.familyName, tf.font.pointSize];
		} else if ([sv isKindOfClass:[NSButton class]]) {
			extra = [NSString stringWithFormat:@" title=\"%@\"", ((NSButton *)sv).title];
		}
		CALayer *L = sv.layer;
		NSString *layerInfo = L ? [NSString stringWithFormat:
		         @" L.frame=%@ L.pos=(%g,%g) L.anchor=(%g,%g) L.bg=%@",
		         NSStringFromRect(NSRectFromCGRect(L.frame)),
		         L.position.x, L.position.y,
		         L.anchorPoint.x, L.anchorPoint.y,
		         L.backgroundColor ? @"set" : @"nil"] : @"";
		NSLog(@"[gea-verify]%@ %@ frame=%@%@%@", indent,
		      NSStringFromClass([sv class]),
		      NSStringFromRect(sv.frame),
		      layerInfo,
		      extra);
		[self walkAndLogSubviews:sv indent:[indent stringByAppendingString:@"  "]];
	}
}

@end

#if GEA_MACOS_HAS_APPLE_NATIVE_BRIDGE
// Implements the @geajs/apple/AppKit `installRootView(view)` entry. geatsc lowers
// the TS call to `gea::apple::AppKit::installRootView(NSView)`; we unwrap the
// handle-table object back to a real ::NSView and hand it to the delegate.
void gea::apple::AppKit::installRootView(gea::apple::AppKit::NSView view)
{
	::NSView *nativeView = (__bridge ::NSView *)gea::apple::objc::object(view.handle);
	if (!nativeView) return;
	AppDelegate *delegate = gGeaAppDelegate;
	if (!delegate) return;
	if ([NSThread isMainThread]) {
		[delegate installNativeRootView:nativeView];
	} else {
		dispatch_async(dispatch_get_main_queue(), ^{
			[delegate installNativeRootView:nativeView];
		});
	}
}

// Implements @geajs/apple/AppKit installRootViewController(vc). Sets the window's
// contentViewController, so an NSSplitViewController (with sidebar/content/detail
// items) drives the whole window — Liquid Glass sidebar, resizable dividers, and
// the unified-toolbar safe area all come for free, exactly like real Notes.
void gea::apple::AppKit::installRootViewController(gea::apple::AppKit::NSViewController viewController)
{
	::NSViewController *vc = (__bridge ::NSViewController *)gea::apple::objc::object(viewController.handle);
	if (!vc) return;
	AppDelegate *delegate = gGeaAppDelegate;
	if (!delegate) return;
	auto install = ^{
		// Setting contentViewController makes AppKit resize the window to the split
		// view's fitting (minimum-thickness) size, discarding the configured
		// macos.json size. Capture the configured content size first and restore it
		// after the swap so the window opens at the size the app asked for.
		NSSize wantedContent = delegate.window.contentView.bounds.size;
		delegate.window.contentViewController = vc;
		if (wantedContent.width > 1.0 && wantedContent.height > 1.0) {
			[delegate.window setContentSize:wantedContent];
			[delegate.window center];
		}
		gea::macos::background_test::present(delegate.window);
		// Clear the initial first responder so an editable NSTextField/NSTextView
		// in the content doesn't grab focus (drawing a blue focus ring + selecting
		// its text) the instant the window opens — matching a freshly launched
		// document app, which shows no focused field until the user clicks one.
		[delegate.window makeFirstResponder:nil];
	};
	if ([NSThread isMainThread]) install();
	else dispatch_async(dispatch_get_main_queue(), install);
}

// Vends the toolbar items declared by AppKit::installToolbar's spec string,
// matching the reference's GeaSplitShell toolbar: bordered image buttons with a
// label/tooltip and a target/action (so they render enabled, not dimmed). The
// sidebar toggle rides the responder chain to NSSplitViewController.toggleSidebar:,
// the compose item invokes the New Note ObjCTarget, and the rest are inert (a
// no-op action keeps them enabled and bordered, exactly like the reference's
// data-action-less items). Held strongly by AppDelegate.geaToolbarDelegate
// because NSToolbar.delegate is weak.
@interface GeaAppleToolbarDelegate : NSObject <NSToolbarDelegate>
@property(nonatomic, strong) NSArray<NSToolbarItemIdentifier> *ids;
@property(nonatomic, strong) NSDictionary<NSToolbarItemIdentifier, NSString *> *symbols;
@property(nonatomic, copy) NSString *searchId;
@property(nonatomic, strong) id composeTarget;
@end

@implementation GeaAppleToolbarDelegate
- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar { return self.ids; }
- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar { return self.ids; }
- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar
     itemForItemIdentifier:(NSToolbarItemIdentifier)identifier
 willBeInsertedIntoToolbar:(BOOL)flag
{
	(void)toolbar;
	(void)flag;
	if (self.searchId && [identifier isEqualToString:self.searchId]) {
		if (@available(macOS 11.0, *)) {
			NSSearchToolbarItem *search = [[NSSearchToolbarItem alloc] initWithItemIdentifier:identifier];
			search.resignsFirstResponderWithCancel = YES;
			return search;
		}
		NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
		item.view = [[NSSearchField alloc] initWithFrame:NSMakeRect(0, 0, 180, 22)];
		return item;
	}
	NSString *symbol = self.symbols[identifier];
	if (!symbol) return nil;
	NSDictionary<NSString *, NSString *> *labels = @{
		@"sidebar.left" : @"Toggle Sidebar",
		@"square.and.pencil" : @"New Note",
		@"textformat" : @"Format",
		@"checklist" : @"Checklist",
		@"tablecells" : @"Table",
		@"square.and.arrow.up" : @"Share",
	};
	NSString *label = labels[symbol] ?: symbol;
	NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
	item.label = label;
	item.toolTip = label;
	if (@available(macOS 11.0, *)) {
		item.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label];
	}
	item.bordered = YES;
	if ([symbol isEqualToString:@"sidebar.left"]) {
		item.action = @selector(toggleSidebar:);
		item.target = nil; // responder chain → NSSplitViewController
	} else if ([symbol isEqualToString:@"square.and.pencil"] && self.composeTarget) {
		item.target = self.composeTarget;
		item.action = @selector(invoke:);
	} else {
		item.target = self;
		item.action = @selector(toolbarNoop:);
	}
	return item;
}
- (void)toolbarNoop:(id)sender { (void)sender; }
@end

// Implements @geajs/apple/AppKit installToolbar(spec, composeTarget). `spec` is a
// comma-separated list: an SF Symbol name => bordered image button, `space` =>
// flexible space, `search` => search field. Builds a real unified-title-bar
// NSToolbar and attaches it. `composeTarget` is invoked by the compose item.
void gea::apple::AppKit::installToolbar(std::string spec, gea::apple::Foundation::NSObject composeTargetWrapper)
{
	AppDelegate *delegate = gGeaAppDelegate;
	if (!delegate) return;
	NSString *specStr = [NSString stringWithUTF8String:spec.c_str()];
	id composeTarget = (__bridge id)gea::apple::objc::object(composeTargetWrapper.handle);
	auto install = ^{
		NSMutableArray<NSToolbarItemIdentifier> *ids = [NSMutableArray array];
		NSMutableDictionary<NSToolbarItemIdentifier, NSString *> *symbols = [NSMutableDictionary dictionary];
		NSString *searchId = nil;
		int index = 0;
		for (NSString *raw in [specStr componentsSeparatedByString:@","]) {
			NSString *tok = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
			if (tok.length == 0) continue;
			if ([tok isEqualToString:@"space"]) {
				[ids addObject:NSToolbarFlexibleSpaceItemIdentifier];
			} else if ([tok isEqualToString:@"search"]) {
				searchId = @"gea.toolbar.search";
				[ids addObject:searchId];
			} else {
				NSString *iid = [NSString stringWithFormat:@"gea.toolbar.item.%d", index++];
				symbols[iid] = tok;
				[ids addObject:iid];
			}
		}
		GeaAppleToolbarDelegate *d = [[GeaAppleToolbarDelegate alloc] init];
		d.ids = ids;
		d.symbols = symbols;
		d.searchId = searchId;
		d.composeTarget = composeTarget;
		delegate.geaToolbarDelegate = d;
		NSToolbar *tb = [[NSToolbar alloc] initWithIdentifier:@"gea.apple.toolbar"];
		tb.delegate = d;
		tb.displayMode = NSToolbarDisplayModeIconOnly;
		tb.allowsUserCustomization = NO;
		delegate.window.toolbar = tb;
		if (@available(macOS 11.0, *)) delegate.window.toolbarStyle = NSWindowToolbarStyleUnified;
	};
	if ([NSThread isMainThread]) install();
	else dispatch_async(dispatch_get_main_queue(), install);
}

// A top-left-origin container. NSScrollView document views default to NSView's
// bottom-left origin, so a tall vertical list opens scrolled to the bottom. A
// flipped document view lays content out top-down and opens at the top.
@interface GeaFlippedView : NSView
@end
@implementation GeaFlippedView
- (BOOL)isFlipped { return YES; }
@end

// Implements @geajs/apple/AppKit setScrollDocumentTopAligned(scrollView, content).
void gea::apple::AppKit::setScrollDocumentTopAligned(gea::apple::AppKit::NSScrollView scrollWrapper,
                                                     gea::apple::AppKit::NSView contentWrapper)
{
	::NSScrollView *sv = (__bridge ::NSScrollView *)gea::apple::objc::object(scrollWrapper.handle);
	::NSView *content = (__bridge ::NSView *)gea::apple::objc::object(contentWrapper.handle);
	if (!sv || !content) return;
	auto install = ^{
		GeaFlippedView *flip = [[GeaFlippedView alloc] initWithFrame:NSZeroRect];
		flip.translatesAutoresizingMaskIntoConstraints = NO;
		content.translatesAutoresizingMaskIntoConstraints = NO;
		[flip addSubview:content];
		[::NSLayoutConstraint activateConstraints:@[
			[content.topAnchor constraintEqualToAnchor:flip.topAnchor],
			[content.leadingAnchor constraintEqualToAnchor:flip.leadingAnchor],
			[content.trailingAnchor constraintEqualToAnchor:flip.trailingAnchor],
			[content.bottomAnchor constraintEqualToAnchor:flip.bottomAnchor],
		]];
		sv.documentView = flip;
		// Pin the flipped document to the scroll's clip view: it tracks the clip
		// width (no horizontal scroll) while its height grows with the content
		// (vertical scroll), and its top aligns with the clip's top.
		[::NSLayoutConstraint activateConstraints:@[
			[flip.topAnchor constraintEqualToAnchor:sv.contentView.topAnchor],
			[flip.leadingAnchor constraintEqualToAnchor:sv.contentView.leadingAnchor],
			[flip.trailingAnchor constraintEqualToAnchor:sv.contentView.trailingAnchor],
			[flip.widthAnchor constraintEqualToAnchor:sv.contentView.widthAnchor],
		]];
	};
	if ([NSThread isMainThread]) install();
	else dispatch_async(dispatch_get_main_queue(), install);
}
#endif

static bool validPrerenderViewport(int width, int height, double dpr)
{
	return width >= 1 && width <= 8192 && height >= 1 && height <= 8192 &&
	    std::isfinite(dpr) && dpr >= 0.1 && dpr <= 8;
}

static void preparePrerenderHost()
{
	NSString *fontsDir = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Fonts"];
	gea::macos::registerCustomTtfDirectory(fontsDir);
	gea::macos::useSoftwareTextMeasurement();
	installStorageProviders();
}

static bool loadPrerenderPage(int width, int height, double dpr)
{
	if (!gea_macos_prepare_prerender(width, height)) return false;
	gea_macos_set_prerender_time(0);
	// Seed the timer scheduler before app initialization schedules any timers.
	gea::host::resetAnimationFrameCallbacks();
	gea::host::resetScheduledTimers();
	gea::host::runAnimationFrameCallbacks(0);
	gea::framework::app::Application::init(width, height, dpr);
	if (gea::embedded::ui::Tree::instance().mountedRoot() < 0) return false;
	gea::css::DeclarativeAnimations::scanAndStart(0);
	return true;
}

static void paintPrerenderFrame(int timeMs)
{
	@autoreleasepool {
		gea_macos_set_prerender_time(timeMs);
		gea::embedded::ui::StyleSheet::instance().startCssAnimations(timeMs);
		gea::css::AnimationEngine::instance().tick(static_cast<std::uint32_t>(timeMs));
		gea::framework::app::Application::frame(timeMs);
	}
}

static void drawPrerenderFrames(int fps, int targetMs)
{
	for (std::int64_t frame = 0; ; ++frame) {
		const auto tickMs = (frame * 1000 + fps / 2) / fps;
		const int timeMs = static_cast<int>(std::min<std::int64_t>(tickMs, targetMs));
		paintPrerenderFrame(timeMs);
		if (timeMs == targetMs) break;
	}
}

static int prerender(int argc, const char *argv[])
{
	const bool video = std::strcmp(argv[1], "--gea-prerender-video") == 0;
	if (argc != (video ? 9 : 8)) return 2;
	const int width = std::atoi(argv[3]);
	const int height = std::atoi(argv[4]);
	const double dpr = std::atof(argv[5]);
	const int fps = std::atoi(argv[6]);
	const int targetMs = std::atoi(argv[7]);
	if (!validPrerenderViewport(width, height, dpr) || fps < 1 || fps > 1000 || targetMs < 0) return 2;
	try {
		if (video) {
#if defined(GEA_MACOS_PRERENDER_VIDEO)
			const int endMs = std::atoi(argv[8]);
			if (endMs <= targetMs) return 2;
			gea::platform::prerender::VideoFrames stream(width, height);
			gea::platform::prerender::VideoClock clock(fps);
			preparePrerenderHost();
			if (!loadPrerenderPage(width, height, dpr)) throw std::runtime_error("Could not mount the page");
			gea::platform::prerender::streamVideoFrames(stream, fps, targetMs, endMs, paintPrerenderFrame);
			return 0;
#else
			throw std::runtime_error("The installed @geastack/core lacks native video export");
#endif
		}
		preparePrerenderHost();
		if (!loadPrerenderPage(width, height, dpr)) {
			std::fputs("Gea prerender could not mount the page\n", stderr);
			return 1;
		}
		drawPrerenderFrames(fps, targetMs);
	} catch (const std::exception &error) {
		std::fprintf(stderr, "%s\n", error.what());
		return 1;
	}
	if (!gea_macos_write_prerender_png([NSString stringWithUTF8String:argv[2]])) {
		std::fprintf(stderr, "Could not write PNG to %s\n", argv[2]);
		return 1;
	}
	return 0;
}

static bool writePrerenderReply(FILE *stream, NSDictionary *reply)
{
	NSData *encoded = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
	return encoded && std::fwrite(encoded.bytes, 1, encoded.length, stream) == encoded.length &&
	    std::fputc('\n', stream) != EOF && std::fflush(stream) == 0;
}

static int prerenderWorker()
{
	// Reserve stdout for the request protocol. Engine diagnostics use stderr.
	const int protocolFd = dup(STDOUT_FILENO);
	if (protocolFd < 0) return 1;
	FILE *protocol = fdopen(protocolFd, "w");
	if (!protocol) {
		close(protocolFd);
		return 1;
	}
	if (dup2(STDERR_FILENO, STDOUT_FILENO) < 0) {
		std::fclose(protocol);
		return 1;
	}

	preparePrerenderHost();
	std::string mountedInput;
	int mountedWidth = 0, mountedHeight = 0;
	double mountedDpr = 0;
	std::string line;
	bool connected = true;
	while (connected && std::getline(std::cin, line)) {
		@autoreleasepool {
			NSData *data = [NSData dataWithBytes:line.data() length:line.size()];
			id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
			NSDictionary *request = [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
			NSString *input = request[@"input"];
			NSString *output = request[@"out"];
			NSNumber *widthNumber = request[@"width"] ?: @480;
			NSNumber *heightNumber = request[@"height"] ?: @220;
			NSNumber *dprNumber = request[@"dpr"] ?: @1;
			NSNumber *reuse = request[@"reusePage"] ?: @NO;
			NSString *selector = request[@"selector"] ?: @"";
			NSNumber *transparent = request[@"transparent"] ?: @NO;
			if (![input isKindOfClass:NSString.class] || input.length == 0 ||
			    ![output isKindOfClass:NSString.class] || output.length == 0 ||
			    ![widthNumber isKindOfClass:NSNumber.class] ||
			    ![heightNumber isKindOfClass:NSNumber.class] ||
			    ![dprNumber isKindOfClass:NSNumber.class] ||
			    ![reuse isKindOfClass:NSNumber.class] ||
			    ![selector isKindOfClass:NSString.class] ||
			    ![transparent isKindOfClass:NSNumber.class] ||
			    widthNumber.doubleValue != widthNumber.intValue ||
			    heightNumber.doubleValue != heightNumber.intValue ||
			    !validPrerenderViewport(widthNumber.intValue, heightNumber.intValue, dprNumber.doubleValue)) {
				connected = writePrerenderReply(protocol, @{@"ok": @NO, @"error": @"Invalid capture request"});
				continue;
			}

			const int width = widthNumber.intValue, height = heightNumber.intValue;
			const double dpr = dprNumber.doubleValue;
			const bool isolated = selector.length != 0 || transparent.boolValue;
			const bool reusePage = reuse.boolValue && !isolated && mountedInput == input.UTF8String &&
			    mountedWidth == width && mountedHeight == height && mountedDpr == dpr;
			const auto started = std::chrono::steady_clock::now();
			try {
				if (!reusePage) {
					mountedInput.clear();
					if (setenv("GEA_PRERENDER_INPUT", input.fileSystemRepresentation, 1) != 0 ||
					    !loadPrerenderPage(width, height, dpr)) {
						connected = writePrerenderReply(protocol, @{@"ok": @NO, @"error": @"Could not mount the page"});
						continue;
					}
					drawPrerenderFrames(60, 0);
					mountedInput = input.UTF8String;
					mountedWidth = width;
					mountedHeight = height;
					mountedDpr = dpr;
				}
				if (!gea_macos_write_prerender_png(output, selector.UTF8String, transparent.boolValue)) {
					mountedInput.clear();
					connected = writePrerenderReply(protocol, @{@"ok": @NO, @"error": @"Could not write the PNG"});
					continue;
				}
				if (isolated) mountedInput.clear();
				const double ms = std::chrono::duration<double, std::milli>(
				    std::chrono::steady_clock::now() - started).count();
				connected = writePrerenderReply(protocol, @{@"ok": @YES, @"ms": @(ms), @"reusedPage": @(reusePage)});
			} catch (const std::exception &error) {
				mountedInput.clear();
				NSString *message = [NSString stringWithUTF8String:error.what()] ?: @"Capture failed";
				connected = writePrerenderReply(protocol, @{@"ok": @NO, @"error": message});
			}
		}
	}
	std::fclose(protocol);
	return connected ? 0 : 1;
}

int main(int argc, const char *argv[])
{
	GeaNativeTerminationGuard terminationGuard;
	@autoreleasepool {
		if (argc > 1 && (std::strcmp(argv[1], "--gea-prerender") == 0 ||
		                 std::strcmp(argv[1], "--gea-prerender-video") == 0)) return prerender(argc, argv);
		if (argc == 2 && std::strcmp(argv[1], "--gea-prerender-worker") == 0) return prerenderWorker();
		gea_macos_smoke_log("[gea-macos] main entered");
		const bool backgroundTest = gea::macos::background_test::enabled();
		NSApplication *app = [NSApplication sharedApplication];
		AppDelegate *delegate = [[AppDelegate alloc] init];
		[app setDelegate:delegate];
		if (backgroundTest) gea::macos::background_test::configure(app);
		else [app setActivationPolicy:gea::macos::thermalright::enabled()
			? NSApplicationActivationPolicyProhibited
			: NSApplicationActivationPolicyRegular];
		gea_macos_smoke_log("[gea-macos] before finishLaunching");
		[app finishLaunching];
		gea_macos_smoke_log("[gea-macos] after finishLaunching");
		gea_macos_smoke_log("[gea-macos] before explicit delegate launch");
		NSNotification *launchNotification =
			[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:app];
		[delegate applicationDidFinishLaunching:launchNotification];
		gea_macos_smoke_log("[gea-macos] after explicit delegate launch");
		gea_macos_smoke_log("[gea-macos] before NSApplication run");
		[app run];
		gea_macos_smoke_log("[gea-macos] after NSApplication run");
	}
	return 0;
}
