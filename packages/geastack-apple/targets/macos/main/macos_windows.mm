// `<window>` on macOS: each `<window>` element in the tree is its own titled,
// resizable NSWindow in this process (macos_windows.h).
//
// The element's subtree is ordinary tree content -- the same stores, the same
// reactive updates, the same event dispatch -- that the engine keeps out of its
// parent's layout and painting (engine node_model.h `isDetachedRoot`). Here it
// is laid out as its own root at the window's content size and rendered into
// the window: a GeaContentView for ordinary content, or the native split shell
// (macos_native_shell.mm) when the window's content is a `<glass-split>`.
#import "macos_windows.h"

#import <QuartzCore/CADisplayLink.h>

#include "macos_content_view.h"
#include "macos_key_event.h"
#include "macos_native_shell.h"
#include "macos_renderer.h"

#include "events.h"
#include "host/menu_bar.h"
#include "ui/node.h"
#include "ui/node_model.h"
#include "ui/tree_events.h"
#include "ui/tree_internal.h"

#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <string>
#include <vector>

using gea::embedded::ui::NodeHandle;
using gea::embedded::ui::Tree;

namespace {

NSString *attributeString(int node, const char *name)
{
	Tree &tree = Tree::instance();
	if (!tree.hasAttribute(node, name)) return nil;
	const char *value = tree.getAttribute(node, name);
	return [NSString stringWithUTF8String:value ? value : ""];
}

// JSX writes `minWidth`; markup written by hand may say `min-width`.
double attributeNumber(int node, std::initializer_list<const char *> names, double fallback)
{
	for (const char *name : names) {
		NSString *value = attributeString(node, name);
		if (value.length == 0) continue;
		const double number = value.doubleValue;
		if (std::isfinite(number) && number > 0) return number;
	}
	return fallback;
}

bool connectedTo(int node, int root)
{
	Tree &tree = Tree::instance();
	for (int id = node, left = tree.nodeCount(); left > 0 && id >= 0 && id < tree.nodeCount(); --left, id = tree.node(id).parent)
		if (id == root) return true;
	return false;
}

int glassSplitUnder(int node, int depth = 0)
{
	Tree &tree = Tree::instance();
	if (node < 0 || node >= tree.nodeCount() || depth > 4) return -1;
	if (depth > 0 && std::strcmp(tree.tagName(node), "glass-split") == 0) return node;
	if (depth > 0 && tree.isDetachedRoot(node)) return -1;
	for (int child = tree.node(node).first_child; child >= 0; child = tree.node(child).next_sibling) {
		const int found = glassSplitUnder(child, depth + 1);
		if (found >= 0) return found;
	}
	return -1;
}

// A key event for the `<window>` rooted at `root`: its focused element when
// there is one, else the window's own first element, so `onKeyDown` on the
// window's content (or the window) runs -- the same aim the main window takes.
bool dispatchHostedKey(NSEvent *native, int root, bool up)
{
	Tree &tree = Tree::instance();
	if (root < 0 || root >= tree.nodeCount()) return false;
	auto event = geaNativeKey(native, false, up);
	int target = root;
	for (int id = tree.activeInputId(); id >= 0 && id < tree.nodeCount(); id = tree.node(id).parent)
		if (id == root) { target = tree.activeInputId(); break; }
	if (target == root && tree.node(root).first_child >= 0) target = tree.node(root).first_child;
	event.targetId = target;
	event.target = gea::framework::events::EventTarget(target);
	event.currentTargetId = root;
	event.currentTarget = gea::framework::events::EventTarget(root);
	gea::embedded::ui::dispatchRootKeyEvent(event, false);
	return static_cast<bool>(event.defaultPrevented);
}

// The nearest node at or above `node`, inside the `<window>` `root`, that
// carries `name`; -1 when none does.
int windowAncestorWith(int node, int root, const char *name)
{
	Tree &tree = Tree::instance();
	for (int id = node, left = tree.nodeCount(); left > 0 && id >= 0 && id < tree.nodeCount(); --left, id = tree.node(id).parent) {
		if (tree.hasAttribute(id, name)) return id;
		if (id == root) break;
	}
	return -1;
}

// The `data-window-drag` element a mouse-down on `node` drags the window by:
// none when a node between them handles pointer input itself (a listener of
// its own or a delegated JSX onClick) or is a text field.
int windowDragElement(int node, int root)
{
	Tree &tree = Tree::instance();
	const int drag = windowAncestorWith(node, root, "data-window-drag");
	if (drag < 0) return -1;
	for (int id = node; id >= 0 && id != drag; id = tree.node(id).parent) {
		const char *tag = tree.tagName(id);
		if (tree.handlesPointerEvents(id)) return -1;
		if (tag && (std::strcmp(tag, "input") == 0 || std::strcmp(tag, "textarea") == 0 || std::strcmp(tag, "button") == 0)) return -1;
	}
	return drag;
}

// The window's close button: the delegate hides it and fires `close`.
void closeLikeCloseButton(NSWindow *window)
{
	id<NSWindowDelegate> delegate = window.delegate;
	if ([delegate respondsToSelector:@selector(windowShouldClose:)] && ![delegate windowShouldClose:window]) return;
	[window close];
}

bool performWindowAction(NSWindow *window, const char *action)
{
	if (!action) return false;
	if (std::strcmp(action, "close") == 0) closeLikeCloseButton(window);
	else if (std::strcmp(action, "minimize") == 0) [window miniaturize:nil];
	else if (std::strcmp(action, "zoom") == 0) [window zoom:nil];
	else return false;
	return true;
}

// A double-click on a drag area does what the system's "double-click a
// window's title bar to" setting says.
void titleBarDoubleClick(NSWindow *window)
{
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSString *action = [defaults stringForKey:@"AppleActionOnDoubleClick"];
	if ([action isEqualToString:@"None"]) return;
	if ([action isEqualToString:@"Minimize"] || (!action && [defaults boolForKey:@"AppleMiniaturizeOnDoubleClick"]))
		[window miniaturize:nil];
	else
		[window zoom:nil];
}

// A mouse-down this close to a resizable window's edge (inside or just outside
// it) is AppKit's to resize the window with: a drag area under it, such as a
// borderless window's own masthead along the top, must not take it.
bool inResizeBand(NSWindow *window, NSPoint point)
{
	if (!(window.styleMask & NSWindowStyleMaskResizable) || (window.styleMask & NSWindowStyleMaskFullScreen)) return false;
	constexpr CGFloat band = 5;
	const NSSize size = window.frame.size;
	return point.x < band || point.y < band || point.x > size.width - band || point.y > size.height - band;
}

uint64_t gLastLayoutSerial = 0;
NSSize gLastMainSize = NSZeroSize;
bool gLayoutForced = true;

}  // namespace

