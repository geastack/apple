#include "ios_root_background.h"
#include "ios_touch_claim.h"

#include "ui/tree_internal.h"
#include "ui/tree_state.h"

#include <cmath>
#include <cstdint>
#include <cstdio>

namespace gea::framework::app::generated {
void drainMicrotasks() {}
}

namespace {

void resetTreeState()
{
	auto &state = gea::embedded::ui::treeState();
	for (int i = 0; i < state.nodeCount; i++) state.nodes[i] = gea::embedded::ui::Node{};
	state.nodeCount = 0;
	state.mountedRoot = -1;
	state.mountedWidth = 0;
	state.mountedHeight = 0;
}

bool expect(bool condition, const char *message)
{
	if (condition) return true;
	std::fprintf(stderr, "[test_ios_root_background] %s\n", message);
	return false;
}

// The body a JSX app mounts in, a box in it, and a text in the box.
void mountLayoutTree()
{
	auto &state = gea::embedded::ui::treeState();
	resetTreeState();
	state.nodeCount = 3;
	state.mountedRoot = 0;
	for (int i = 0; i < 3; i++) {
		state.nodes[i].parent = i - 1;
		state.nodes[i].first_child = i < 2 ? i + 1 : -1;
		state.nodes[i].next_sibling = -1;
		state.nodes[i].style.opacity = 255;
	}
	state.nodes[2].type = gea::embedded::ui::NodeType::Text;
}

bool near(double a, double b) { return std::fabs(a - b) < 0.02; }

int testBackdrop()
{
	auto &state = gea::embedded::ui::treeState();
	mountLayoutTree();
	for (int i = 0; i < 3; i++) {
		state.nodes[i].layout.width = 100;
		state.nodes[i].layout.height = 200;
	}
	if (!expect(gea::ios::interfaceBackdrop().alpha == 0, "an interface without a background should have no backdrop")) return 1;

	auto &app = state.nodes[1].style;
	app.has_bg = 1;
	app.bg_color = gea::framework::graphics::pixel::packNative8(255, 255, 255, 255);
	app.bg_alpha = 128;
	auto color = gea::ios::interfaceBackdrop();
	if (!expect(near(color.alpha, 0.5) && near(color.red, 1), "the app's root in the body should give the backdrop")) return 1;
	app.opacity = 128;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.25), "opacity should fade the backdrop")) return 1;
	app.opacity = 255;

	// A half opaque black overlay over it.
	auto &overlay = state.nodes[2];
	overlay.type = gea::embedded::ui::NodeType::View;
	overlay.style.has_bg = 1;
	overlay.style.bg_color = gea::framework::graphics::pixel::packNative8(0, 0, 0, 255);
	overlay.style.bg_alpha = 128;
	color = gea::ios::interfaceBackdrop();
	if (!expect(near(color.alpha, 0.75) && near(color.red, 1.0 / 3), "a full-size overlay should be drawn over the root")) return 1;
	overlay.layout.height = 199;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.5), "a smaller element should not count")) return 1;
	overlay.layout.height = 200;
	state.nodes[1].layout.scroll_y = 200;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.5), "a page scrolled out of view should not count")) return 1;
	return 0;
}

int testBackgroundPaint()
{
	using gea::framework::graphics::pixel::packNative8;
	auto &state = gea::embedded::ui::treeState();
	mountLayoutTree();
	auto &node = state.nodes[1];
	const auto grey = packNative8(51, 51, 51, 255);
	const auto black = packNative8(0, 0, 0, 255);

	node.style.bg_color = grey;
	node.style.bg_alpha = 255;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 0, "an element without a background should paint none")) return 1;
	node.style.has_bg = 1;
	node.style.bg_alpha = 100;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 100 && gea::ios::backgroundPaint(node).color == grey,
	            "a background should keep its colour and alpha")) return 1;

	// Input::pointerDown on an element that has only an `:active` background.
	node.style.bg_alpha = 0;
	node.style.has_active_bg = 1;
	node.style.active_bg_color = grey;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 255, "a pressed background should be opaque")) return 1;
	node.style.bg_color = black;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 0, "a transparent background should not show before a press")) return 1;
	node.style.active_bg_color = black;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 0, "a black pressed colour should not turn a transparent one black")) return 1;

	node.style.has_active_bg = 0;
	node.style.bg_color = 0;
	node.style.bg_fill = 1;
	// rstyleMut lives in style.cpp, with the rest of the engine: take the pool's
	// first entry by hand.
	gea::embedded::ui::rareStylePool().emplace_back();
	node.style.rare_style = 0;
	auto &rare = gea::embedded::ui::rareStylePool()[0];
	rare.bg_gradient_from_color = packNative8(200, 0, 0, 255);
	rare.bg_gradient_to_color = packNative8(100, 0, 0, 255);
	auto paint = gea::ios::backgroundPaint(node);
	if (!expect(paint.alpha == 255 && paint.color == packNative8(150, 0, 0, 255), "a gradient should show as the mix of its colours")) return 1;
	rare.bg_gradient_to_color = black;
	rare.bg_gradient_to_alpha = 0;
	paint = gea::ios::backgroundPaint(node);
	if (!expect(paint.alpha == 128 && paint.color == packNative8(200, 0, 0, 255), "a stop that fades out should not darken a gradient")) return 1;
	if (!expect(gea::ios::nodeClaimsTouch(1), "a gradient should claim its touches")) return 1;
	node.style.bg_alpha = 255;
	node.style.bg_color = grey;
	if (!expect(gea::ios::backgroundPaint(node).color == grey, "a colour under a gradient should show")) return 1;

	node.style.bg_alpha = 0;
	node.style.bg_fill = 0;
	rare.bg_radial_gradient = 1;
	rare.bg_radial_gradient_to_color = grey;
	if (!expect(gea::ios::backgroundPaint(node).color == grey, "a radial gradient should show as its outer colour")) return 1;
	return 0;
}

