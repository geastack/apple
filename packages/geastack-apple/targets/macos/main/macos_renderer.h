#pragma once

#ifdef __OBJC__
@class NSView;
@class NSArray;
@class NSEvent;
@class NSWindow;
#else
struct NSView;
struct NSArray;
struct NSEvent;
struct NSWindow;
#endif
#include <CoreGraphics/CGGeometry.h>
#include <vector>

namespace gea::macos {

// Publish arranged geometry for app-owned Gea controls before dispatch.
void publishControlEventBounds(int nodeId);
// Called only after AppKit accepts the actual root responder transition.
void nativeRootFocusChanged(NSView*view,bool focused,int nodeId);
// Dispatches a scroll-wheel NSEvent as a DOM `wheel` event to the Gea node
// under `locationInWindow` (window base coordinates) in `window`, and returns
// true when a listener called preventDefault() -- the caller then drops the
// event so the enclosing NSScrollView does not scroll. Returns false (forward
// the event unchanged) when nothing listens for `wheel` or no Gea view is hit.
// The app-wide local scroll monitor calls this with the event's own window and
// location; the replay harness passes them for its synthesized event.
bool dispatchWheelEvent(NSEvent *event, NSWindow *window, CGPoint locationInWindow);

// The Gea node under `locationInWindow` (window base coordinates) in `window`,
// or -1, with the point in that node's tree coordinates -- the space the root
// press bridge reports presses in (a pane's or a `<window>`'s own space).
int nodeAtWindowPoint(NSWindow *window, CGPoint locationInWindow, int *treeX, int *treeY);

#ifdef __OBJC__
// One laid-out subtree rendered into `view`. `originX`/`originY` are the tree
// coordinates of the view's top-left corner; `focusRoot` (>= 0) makes the view
// the keyboard root for that subtree, as the main window's content view is.
struct SyncRoot {
	__unsafe_unretained NSView *view;
	int node;
	int originX;
	int originY;
	int focusRoot;
	// Unchanged since the last sync: not walked, and its views are kept.
	bool keep = false;
};
#endif

class MacosRenderer {
public:
	static MacosRenderer &instance();

	// Walks the laid-out node tree rooted at rootNodeId and updates a
	// parallel NSView tree under parentForRoot: creating views for new
	// nodes, removing views for nodes that disappeared, reparenting where
	// the tree shape changed, and applying frame/style.
	void sync(NSView *parentForRoot, int rootNodeId);

	// Multi-root variant for the native split shell: each pane is its own
	// layout root rendered into its own container view. paneViews[i] hosts
	// the subtree rooted at rootNodeIds[i]. A single combined unseen-sweep
	// runs across ALL panes so per-pane syncing never evicts another pane's
	// views (which a naive loop of sync() calls would, since each sync()
	// sweeps every map entry it didn't touch).
	void syncPanes(NSArray *paneViews, const int *rootNodeIds);

	// Redraws the views of canvases whose pixels alone changed
	// (Tree::takeMainSyncChanges). False when one has no view yet: the caller
	// then syncs the tree.
	bool redrawCanvases(const std::vector<int> &canvasNodeIds);

	// sync() that restyles only the views of `changed` nodes
	// (Tree::takeMainSyncChanges) and of nodes whose frame moved; every other
	// bound view is only checked in place.
	void syncChanged(NSView *parentForRoot, int rootNodeId, const std::vector<int> &changed);

#ifdef __OBJC__
	// Every root shown this frame, in one pass with one stale-view sweep: the
	// main window (flat or split panes) and each `<window>`'s content. Any
	// separate sync() would evict the views of the roots it did not visit.
	void syncRoots(const SyncRoot *roots, unsigned long count);
	// After syncRoots kept the `<window>` roots: syncs only what
	// Tree::takeDetachedSyncNodes reported in them -- each changed node's
	// subtree, and the views that moved inside each re-laid box. False when a
	// change cannot be placed that way; the caller then syncs the windows in
	// full.
	bool syncWindowChanges(const SyncRoot *roots, unsigned long count, const std::vector<int> &changed,
	                       const std::vector<int> &relaid);
#endif

	// Drop all NSView associations and detach them from their parents.
	// Called on app teardown / tree clear.
	void teardown();

private:
	MacosRenderer() = default;
};

}  // namespace gea::macos
