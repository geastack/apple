#pragma once

namespace gea::ios {

// Whether the mounted interface wants a touch at a point (canvas pixels), or
// leaves it to a host extension's surface underneath. It wants one where it
// paints something or listens for pointers: the element there, or an ancestor
// of it. A box that only lays out its children claims nothing, although a DOM
// hit test finds it, so a full-window root does not take every touch.
bool interfaceClaimsTouch(int x, int y);

// The same question for the element a hit test found (-1: none).
bool nodeClaimsTouch(int node);

}  // namespace gea::ios