int testTouchClaims()
{
	auto &tree = gea::embedded::ui::Tree::instance();
	auto &state = gea::embedded::ui::treeState();

	mountLayoutTree();
	if (!expect(!gea::ios::nodeClaimsTouch(-1), "a miss should not claim a touch")) return 1;
	if (!expect(!gea::ios::nodeClaimsTouch(1), "a box that paints nothing should leave the touch to the surface")) return 1;
	if (!expect(gea::ios::nodeClaimsTouch(2), "a text should claim its touches")) return 1;

	state.nodes[0].style.has_bg = 1;
	state.nodes[0].style.bg_alpha = 0;
	if (!expect(!gea::ios::nodeClaimsTouch(1), "a transparent background should not claim a touch")) return 1;
	state.nodes[0].style.bg_alpha = 100;
	if (!expect(gea::ios::nodeClaimsTouch(1), "a dimming root should claim every touch")) return 1;
	state.nodes[0].style.opacity = 0;
	if (!expect(!gea::ios::nodeClaimsTouch(2), "an invisible interface should not claim touches")) return 1;

	mountLayoutTree();
	tree.setEventListener(1, "keydown", [](gea::framework::events::PointerEvent &) {});
	if (!expect(!gea::ios::nodeClaimsTouch(1), "a key listener should not claim touches")) return 1;
	tree.setEventListener(0, "click", [](gea::framework::events::PointerEvent &) {});
	if (!expect(!gea::ios::nodeClaimsTouch(1), "the body's delegated listeners should not claim touches")) return 1;
	tree.noteDelegatedListener(1, "click");
	if (!expect(gea::ios::nodeClaimsTouch(1), "a JSX click handler should claim its element's touches")) return 1;

	mountLayoutTree();
	tree.setEventListener(1, "touchstart", [](gea::framework::events::PointerEvent &) {});
	if (!expect(gea::ios::nodeClaimsTouch(1), "a touch listener should claim its element's touches")) return 1;

	// A list that can scroll, and one whose content fits.
	mountLayoutTree();
	state.nodes[1].layout.height = 100;
	state.nodes[1].layout.scroll_content_height = 300;
	if (!expect(!gea::ios::nodeClaimsTouch(1), "a box that does not scroll should leave the touch")) return 1;
	state.nodes[1].style.overflow = state.nodes[1].style.overflow_x = state.nodes[1].style.overflow_y = 2;
	if (!expect(gea::ios::nodeClaimsTouch(1), "a scrolling box should claim its touches")) return 1;
	state.nodes[1].layout.scroll_content_height = 100;
	if (!expect(!gea::ios::nodeClaimsTouch(1), "a list whose content fits should leave the touch")) return 1;
	state.nodes[1].style.has_active_bg = 1;
	if (!expect(gea::ios::nodeClaimsTouch(1), "an element with a pressed background should claim its touches")) return 1;
	return 0;
}

}  // namespace

int main()
{
	auto &state = gea::embedded::ui::treeState();
	resetTreeState();

	gea::framework::graphics::pixel::native_t color = 0xffff;
	if (!expect(!gea::ios::mountedRootBackgroundColor(&color), "empty tree should not expose a root background")) return 1;

	resetTreeState();
	state.nodeCount = 1;
	state.mountedRoot = 0;
	state.nodes[0].style.has_bg = 1;
	state.nodes[0].style.bg_color = 0x1234;

	color = 0;
	if (!expect(gea::ios::mountedRootBackgroundColor(&color), "mounted root background should be present")) return 1;
	if (!expect(color == 0x1234, "mounted root background should match root node color")) return 1;

	state.nodeCount = 2;
	state.nodes[1].style.has_bg = 1;
	state.nodes[1].style.bg_color = 0x4321;

	color = 0;
	if (!expect(gea::ios::mountedRootBackgroundColor(&color), "mounted root background should remain present with children")) return 1;
	if (!expect(color == 0x1234, "child background should not override app background")) return 1;

	resetTreeState();
	state.nodeCount = 1;
	state.mountedRoot = 0;
	color = 0xabcd;
	if (!expect(!gea::ios::mountedRootBackgroundColor(&color), "root without background should not expose app background")) return 1;

	if (testBackdrop() != 0) return 1;
	if (testBackgroundPaint() != 0) return 1;
	return testTouchClaims();
}
