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

// The colour of an element's text. In an element with `background-clip: text`
// that is the text's own colour over the background, which the element's view
// does not draw then.
BackgroundPaint textPaint(const gea::embedded::ui::Node &node);

// The host's touches, so that backgroundPaint() knows an `:active` background
// from a transparent one: the engine stores no alpha for either. Call notePress
// with the element under the touch before the engine gets the touch, and
// noteRelease when it ends.
void notePress(int hitNode);
void noteRelease();

// The colour behind the whole app, opaque; false when the root paints none.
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
