#include "pointer_claim.h"

#include "ui/tree_internal.h"
#include "ui/tree_state.h"

namespace gea::apple {
namespace {

using namespace gea::embedded::ui;

bool listensForPointers(const Tree &tree, int node, const ClaimRules &rules)
{
	if (tree.pressId(node) >= 0 || (rules.listens && rules.listens(node))) return true;
	const NodeRareData *rare = rareDataFor(node);
	if (!rare) return false;
	if (rare->delegatedPointerListener) return true;
	// The mounted root is the document's body. Every JSX handler is delegated to
	// a listener there (and noted on its own node, above), so those listeners say
	// nothing about where the interface is, like the document's.
	if (node == tree.mountedRoot()) return false;
	// Not any listener: a box that only handles keys must not take the presses.
	for (const auto &entry : rare->listeners.entries)
		if (isPointerEventType(entry.subscribedType) || (rules.wheel && entry.subscribedType == std::string_view("wheel"))) return true;
	return false;
}

// An element that reacts to a press without a listener: it scrolls, or shows an
// `:active` background.
bool respondsToPress(const Node &node)
{
	return node.style.has_active_bg ||
	       (scrollsOverflowX(node.style) && node.layout.scroll_content_width > node.layout.width) ||
	       (scrollsOverflowY(node.style) && node.layout.scroll_content_height > node.layout.height);
}

// Whether an element at the point paints there, the topmost or one below it.
// The layout box is where the native view is. A box that scrolls is a view of
// its own that takes its presses.
bool paintsAt(const Tree &tree, int id, int x, int y, const ClaimRules &rules)
{
	const Node &node = tree.node(id);
	const auto &style = node.style;
	// A `<window>` is not in this one.
	if (isStructuralNodeType(node.type) || isDetachedRoot(node)) return false;
	if (style.display == 1 || style.opacity == 0 || style.pointer_events == 1) return false;
	const bool inside = x >= node.layout.x && x < node.layout.x + node.layout.width &&
	                    y >= node.layout.y && y < node.layout.y + node.layout.height;
	if (inside && style.visibility == 0 && rules.paints(id)) return true;
	if (!inside && style.overflow) return false;
	for (int child = node.first_child; child >= 0 && child < tree.nodeCount(); child = tree.node(child).next_sibling)
		if (paintsAt(tree, child, x, y, rules)) return true;
	return false;
}

}  // namespace

bool isPointerEventType(std::string_view type)
{
	for (std::string_view prefix : {"click", "dblclick", "press", "pointer", "mouse", "touch", "contextmenu"})
		if (type.substr(0, prefix.size()) == prefix) return true;
	return false;
}

bool nodeClaimsPointer(int node, const ClaimRules &rules)
{
	const Tree &tree = Tree::instance();
	bool painted = false;
	for (int current = node; current >= 0 && current < tree.nodeCount(); current = tree.node(current).parent) {
		const Node &element = tree.node(current);
		if (listensForPointers(tree, current, rules) || respondsToPress(element)) return true;
		// An invisible element hides all that is in it, but still reacts.
		if (element.style.display == 1 || element.style.opacity == 0) painted = false;
		else if (rules.paints(current)) painted = true;
	}
	return painted;
}

bool interfacePaintsAt(int x, int y, const ClaimRules &rules)
{
	const Tree &tree = Tree::instance();
	const int root = tree.mountedRoot();
	return root >= 0 && root < tree.nodeCount() && paintsAt(tree, root, x, y, rules);
}

}  // namespace gea::apple
