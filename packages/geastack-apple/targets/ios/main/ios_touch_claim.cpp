#include "ios_touch_claim.h"

#include "ios_root_background.h"

#include "ui/tree_internal.h"
#include "ui/tree_state.h"

#include <string_view>

extern "C" void gea_ui_note_delegated_listener(int node, const char *type);

namespace gea::ios {
namespace {

using namespace gea::embedded::ui;

bool isPointerEventType(std::string_view type)
{
	for (std::string_view prefix : {"click", "dblclick", "press", "pointer", "mouse", "touch", "contextmenu"})
		if (type.substr(0, prefix.size()) == prefix) return true;
	return false;
}

bool listensForPointers(const Tree &tree, int node)
{
	if (tree.pressId(node) >= 0) return true;
	const NodeRareData *rare = rareDataFor(node);
	if (!rare) return false;
	if (rare->delegatedPointerListener) return true;
	// The mounted root is the document's body. Every JSX handler is delegated to
	// a listener there (and noted on its own node, above), so those listeners say
	// nothing about where the interface is, like the document's.
	if (node == tree.mountedRoot()) return false;
	// Not any listener: a box that only handles keys must not take the touches.
	for (const auto &entry : rare->listeners.entries)
		if (isPointerEventType(entry.subscribedType)) return true;
	return false;
}

// An element that reacts to a touch without a listener: it scrolls, or shows an
// `:active` background.
bool respondsToTouch(const Node &node)
{
	return node.style.has_active_bg ||
	       (scrollsOverflowX(node.style) && node.layout.scroll_content_width > node.layout.width) ||
	       (scrollsOverflowY(node.style) && node.layout.scroll_content_height > node.layout.height);
}

// What the native views draw for a node (renderer/view_reconciler.mm).
bool paints(const Node &node)
{
	if (node.type != NodeType::View) return true;
	return backgroundPaint(node).alpha > 0 ||
	       (uniformBorderWidth(node.style) > 0 && node.style.border_alpha > 0);
}

// Whether an element at the point paints there, the topmost or one below it.
// The layout box is where the native view is. A box that scrolls is a view of
// its own that takes its touches (GeaNativeScrollContainer).
bool paintsAt(const Tree &tree, int id, int x, int y)
{
	const Node &node = tree.node(id);
	const auto &style = node.style;
	if (isStructuralNodeType(node.type) || style.display == 1 || style.opacity == 0 || style.pointer_events == 1) return false;
	const bool inside = x >= node.layout.x && x < node.layout.x + node.layout.width &&
	                    y >= node.layout.y && y < node.layout.y + node.layout.height;
	if (inside && style.visibility == 0 && paints(node)) return true;
	if (!inside && style.overflow) return false;
	for (int child = node.first_child; child >= 0 && child < tree.nodeCount(); child = tree.node(child).next_sibling)
		if (paintsAt(tree, child, x, y)) return true;
	return false;
}

}  // namespace

bool nodeClaimsTouch(int node)
{
	const Tree &tree = Tree::instance();
	bool painted = false;
	for (int current = node; current >= 0 && current < tree.nodeCount(); current = tree.node(current).parent) {
		const Node &element = tree.node(current);
		if (listensForPointers(tree, current) || respondsToTouch(element)) return true;
		// An invisible element hides all that is in it, but still reacts.
		if (element.style.display == 1 || element.style.opacity == 0) painted = false;
		else if (paints(element)) painted = true;
	}
	return painted;
}

bool interfacePaintsAt(int x, int y)
{
	const Tree &tree = Tree::instance();
	const int root = tree.mountedRoot();
	return root >= 0 && root < tree.nodeCount() && paintsAt(tree, root, x, y);
}

bool interfaceClaimsTouch(int x, int y)
{
	return nodeClaimsTouch(Tree::instance().hitTestNode(x, y)) || interfacePaintsAt(x, y);
}

}  // namespace gea::ios

extern "C" void gea_ios_note_jsx_listener(int node, const char *type)
{
	// The engine marks a node only for the types that press it. A handler for
	// moves alone wants its touches as much.
	gea_ui_note_delegated_listener(node, type && gea::ios::isPointerEventType(type) ? "click" : type);
}
