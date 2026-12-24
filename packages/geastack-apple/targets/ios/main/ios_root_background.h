#pragma once

#include "pixel.h"

#include <cstdint>

namespace gea::embedded::ui {
struct Node;
}

namespace gea::ios {

// The one colour a native view draws behind an element; alpha 0 = nothing.
struct BackgroundPaint {
	gea::framework::graphics::pixel::native_t color = 0;
	std::uint8_t alpha = 0;
};

BackgroundPaint backgroundPaint(const gea::embedded::ui::Node &node);

bool mountedRootBackgroundColor(gea::framework::graphics::pixel::native_t *outColor);

// 0 to 1, not premultiplied.
struct BackdropColor {
	double red = 0, green = 0, blue = 0, alpha = 0;
};

// What the interface paints over all of its area: the backgrounds of the
// elements that cover the mounted root, one over the other. That is the app's
// own root element, inside the body a JSX app mounts in, and a full-size
// overlay in it, such as a pause menu that dims the picture.
BackdropColor interfaceBackdrop();

}  // namespace gea::ios
