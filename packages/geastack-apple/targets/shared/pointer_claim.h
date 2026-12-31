#pragma once

#include <string_view>

namespace gea::apple {

// Which touches and presses the interface of a mounted root takes, and which it
// leaves to a host extension's view underneath: one decision for the UIKit and
// the AppKit host. It takes a point where it paints something, also under a
// clear layer, or where the topmost element or an ancestor of it listens for
// pointers. A box that only lays out its children claims nothing, although a
// DOM hit test finds it, so a full-window root does not take every press.
//
// What an element paints depends on its type here, for both hosts. A host only
// adds what differs in its native views: which styles they draw.
struct ClaimRules {
	// Whether the native view draws the element's box: a background, a border.
	bool (*boxPaints)(int node);
	// Whether it draws the letters of a text; null: always.
	bool (*textPaints)(int node) = nullptr;
	// An element that takes pointers in a way the tree does not say; may be null.
	bool (*listens)(int node) = nullptr;
	// A `wheel` listener counts too: a wheel goes the way of a press.
	bool wheel = false;
	// Whether the native views are drawn moved by `translate` and `scale`. Both
	// hosts draw `rotate`.
	bool movesAndScales = false;
};

// Whether a listener of this type is one for pointers.
bool isPointerEventType(std::string_view type);

// Whether an element is out of reach of pointers: it or an element it is in has
// `pointer-events: none`.
bool ignoresPointers(int node);

// Whether an element (-1: none) or one it is in takes a press by itself,
// painted or not: it listens for pointers, scrolls or shows a pressed look.
bool nodeTakesPresses(int node, const ClaimRules &rules);

// Whether any element paints at a point (canvas pixels), the topmost or one
// below it, where the native views draw it.
bool interfacePaintsAt(int x, int y, const ClaimRules &rules);

// Whether the interface takes a press at a point where a hit test found `node`.
bool interfaceClaims(int node, int x, int y, const ClaimRules &rules);

}  // namespace gea::apple
