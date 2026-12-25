#include "ios_root_background.h"

#include "ui/style_values.h"
#include "ui/tree_internal.h"

#include <cmath>
#include <initializer_list>

namespace gea::ios {
namespace {

namespace pixel = gea::framework::graphics::pixel;
using gea::embedded::ui::Node;
using gea::embedded::ui::StyleValues;
using gea::embedded::ui::Tree;

// The element a touch holds down that shows an `:active` background, or -1.
int gPressedNode = -1;

bool showsPressedBackground(const Node &node)
{
	const Tree &tree = Tree::instance();
	return gPressedNode >= 0 && gPressedNode < tree.nodeCount() && &tree.node(gPressedNode) == &node &&
	       node.style.has_active_bg && node.style.bg_color == node.style.active_bg_color;
}

// The even mix of a gradient's stops, weighted by their alpha as CSS blends
// them: a stop that fades to `transparent` does not darken the others.
BackgroundPaint averageOf(std::initializer_list<BackgroundPaint> stops)
{
	double red = 0, green = 0, blue = 0, alpha = 0;
	for (const BackgroundPaint &stop : stops) {
		int r, g, b, a;
		pixel::unpackNative8(stop.color, &r, &g, &b, &a);
		red += r * stop.alpha;
		green += g * stop.alpha;
		blue += b * stop.alpha;
		alpha += stop.alpha;
	}
	if (alpha <= 0) return {};
	const auto channel = [alpha](double sum) { return static_cast<int>(std::lround(sum / alpha)); };
	return {pixel::packNative8(channel(red), channel(green), channel(blue), 255),
	        static_cast<std::uint8_t>(std::lround(alpha / static_cast<double>(stops.size())))};
}

bool covers(const Node &node, const Node &area)
{
	return node.layout.x <= area.layout.x && node.layout.y <= area.layout.y &&
	       node.layout.x + node.layout.width >= area.layout.x + area.layout.width &&
	       node.layout.y + node.layout.height >= area.layout.y + area.layout.height;
}

void paintOver(BackdropColor &under, gea::framework::graphics::pixel::native_t color, double alpha)
{
	int r, g, b, a;
	gea::framework::graphics::pixel::unpackNative8(color, &r, &g, &b, &a);
	const double kept = under.alpha * (1 - alpha);
	const double total = alpha + kept;
	if (total <= 0) return;
	under.red = (r / 255.0 * alpha + under.red * kept) / total;
	under.green = (g / 255.0 * alpha + under.green * kept) / total;
	under.blue = (b / 255.0 * alpha + under.blue * kept) / total;
	under.alpha = total;
}

void collectBackdrop(BackdropColor &out, const Tree &tree, int id, const Node &area, double opacity)
{
	const Node &node = tree.node(id);
	if (node.style.display == 1 || !covers(node, area)) return;
	opacity *= node.style.opacity / 255.0;
	if (opacity <= 0) return;
	const BackgroundPaint paint = backgroundPaint(node);
	if (paint.alpha > 0) paintOver(out, paint.color, opacity * paint.alpha / 255.0);
	// Layout boxes stay where they are when their parent scrolls, so in a
	// scrolled element they no longer say what covers the area.
	if (node.layout.scroll_x != 0 || node.layout.scroll_y != 0) return;
	for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling)
		collectBackdrop(out, tree, child, area, opacity);
}

// The background of an element as one colour, wherever it is painted: behind the
// element, or in its text (`background-clip: text`).
BackgroundPaint flatBackground(const Node &node)
{
	const auto &style = node.style;
	if (!style.has_bg) return {};
	// The engine swaps only the colour of a pressed element, not its alpha, and
	// keeps no alpha for the `:active` colour: it is drawn opaque.
	if (showsPressedBackground(node)) return {style.bg_color, 255};
	if (style.bg_alpha > 0) return {style.bg_color, style.bg_alpha};
	// The native views draw no gradients. One flat colour stands in for a
	// gradient that is all the background there is: text on it stays readable.
	const auto &rare = gea::embedded::ui::rstyle(style);
	if (style.bg_fill != 0) {
		const BackgroundPaint from{rare.bg_gradient_from_color, rare.bg_gradient_from_alpha};
		const BackgroundPaint to{rare.bg_gradient_to_color, rare.bg_gradient_to_alpha};
		if (!rare.bg_gradient_has_mid) return averageOf({from, to});
		return averageOf({from, {rare.bg_gradient_mid_color, rare.bg_gradient_mid_alpha}, to});
	}
	// Outside its circle a radial gradient is all its last colour.
	if (rare.bg_radial_gradient) return {rare.bg_radial_gradient_to_color, rare.bg_radial_gradient_to_alpha};
	return {};
}

}  // namespace

void notePress(int hitNode)
{
	using namespace gea::embedded::ui;
	const Tree &tree = Tree::instance();
	gPressedNode = -1;
	// The element Input::pointerDown highlights.
	for (int id = hitNode; id >= 0 && id < tree.nodeCount(); id = tree.node(id).parent) {
		const Node &node = tree.node(id);
		if (!node.style.has_active_bg && !(node.style.has_bg && isNativeButtonNodeType(node.type))) continue;
		// It leaves one with a transparent background as it is.
		if (!node.style.has_bg || node.style.bg_alpha > 0) gPressedNode = id;
		return;
	}
}

void noteRelease() { gPressedNode = -1; }

BackgroundPaint backgroundPaint(const Node &node)
{
	if (!node.style.has_bg || StyleValues::hasTextBackgroundClip(node.style)) return {};
	return flatBackground(node);
}

BackgroundPaint textPaint(const Node &node)
{
	using namespace gea::embedded::ui;
	const BackgroundPaint text{node.style.text_color, node.style.text_alpha};
	if (text.alpha == 255) return text;
	const Tree &tree = Tree::instance();
	for (const Node *element = &node;;) {
		if (StyleValues::hasTextBackgroundClip(element->style)) {
			const BackgroundPaint behind = flatBackground(*element);
			BackdropColor out;
			paintOver(out, behind.color, behind.alpha / 255.0);
			paintOver(out, text.color, text.alpha / 255.0);
			const auto channel = [](double value) { return static_cast<int>(std::lround(value * 255)); };
			return {pixel::packNative8(channel(out.red), channel(out.green), channel(out.blue), 255),
			        static_cast<std::uint8_t>(channel(out.alpha))};
		}
		if (isOutOfFlowPosition(element->style.position) || element->parent < 0 || element->parent >= tree.nodeCount())
			return text;
		element = &tree.node(element->parent);
	}
}

bool mountedRootBackgroundColor(gea::framework::graphics::pixel::native_t *outColor)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	const int root = tree.mountedRoot();
	if (root < 0 || root >= tree.nodeCount()) return false;

	const BackgroundPaint paint = backgroundPaint(tree.node(root));
	if (paint.alpha == 0) return false;

	if (outColor) *outColor = paint.color;
	return true;
}

BackdropColor interfaceBackdrop()
{
	BackdropColor out;
	const Tree &tree = Tree::instance();
	const int root = tree.mountedRoot();
	if (root >= 0 && root < tree.nodeCount()) collectBackdrop(out, tree, root, tree.node(root), 1);
	return out;
}

}  // namespace gea::ios