@class GeaWindowHost;
@interface GeaWindows ()
+ (BOOL)updateActivationPolicy;
+ (void)auxiliaryFrameFrom:(GeaWindowHost *)host;
@end

// A window whose content is the native split shell has no Gea view holding the
// keyboard (its panes are plain container views); keys nothing else took
// arrive here and go to the window's tree.
//
// It also gives the app's own window chrome its behaviour: a mouse-down on a
// `data-window-drag` element moves the window (a double-click zooms), a click
// on a `data-window-action` element closes, minimizes or zooms it, and Cmd-W /
// Cmd-M work with the standard buttons hidden.
@interface GeaHostedWindow : NSWindow
@property(nonatomic) int geaKeyRoot;
@property(nonatomic) int geaPendingAction;
@end

@implementation GeaHostedWindow
- (void)sendEvent:(NSEvent *)event
{
	const int root = [GeaWindows nodeForWindow:self];
	if (event.type == NSEventTypeLeftMouseDown && root >= 0 && inResizeBand(self, event.locationInWindow)) {
		self.geaPendingAction = -1;
	} else if (event.type == NSEventTypeLeftMouseDown && root >= 0) {
		self.geaPendingAction = -1;
		const int node = gea::macos::nodeAtWindowPoint(self, event.locationInWindow, nullptr, nullptr);
		if (node >= 0) {
			const int action = windowAncestorWith(node, root, "data-window-action");
			if (action >= 0) {
				self.geaPendingAction = action;
			} else if (windowDragElement(node, root) >= 0) {
				// The event stops here, so it brings the window forward itself.
				if (!self.isKeyWindow) [self makeKeyAndOrderFront:nil];
				if (event.clickCount == 2) titleBarDoubleClick(self);
				else [self performWindowDragWithEvent:event];
				return;
			}
		}
	} else if (event.type == NSEventTypeLeftMouseUp && self.geaPendingAction >= 0) {
		const int action = self.geaPendingAction;
		self.geaPendingAction = -1;
		[super sendEvent:event];
		// The control acts once the click has reached the app, and only when the
		// button comes up over the control it went down on.
		const int node = gea::macos::nodeAtWindowPoint(self, event.locationInWindow, nullptr, nullptr);
		if (root >= 0 && node >= 0 && windowAncestorWith(node, root, "data-window-action") == action)
			performWindowAction(self, Tree::instance().getAttribute(action, "data-window-action"));
		return;
	}
	[super sendEvent:event];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event
{
	const NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
	if (flags == NSEventModifierFlagCommand) {
		NSString *key = event.charactersIgnoringModifiers.lowercaseString;
		if ([key isEqualToString:@"w"]) { closeLikeCloseButton(self); return YES; }
		if ([key isEqualToString:@"m"]) { [self miniaturize:nil]; return YES; }
	}
	return [super performKeyEquivalent:event];
}
- (void)keyDown:(NSEvent *)event
{
	if (self.geaKeyRoot >= 0 && dispatchHostedKey(event, self.geaKeyRoot, false)) return;
	[super keyDown:event];
}
- (void)keyUp:(NSEvent *)event
{
	if (self.geaKeyRoot >= 0 && dispatchHostedKey(event, self.geaKeyRoot, true)) return;
	[super keyUp:event];
}
@end

@interface GeaWindowHost : NSObject <NSWindowDelegate> {
@public
	int _node;
	gea::framework::events::EventTarget _owner;
}
@property(nonatomic, strong) GeaHostedWindow *window;
@property(nonatomic, strong) GeaContentView *content;
@property(nonatomic, strong) GeaSplitShell *shell;
@property(nonatomic, strong) id displayLink;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *focusToken;
@property(nonatomic) BOOL hiddenByUser;
@property(nonatomic) BOOL split;
@property(nonatomic, copy) NSString *chrome;
@property(nonatomic) NSSize laidOutSize;
@end

static NSMutableArray<GeaWindowHost *> *gHosts = nil;

@implementation GeaWindowHost

- (instancetype)initWithNode:(int)node
{
	if (!(self = [super init])) return nil;
	_node = node;
	_owner = gea::framework::events::EventTarget(node);
	_laidOutSize = NSZeroSize;
	const int width = static_cast<int>(attributeNumber(node, {"width"}, 960));
	const int height = static_cast<int>(attributeNumber(node, {"height"}, 640));
	const bool split = glassSplitUnder(node) >= 0;
	NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
	                          NSWindowStyleMaskResizable;
	// The split shell's sidebar glass and unified toolbar reach the top edge.
	if (split) style |= NSWindowStyleMaskFullSizeContentView;
	GeaHostedWindow *window = [[GeaHostedWindow alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
	                                                             styleMask:style
	                                                               backing:NSBackingStoreBuffered
	                                                                 defer:NO];
	window.geaKeyRoot = -1;
	window.geaPendingAction = -1;
	_split = split;
	window.releasedWhenClosed = NO;
	window.delegate = self;
	window.tabbingMode = NSWindowTabbingModeDisallowed;
	window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
	self.window = window;
	[self applyAttributes];

	GeaContentView *content = [[GeaContentView alloc] initWithFrame:[window.contentView bounds]];
	content.geaHostedRoot = node;
	content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	content.wantsLayer = YES;
	window.contentView = content;
	self.content = content;
	if (split) {
		self.shell = [GeaSplitShell shellForRootNode:node window:window];
		if (self.shell) {
			// The split controller resizes the window to its fitting size.
			[window setContentSize:NSMakeSize(width, height)];
			window.geaKeyRoot = node;
			self.content = nil;
		}
	}

	// A window the user moved or resized reopens where they left it -- except
	// under a scripted replay, whose screenshots need the authored size.
	const bool replay = std::getenv("GEA_MACOS_REPLAY_PLAN") != nullptr;
	NSString *autosave = self.title.length ? [@"gea.window." stringByAppendingString:self.title] : nil;
	if (replay || !autosave || ![window setFrameUsingName:autosave]) [window center];
	if (!replay && autosave) window.frameAutosaveName = autosave;
	return self;
}

- (void)applyAttributes
{
	NSString *title = attributeString(_node, "title");
	if (!title.length) {
		title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
		            ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"]
		            ?: NSProcessInfo.processInfo.processName;
	}
	if (![title isEqualToString:self.title]) {
		self.title = title;
		self.window.title = title;
	}
	NSString *chrome = [attributeString(_node, "chrome") isEqualToString:@"none"] ? @"none" : @"native";
	if (![chrome isEqualToString:self.chrome]) {
		self.chrome = chrome;
		[self applyChrome:[chrome isEqualToString:@"none"]];
	}
	const NSSize minimum = NSMakeSize(attributeNumber(_node, {"minWidth", "min-width", "minwidth"}, 320),
	                                  attributeNumber(_node, {"minHeight", "min-height", "minheight"}, 240));
	if (!NSEqualSizes(minimum, self.window.contentMinSize)) self.window.contentMinSize = minimum;
	NSString *focus = attributeString(_node, "focus") ?: @"";
	if (self.focusToken && ![focus isEqualToString:self.focusToken]) [self present];
	self.focusToken = focus;
}

// `chrome="none"`: the content fills the whole window under a transparent,
// title-less title bar with the standard buttons hidden. The window keeps its
// shadow, rounded corners, edge resizing and key equivalents.
- (void)applyChrome:(BOOL)none
{
	NSWindow *window = self.window;
	const NSRect frame = window.frame;
	NSWindowStyleMask style = window.styleMask;
	if (none || self.split) style |= NSWindowStyleMaskFullSizeContentView;
	else style &= ~NSWindowStyleMaskFullSizeContentView;
	window.styleMask = style;
	window.titlebarAppearsTransparent = none;
	window.titleVisibility = none ? NSWindowTitleHidden : NSWindowTitleVisible;
	for (NSWindowButton button : {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton})
		[window standardWindowButton:button].hidden = none;
	window.appearance = none ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
	// A change after opening keeps the window where it is, at its size.
	if (window.isVisible) [window setFrame:frame display:YES];
	gLayoutForced = true;
}

- (void)present
{
	self.hiddenByUser = NO;
	// A window takes over from the menu bar panel.
	if (gea::host::MenuBar.active() && gea::host::MenuBar.shown()) gea::host::MenuBar.hide();
	const BOOL becameRegular = [GeaWindows updateActivationPolicy];
	if (becameRegular && NSApp.active) {
		// The app was activated as an accessory (the panel click), so the Dock's
		// Cmd-Tab order never saw it; turned regular while active, it is listed
		// last, and activating an app that is already active changes nothing.
		// Hand activation to the Dock (it raises no windows), and once this app
		// has really resigned (deactivation is asynchronous), activate it again:
		// a fresh activation as a regular app puts it first in Cmd-Tab.
		NSWindow *window = self.window;
		__block id observer = nil;
		__block BOOL done = NO;
		void (^reactivate)(void) = ^{
			if (done) return;
			done = YES;
			if (observer) [NSNotificationCenter.defaultCenter removeObserver:observer];
			observer = nil;
			[NSApp activateIgnoringOtherApps:YES];
			[window makeKeyAndOrderFront:nil];
		};
		observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification
		                                                           object:NSApp
		                                                            queue:NSOperationQueue.mainQueue
		                                                       usingBlock:^(NSNotification *) { reactivate(); }];
		NSRunningApplication *dock =
		    [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject;
		if (!dock || ![dock activateWithOptions:0]) [NSApp deactivate];
		// Never left without the window if the resign does not come.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), reactivate);
	} else {
		[NSApp activateIgnoringOtherApps:YES];
	}
	[self.window makeKeyAndOrderFront:nil];
	if (self.content && self.window.firstResponder == self.window) [self.window makeFirstResponder:self.content];
	if (@available(macOS 14.0, *)) {
		if (!self.displayLink) {
			CADisplayLink *link = [self.window displayLinkWithTarget:self selector:@selector(displayLinkFired:)];
			[link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
			self.displayLink = link;
		}
	}
}

- (void)displayLinkFired:(id)link
{
	(void)link;
	[GeaWindows auxiliaryFrameFrom:self];
}

- (BOOL)alive
{
	Tree &tree = Tree::instance();
	return _owner.valid() && tree.isDetachedRoot(_node) && connectedTo(_node, tree.mountedRoot());
}

- (void)destroy
{
	if (@available(macOS 14.0, *)) [(CADisplayLink *)self.displayLink invalidate];
	self.displayLink = nil;
	self.window.delegate = nil;
	[self.window orderOut:nil];
	[self.window close];
}

#pragma mark NSWindowDelegate

// The user closed the window. It is hidden, and `close` tells the app, which
// unmounts the element; one that stays mounted reappears when `focus` changes.
- (BOOL)windowShouldClose:(NSWindow *)sender
{
	(void)sender;
	self.hiddenByUser = YES;
	[self.window orderOut:nil];
	[GeaWindows updateActivationPolicy];
	if (_owner.valid()) {
		gea::framework::events::PointerEvent event;
		event.type = gea::framework::events::PointerEventType::Close;
		event.targetId = _node;
		event.bubbles = true;
		event.cancelable = false;
		Tree::instance().dispatchEvent(event);
	}
	return NO;
}

- (void)windowDidResize:(NSNotification *)notification
{
	(void)notification;
	// During a live drag the content is laid out and synced right here, before
	// AppKit draws this step: left to the next display-link frame, AppKit would
	// first draw the new size with the old frames (anchored bottom-left, as the
	// content view is unflipped) and the whole layout would jump on every step.
	// A live resize runs in AppKit's own tracking loop, never inside a frame.
	static bool syncing = false;
	if (self.window.inLiveResize && !syncing) {
		id delegate = NSApp.delegate;
		if ([delegate respondsToSelector:@selector(tick)]) {
			syncing = true;
			[delegate performSelector:@selector(tick)];
			syncing = false;
			return;
		}
	}
	// Otherwise this lands the final size at once, deferred, since a resize can
	// come from inside a frame (the window's own creation, a scripted resize).
	static bool scheduled = false;
	if (scheduled) return;
	scheduled = true;
	dispatch_async(dispatch_get_main_queue(), ^{
		scheduled = false;
		id delegate = NSApp.delegate;
		if ([delegate respondsToSelector:@selector(tick)]) [delegate performSelector:@selector(tick)];
	});
}

- (void)windowDidMiniaturize:(NSNotification *)notification
{
	(void)notification;
	[GeaWindows updateActivationPolicy];
}

@end

@implementation GeaWindows

+ (NSMutableArray<GeaWindowHost *> *)hosts
{
	if (!gHosts) gHosts = [NSMutableArray array];
	return gHosts;
}

+ (BOOL)hasWindows
{
	return gHosts.count > 0;
}

+ (BOOL)anyVisible
{
	for (GeaWindowHost *host in gHosts)
		if (host.window.isVisible) return YES;
	return NO;
}

+ (NSWindow *)mainWindow
{
	id delegate = NSApp.delegate;
	if ([delegate respondsToSelector:@selector(window)]) {
		id window = [delegate performSelector:@selector(window)];
		if ([window isKindOfClass:[NSWindow class]]) return window;
	}
	return nil;
}

// A menu bar app has no Dock icon or app menu; while one of its windows is
// open it gets both (and Cmd-Tab), and gives them up when the last one closes.
// Returns YES when this call turned the app regular.
+ (BOOL)updateActivationPolicy
{
	if (!gea::host::MenuBar.active()) return NO;
	bool open = false;
	for (GeaWindowHost *host in gHosts)
		if (!host.hiddenByUser && !host.window.isMiniaturized) open = true;
	const NSApplicationActivationPolicy wanted =
	    open ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
	if (NSApp.activationPolicy == wanted) return NO;
	[NSApp setActivationPolicy:wanted];
	return open;
}

+ (void)auxiliaryFrameFrom:(GeaWindowHost *)host
{
	// The main window's display link drives frames while it is on screen; the
	// first visible `<window>` drives them otherwise (a hidden menu bar panel).
	NSWindow *main = [self mainWindow];
	if (main.isVisible) return;
	for (GeaWindowHost *candidate in gHosts) {
		if (!candidate.window.isVisible) continue;
		if (candidate != host) return;
		id delegate = NSApp.delegate;
		if ([delegate respondsToSelector:@selector(tick)]) [delegate performSelector:@selector(tick)];
		return;
	}
}

+ (void)reconcile
{
	Tree &tree = Tree::instance();
	const int mounted = tree.mountedRoot();
	if (mounted < 0 && gHosts.count == 0) return;
	std::vector<int> found;
	for (int i = 0; i < tree.nodeCount(); ++i)
		if (tree.isDetachedRoot(i) && connectedTo(i, mounted)) found.push_back(i);
	if (found.empty() && gHosts.count == 0) return;

	NSMutableArray<GeaWindowHost *> *hosts = [self hosts];
	bool changed = false;
	for (GeaWindowHost *host in [hosts copy]) {
		if ([host alive]) continue;
		[host destroy];
		[hosts removeObject:host];
		changed = true;
	}
	for (int node : found) {
		GeaWindowHost *existing = nil;
		for (GeaWindowHost *host in hosts)
			if (host->_node == node) { existing = host; break; }
		if (existing) {
			[existing applyAttributes];
			continue;
		}
		GeaWindowHost *host = [[GeaWindowHost alloc] initWithNode:node];
		[hosts addObject:host];
		[host present];
		changed = true;
	}
	if (changed) {
		gLayoutForced = true;
		[self updateActivationPolicy];
	}
}

+ (void)layoutAndSyncMainView:(NSView *)mainView mainShell:(GeaSplitShell *)mainShell mainRoot:(int)mainRoot
{
	Tree &tree = Tree::instance();
	bool resized = gLayoutForced;
	NSSize mainSize = mainView.bounds.size;
	if (mainShell) {
		if ([mainShell updatePaneFrames]) resized = true;
	} else if (!NSEqualSizes(mainSize, gLastMainSize)) {
		resized = true;
	}
	for (GeaWindowHost *host in gHosts) {
		if (host.shell) {
			if ([host.shell updatePaneFrames]) resized = true;
		} else if (!NSEqualSizes(host.content.bounds.size, host.laidOutSize)) {
			resized = true;
		}
	}

	// Lay out only when the tree or a viewport changed. Several roots share the
	// engine's one "last laid-out viewport", so every window laid out is a full
	// pass, and so is the main root after it. The refresh serial bumps for any
	// refresh anywhere -- a canvas repainting in the main window, a class
	// flipping there -- so windows are laid out again only when something in a
	// `<window>` subtree changed or a viewport did; otherwise the main root keeps
	// its record and its pass stays cheap. Windows first and the main root last
	// leave that record on the mounted root, where the engine's own refresh
	// expects it.
	const int windowChanges = tree.takeDetachedRootChanges();
	bool layoutWindows = resized || (windowChanges & Tree::kDetachedLayout);
	// A content change inside a window that did not resize re-lays only the
	// stable boxes around the changed nodes. That leaves the engine's viewport
	// record on the main root, so the main root needs no pass either; only when
	// some window cannot be laid out that way do all of them take a full pass.
	if (layoutWindows && !resized) {
		bool scoped = true;
		for (GeaWindowHost *host in gHosts) {
			if (host.shell || host->_node < 0 || host->_node >= tree.nodeCount() || host.laidOutSize.width <= 0) {
				scoped = false;
				break;
			}
		}
		if (scoped) {
			for (GeaWindowHost *host in gHosts)
				if (!tree.relayoutDetachedRoot(host->_node)) scoped = false;
		}
		if (scoped) layoutWindows = false;
	}
	bool laidOut = false;
	if (layoutWindows || tree.refreshSerial() != gLastLayoutSerial) {
		laidOut = true;
		for (GeaWindowHost *host in gHosts) {
			if (!layoutWindows) continue;
			if (host.shell) {
				[host.shell layoutPanes];
				continue;
			}
			const NSSize size = host.content.bounds.size;
			const int w = static_cast<int>(size.width), h = static_cast<int>(size.height);
			if (w <= 0 || h <= 0 || host->_node < 0 || host->_node >= tree.nodeCount()) continue;
			if (!NSEqualSizes(size, host.laidOutSize)) {
				NodeHandle(host->_node).style().width(w);
				NodeHandle(host->_node).style().height(h);
			}
			tree.computeLayout(host->_node, w, h);
			host.laidOutSize = size;
		}
		if (mainShell) {
			[mainShell layoutPanes];
		} else if (mainRoot >= 0) {
			const int w = static_cast<int>(mainSize.width), h = static_cast<int>(mainSize.height);
			NodeHandle(mainRoot).style().width(w);
			NodeHandle(mainRoot).style().height(h);
			tree.computeLayout(mainRoot, w, h);
			gLastMainSize = mainSize;
		}
		gLastLayoutSerial = tree.refreshSerial();
		gLayoutForced = false;
	}
	// What changed in the windows, node by node. Taken every pass so the record
	// starts again from here.
	std::vector<int> changedNodes, relaidBoxes;
	const bool changesKnown = tree.takeDetachedSyncNodes(changedNodes, relaidBoxes);
	// Nothing was laid out and nothing in a window changed: every view already
	// shows the tree. Re-syncing would diff every node of every window (text
	// attributes included) each frame for nothing -- the cost that made a long
	// list in a `<window>` scroll at a few frames a second.
	if (!laidOut && windowChanges == 0) return;
	// The main window refreshing (a canvas repainting there) says nothing about
	// the windows: they are walked only when something in them changed. A
	// change that needed no full layout re-syncs just the nodes it touched (a
	// virtual list recycling a row as it scrolls: that row, not the window).
	bool scopedWindows = !layoutWindows && windowChanges != 0 && changesKnown;
	for (GeaWindowHost *host in gHosts)
		if (host.shell) scopedWindows = false;
	const bool syncWindows = (layoutWindows || windowChanges != 0) && !scopedWindows;

	std::vector<gea::macos::SyncRoot> roots;
	if (mainShell) [mainShell appendSyncRoots:&roots];
	else if (mainRoot >= 0 && mainView) roots.push_back({mainView, mainRoot, 0, 0, mainRoot});
	for (GeaWindowHost *host in gHosts) {
		if (host.shell) {
			[host.shell appendSyncRoots:&roots];
			continue;
		}
		const int node = host->_node;
		if (node < 0 || node >= tree.nodeCount() || host.laidOutSize.width <= 0) continue;
		const auto &layout = tree.node(node).layout;
		for (int child = tree.node(node).first_child; child >= 0; child = tree.node(child).next_sibling)
			roots.push_back({host.content, child, static_cast<int>(layout.x), static_cast<int>(layout.y), node, !syncWindows});
	}
	gea::macos::MacosRenderer::instance().syncRoots(roots.data(), roots.size());
	bool full = syncWindows;
	if (scopedWindows && !gea::macos::MacosRenderer::instance().syncWindowChanges(roots.data(), roots.size(), changedNodes, relaidBoxes)) {
		// A change the scoped sync could not place: the windows in full.
		for (auto &root : roots) root.keep = false;
		gea::macos::MacosRenderer::instance().syncRoots(roots.data(), roots.size());
		full = true;
	}
	// A full sync already shows every change recorded since the layout above
	// (a live resize runs this from windowDidResize:, and the display link
	// would otherwise walk every window again for the same records).
	if (full) {
		(void)tree.takeDetachedRootChanges();
		std::vector<int> changedAgain, relaidAgain;
		(void)tree.takeDetachedSyncNodes(changedAgain, relaidAgain);
	}
}

+ (void)showAll
{
	for (GeaWindowHost *host in gHosts) [host present];
}

+ (NSWindow *)windowNamed:(NSString *)title
{
	for (GeaWindowHost *host in gHosts)
		if ([host.title isEqualToString:title]) return host.window;
	NSScanner *scanner = [NSScanner scannerWithString:title];
	NSInteger index = 0;
	if ([scanner scanInteger:&index] && scanner.isAtEnd && index >= 0 && index < static_cast<NSInteger>(gHosts.count))
		return gHosts[static_cast<NSUInteger>(index)].window;
	return nil;
}

+ (BOOL)performWindowActionForNode:(int)node window:(NSWindow *)window
{
	const int root = [self nodeForWindow:window];
	const int action = root >= 0 ? windowAncestorWith(node, root, "data-window-action") : -1;
	return action >= 0 && performWindowAction(window, Tree::instance().getAttribute(action, "data-window-action"));
}

+ (int)windowDragElementForNode:(int)node window:(NSWindow *)window
{
	const int root = [self nodeForWindow:window];
	return root >= 0 ? windowDragElement(node, root) : -1;
}

+ (int)windowDragElementForNode:(int)node root:(int)root
{
	return root >= 0 ? windowDragElement(node, root) : -1;
}

+ (BOOL)dragMainWindow:(NSWindow *)window withEvent:(NSEvent *)event root:(int)root
{
	if (event.type != NSEventTypeLeftMouseDown || root < 0 || inResizeBand(window, event.locationInWindow)) return NO;
	const int node = gea::macos::nodeAtWindowPoint(window, event.locationInWindow, nullptr, nullptr);
	if (node < 0 || windowDragElement(node, root) < 0) return NO;
	if (!window.isKeyWindow) [window makeKeyAndOrderFront:nil];
	if (event.clickCount == 2) titleBarDoubleClick(window);
	else [window performWindowDragWithEvent:event];
	return YES;
}

+ (int)nodeForWindow:(NSWindow *)window
{
	for (GeaWindowHost *host in gHosts)
		if (host.window == window) return host->_node;
	return -1;
}

+ (NSArray<NSDictionary *> *)describe
{
	NSMutableArray *windows = [NSMutableArray array];
	for (GeaWindowHost *host in gHosts) {
		const NSRect frame = host.window.frame;
		const NSSize content = [host.window contentRectForFrameRect:frame].size;
		[windows addObject:@{
			@"title": host.title ?: @"",
			@"windowNumber": @(host.window.windowNumber),
			@"visible": @(host.window.isVisible),
			@"key": @(host.window.isKeyWindow),
			@"width": @(content.width),
			@"height": @(content.height),
			@"shell": @(host.shell != nil),
			@"chrome": host.chrome ?: @"native",
		}];
	}
	return windows;
}

@end

extern "C" bool gea_macos_focus_hosted_window(int nodeId)
{
	for (GeaWindowHost *host in gHosts) {
		if (host->_node != nodeId) continue;
		[host present];
		return true;
	}
	return false;
}
