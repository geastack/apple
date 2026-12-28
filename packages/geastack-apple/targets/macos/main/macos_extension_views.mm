#include "macos_extension_views.h"

#include "../../shared/pointer_claim.h"
#include "../include/gea_appkit_host.h"
#include "native_identity.h"
#include "ui/tree_internal.h"
#include "ui/tree_state.h"

#import <objc/runtime.h>

#include <cmath>
#include <cstring>
#include <unordered_map>

extern "C" void gea_ui_note_delegated_listener(int node, const char *type);

namespace gea::macos {

int nodeIdForView(NSView *view);

namespace {

using namespace gea::embedded::ui;

// The elements with a JSX handler for pointers. The engine marks those whose
// type presses the element, and that mark also keeps a press from dragging the
// window (windowDragElement), so a handler for moves alone is noted only here.
std::unordered_map<int, gea::framework::identity::Owner> &jsxListeners()
{
	static std::unordered_map<int, gea::framework::identity::Owner> nodes;
	return nodes;
}

// What the native views draw of a node's box (macos_renderer.mm).
bool boxPaints(int id)
{
	const Tree &tree = Tree::instance();
	const Node &node = tree.node(id);
	const auto &style = node.style;
	// The boxes shown by a control or a picture of their own.
	if (const char *tag = tree.tagName(id))
		for (const char *native : {"input", "select", "stepper", "progress", "textarea", "vibrancy", "symbol", "svg"})
			if (std::strcmp(tag, native) == 0) return true;
	if (style.has_bg && style.bg_alpha > 0) return true;
	const auto &rare = rstyle(style);
	if (style.bg_fill != 0 || rare.bg_radial_gradient || rare.bg_url != 0) return true;
	if (style.border_alpha > 0)
		for (int side = 0; side < 4; ++side)
			if (computedBorderWidth(style, side) > 0) return true;
	// An inset shadow is drawn in the box, an outer one only around it
	// (applyBoxShadow).
	if (rare.box_shadow_inset && rare.box_shadow_alpha > 0) return true;
	for (const auto &shadow : rare.extra_box_shadows) {
		if (shadow.alpha == 0) break;
		if (shadow.inset) return true;
	}
	return false;
}

bool listens(int id)
{
	const auto &nodes = jsxListeners();
	const auto found = nodes.find(id);
	if (found != nodes.end() && gea::framework::identity::current(id, found->second)) return true;
	// Elements of the window's own chrome (macos_windows.mm).
	const Tree &tree = Tree::instance();
	return tree.hasAttribute(id, "data-window-drag") || tree.hasAttribute(id, "data-window-action");
}

// The labels draw every text opaque, so each one paints.
constexpr gea::apple::ClaimRules kRules{.boxPaints = boxPaints, .listens = listens, .wheel = true, .movesAndScales = true};

// The renderer stamps the root's view, as every other, with its node.
bool isInterfaceView(NSView *view) { return objc_getAssociatedObject(view, "gea.node_id") != nil; }

// The root's own subview that holds `view`; nil for the root and what is not in it.
NSView *topLevelView(NSView *root, NSView *view)
{
	while (view && view.superview != root) view = view.superview;
	return view;
}

bool interfaceClaims(NSView *root, NSView *hit, NSPoint local)
{
	// A scroller is a view of a scrolling box, with no node.
	if ([hit isKindOfClass:NSScroller.class]) return true;
	const int x = static_cast<int>(std::floor(local.x));
	const int y = static_cast<int>(std::floor(root.bounds.size.height - local.y));
	return gea::apple::interfaceClaims(nodeIdForView(hit), x, y, kRules);
}

}  // namespace

NSView *interfaceViewOver(NSView *root, NSView *added)
{
	if (!gea_appkit_host_has_extensions() || isInterfaceView(added)) return nil;
	for (NSView *view in root.subviews)
		if (view != added && isInterfaceView(view)) return view;
	return nil;
}

bool isExtensionHit(NSView *root, NSView *hit)
{
	if (!gea_appkit_host_has_extensions()) return false;
	NSView *top = topLevelView(root, hit);
	return top && !isInterfaceView(top);
}

NSView *hitPastInterface(NSView *root, NSPoint point, NSView *hit)
{
	if (!hit || !gea_appkit_host_has_extensions()) return hit;
	NSView *top = topLevelView(root, hit);
	if (!top || !isInterfaceView(top)) return hit;
	const NSPoint local = [root convertPoint:point fromView:root.superview];
	// The extension's answer first: a surface that only draws has none, and the
	// interface need not be looked at.
	NSView *below = nil;
	for (NSView *view in root.subviews.reverseObjectEnumerator)
		if (!isInterfaceView(view) && (below = [view hitTest:local])) break;
	return below && !interfaceClaims(root, hit, local) ? below : hit;
}

void endEditingForExtensionPress(NSView *root, NSEvent *event)
{
	if (event.type != NSEventTypeLeftMouseDown || !gea_appkit_host_has_extensions()) return;
	NSWindow *window = root.window;
	NSResponder *editing = window.firstResponder;
	// What an extension's own view edits is its business.
	if (![editing isKindOfClass:NSView.class] || editing == root) return;
	NSView *top = topLevelView(root, static_cast<NSView *>(editing));
	if (!top || !isInterfaceView(top)) return;
	const NSPoint point = [root.superview convertPoint:event.locationInWindow fromView:nil];
	if (isExtensionHit(root, [root hitTest:point])) [window makeFirstResponder:root.acceptsFirstResponder ? root : nil];
}

}  // namespace gea::macos

extern "C" void gea_macos_note_jsx_listener(int node, const char *type)
{
	gea_ui_note_delegated_listener(node, type);
	if (!type || !gea_appkit_host_has_extensions()) return;
	if (!gea::apple::isPointerEventType(type) && std::strcmp(type, "wheel") != 0) return;
	gea::macos::jsxListeners()[node] = gea::framework::identity::node(node);
}
