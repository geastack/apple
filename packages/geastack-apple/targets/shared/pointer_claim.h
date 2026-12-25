#pragma once

#include <string_view>

namespace gea::apple {

// Which touches and presses the interface of a mounted root takes, and which it
// leaves to a host extension's view underneath: one decision for the UIKit and
// the AppKit host. It takes a point where it paints something, also under a
// clear layer, or where the topmost element or an ancestor of it listens for
// pointers. A box that only lays out its children claims nothing, although a
// DOM hit test finds it, so a full-window root does not take every press.
struct ClaimRules {
	// Whether the host's native view for this node draws something.
	bool (*paints)(int node);
	// An element that takes pointers in a way the tree does not say; may be null.
	bool (*listens)(int node) = nullptr;
	// A `wheel` listener counts too: a wheel goes the way of a press.
	bool wheel = false;
};

// Whether a listener of this type is one for pointers.
bool isPointerEventType(std::string_view type);

// For the element a hit test found (-1: none).
bool nodeClaimsPointer(int node, const ClaimRules &rules);

// Whether any element paints at a point (canvas pixels), the topmost or one
// below it.
bool interfacePaintsAt(int x, int y, const ClaimRules &rules);

}  // namespace gea::apple
