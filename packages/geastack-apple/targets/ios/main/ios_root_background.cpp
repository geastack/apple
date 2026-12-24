#include "ios_root_background.h"

#include "ui/tree_internal.h"

#include <cmath>
#include <initializer_list>

namespace gea::ios {
namespace {

namespace pixel = gea::framework::graphics::pixel;
using gea::embedded::ui::Node;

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

}  // namespace

BackgroundPaint backgroundPaint(const Node &node)
{
	const auto &style = node.style;
	if (!style.has_bg) return {};
	if (style.bg_alpha > 0) return {style.bg_color, style.bg_alpha};
	// Pressing an element that has only an `:active` background sets the colour
	// but not its alpha (Input::pointerDown). An authored `transparent` is stored
	// as black with alpha 0, so a black one cannot be told apart and stays clear.
	if (style.has_active_bg && style.bg_color == style.active_bg_color &&
	    style.bg_color != pixel::packNative8(0, 0, 0, 255)) return {style.bg_color, 255};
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

bool mountedRootBackgroundColor(gea::framework::graphics::pixel::native_t *outColor)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	const int root = tree.mountedRoot();
	if (root < 0 || root >= tree.nodeCount()) return false;

	const auto &style = tree.node(root).style;
	if (!style.has_bg) return false;

	if (outColor) *outColor = style.bg_color;
	return true;
}

}  // namespace gea::ios
