#pragma once

#ifdef __OBJC__
#import <Cocoa/Cocoa.h>

@class GeaContentView;
@class GeaSplitShell;

// `<window>` on macOS: every `<window>` element mounted in the tree is shown as
// its own titled, resizable NSWindow in this process, its subtree laid out at
// that window's content size and rendered into it. See core index.d.ts
// `NativeWindowProps` for the element's contract.
//
// The app delegate drives it from its frame:
//   [GeaWindows reconcile]  opens windows for new elements, closes the ones
//                           whose element left the tree, applies attributes.
//   [GeaWindows hasWindows] while true, the delegate lays out and syncs every
//                           root (its own and each window's) through
//                           -layoutAndSyncMainView:..., which renders them in
//                           one MacosRenderer::syncRoots pass.
@interface GeaWindows : NSObject
+ (void)reconcile;
+ (BOOL)hasWindows;
// A window is on screen (the menu bar timer and the main window's display link
// then leave frames to its display link).
+ (BOOL)anyVisible;
+ (void)layoutAndSyncMainView:(NSView *)mainView mainShell:(GeaSplitShell *)mainShell mainRoot:(int)mainRoot;
// Bring every window forward (a Dock icon click).
+ (void)showAll;
// The replay harness: the window whose title is `title` (or whose 0-based
// index in opening order is `title`'s integer value).
+ (NSWindow *)windowNamed:(NSString *)title;
// The replay harness: what a click on `node` in `window` does to the window
// itself -- a `data-window-action` close/minimize/zoom (YES when one ran) --
// and the `data-window-drag` element a mouse-down there would drag by (-1).
+ (BOOL)performWindowActionForNode:(int)node window:(NSWindow *)window;
+ (int)windowDragElementForNode:(int)node window:(NSWindow *)window;
// The main window's share of the app chrome a `<window>` gets: a mouse-down on
// a `data-window-drag` element under `root` moves the window (a double-click
// zooms or minimizes, per the system setting). YES when it took the event.
+ (BOOL)dragMainWindow:(NSWindow *)window withEvent:(NSEvent *)event root:(int)root;
+ (int)windowDragElementForNode:(int)node root:(int)root;
// That window's `<window>` node, or -1.
+ (int)nodeForWindow:(NSWindow *)window;
// Every open window, for the replay log: title, windowNumber, size, visible, key, shell, chrome.
+ (NSArray<NSDictionary *> *)describe;
@end
#endif

// el.focus() on a `<window>` (macos_renderer.mm requestFocusNode).
extern "C" bool gea_macos_focus_hosted_window(int nodeId);
