#pragma once

namespace gea::ios {

// Whether the mounted interface wants a touch at a point (canvas pixels), or
// leaves it to a host extension's surface underneath. It wants one where it
// paints something, also under a clear layer, or where the topmost element or an
// ancestor of it listens for pointers. A box that only lays out its children
// claims nothing, although a DOM hit test finds it, so a full-window root does
// not take every touch.
bool interfaceClaimsTouch(int x, int y);

// The same, given the element a hit test found there (-1: none).
bool interfaceClaimsTouchOn(int node, int x, int y);

// Whether touches go through an element: it or one it is in has
// `pointer-events: none`.
bool ignoresTouches(int node);

}  // namespace gea::ios
