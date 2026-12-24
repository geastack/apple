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

}  // namespace gea::ios
