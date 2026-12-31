#include "pointer_claim.h"

#include "ui/tree_internal.h"
#include "ui/tree_state.h"

#include <cmath>
#include <numbers>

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
	       (node.type == NodeType::VirtualList && node.layout.scroll_content_height > node.layout.height) ||
	       (scrollsOverflowX(node.style) && node.layout.scroll_content_width > node.layout.width) ||
	       (scrollsOverflowY(node.style) && node.layout.scroll_content_height > node.layout.height);
}

// Whether a text shows: its own letters, or those of a text in it, which has a
// colour of its own.
bool textShows(const Tree &tree, int id, const ClaimRules &rules)
{
	if (!rules.textPaints || rules.textPaints(id)) return true;
	for (int child = tree.node(id).first_child; child >= 0 && child < tree.nodeCount(); child = tree.node(child).next_sibling)
		if (tree.node(child).type == NodeType::Text && textShows(tree, child, rules)) return true;
	return false;
}

bool paints(const Tree &tree, int id, const ClaimRules &rules)
{
	switch (tree.node(id).type) {
	case NodeType::View:
	case NodeType::VirtualList:
	case NodeType::Audio:
		return rules.boxPaints(id);
	case NodeType::Text:
		return rules.boxPaints(id) || textShows(tree, id, rules);
	default:
		// A picture or a control. What it draws is not looked into.
		return true;
	}
}

// Takes a point on the screen to where it is in an element's layout, before the
// element's transform. That transform moves all that is in the element too.
// False when the element is scaled to nothing.
bool undoTransform(const Node &node, double &x, double &y, const ClaimRules &rules)
{
	const auto &rare = rstyle(node.style);
	const double w = node.layout.width, h = node.layout.height;
	double moveX = 0, moveY = 0, scaleX = 1, scaleY = 1;
	if (rules.movesAndScales) {
		moveX = composedTranslateX(rare) + composedTranslateXPercent(rare) / 1000.0 * w;
		moveY = composedTranslateY(rare) + composedTranslateYPercent(rare) / 1000.0 * h;
		scaleX = rare.transform_scale_x / 1000.0 * (rare.scale_x / 1000.0);
		scaleY = rare.transform_scale_y / 1000.0 * (rare.scale_y / 1000.0);
	}
	const int tenths = rare.transform_rotate % 3600;
	if (tenths == 0 && moveX == 0 && moveY == 0 && scaleX == 1 && scaleY == 1) return true;
	if (scaleX == 0 || scaleY == 0) return false;
	const double pivotX = node.layout.x + rare.transform_origin_x / 1000.0 * w;
	const double pivotY = node.layout.y + rare.transform_origin_y / 1000.0 * h;
	const double dx = x - pivotX - moveX, dy = y - pivotY - moveY;
	const double angle = tenths / 1800.0 * std::numbers::pi;
	const double cosine = std::cos(angle), sine = std::sin(angle);
	x = pivotX + (cosine * dx + sine * dy) / scaleX;
	y = pivotY + (cosine * dy - sine * dx) / scaleY;
	return true;
}

// Whether an element at the point paints there, the topmost or one below it. A
// box that scrolls is a view of its own that takes its presses.
bool paintsAt(const Tree &tree, int id, double x, double y, const ClaimRules &rules)
{
	const Node &node = tree.node(id);
	const auto &style = node.style;
	// A `<window>` is not in this one.
	if (isStructuralNodeType(node.type) || isDetachedRoot(node)) return false;
	if (style.display == 1 || style.opacity == 0 || style.pointer_events == 1) return false;
	if (!undoTransform(node, x, y, rules)) return false;
	const bool inside = x >= node.layout.x && x < node.layout.x + node.layout.width &&
	                    y >= node.layout.y && y < node.layout.y + node.layout.height;
	if (inside && style.visibility == 0 && paints(tree, id, rules)) return true;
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

bool ignoresPointers(int node)
{
	const Tree &tree = Tree::instance();
	for (; node >= 0 && node < tree.nodeCount(); node = tree.node(node).parent)
		if (tree.node(node).style.pointer_events == 1) return true;
	return false;
}

bool nodeTakesPresses(int node, const ClaimRules &rules)
{
	const Tree &tree = Tree::instance();
	for (; node >= 0 && node < tree.nodeCount(); node = tree.node(node).parent)
		if (listensForPointers(tree, node, rules) || respondsToPress(tree.node(node))) return true;
	return false;
}

bool interfacePaintsAt(int x, int y, const ClaimRules &rules)
{
	const Tree &tree = Tree::instance();
	const int root = tree.mountedRoot();
	// The middle of the pixel, so that a turned edge is not decided by a corner.
	return root >= 0 && root < tree.nodeCount() && paintsAt(tree, root, x + 0.5, y + 0.5, rules);
}

bool interfaceClaims(int node, int x, int y, const ClaimRules &rules)
{
	return nodeTakesPresses(node, rules) || interfacePaintsAt(x, y, rules);
}

}  // namespace gea::apple
