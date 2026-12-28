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

void paintOver(BackdropColor &under, const BackdropColor &over)
{
	const double kept = under.alpha * (1 - over.alpha);
	const double total = over.alpha + kept;
	if (total <= 0) return;
	under.red = (over.red * over.alpha + under.red * kept) / total;
	under.green = (over.green * over.alpha + under.green * kept) / total;
	under.blue = (over.blue * over.alpha + under.blue * kept) / total;
	under.alpha = total;
}

BackdropColor colorOf(const BackgroundPaint &paint)
{
	int r, g, b, a;
	pixel::unpackNative8(paint.color, &r, &g, &b, &a);
	return {r / 255.0, g / 255.0, b / 255.0, paint.alpha / 255.0};
}

// Whether the native view of an element cuts what hangs out of it
// (applyViewStyle in renderer/view_reconciler.mm).
bool clips(const Node &node)
{
	if (node.style.overflow == 1 || node.style.overflow == 2) return true;
	for (int corner = 0; corner < 4; ++corner)
		if (node.style.border_radius[corner] > 0) return true;
	return false;
}

// What an element and those in it paint over all of `area`. They fade as one
// picture, as the native view does: `opacity` counts once, for what is left of
// them when they are drawn over each other.
BackdropColor backdropOf(const Tree &tree, int id, const Node &area)
{
	const Node &node = tree.node(id);
	if (node.style.display == 1 || node.style.opacity == 0) return {};
	BackdropColor out;
	if (covers(node, area)) out = colorOf(backgroundPaint(node));
	else if (clips(node)) return {};
	// The layout has a scrolled element's children where they are on the screen.
	for (int child = node.first_child; child >= 0 && child < tree.nodeCount(); child = tree.node(child).next_sibling)
		paintOver(out, backdropOf(tree, child, area));
	out.alpha *= node.style.opacity / 255.0;
	return out;
}

// The background of an element as one colour, wherever it is painted: behind the
// element, or in its text (`background-clip: text`).
BackgroundPaint flatBackground(const Node &node)
{
	const auto &style = node.style;
	if (!style.has_bg) return {};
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
			BackdropColor out = colorOf(flatBackground(*element));
			paintOver(out, colorOf(text));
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
	const Tree &tree = Tree::instance();
	const int root = tree.mountedRoot();
	return root >= 0 && root < tree.nodeCount() ? backdropOf(tree, root, tree.node(root)) : BackdropColor{};
}

}  // namespace gea::ios
