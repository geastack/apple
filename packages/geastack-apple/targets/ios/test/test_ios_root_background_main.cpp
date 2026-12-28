#include "ios_root_background.h"
#include "ios_touch_claim.h"

#include "ui/style_values.h"
#include "ui/tree_internal.h"
#include "ui/tree_state.h"

#include <cmath>
#include <cstdint>
#include <cstdio>

extern "C" void gea_ios_note_jsx_listener(int node, const char *type);

// The engine's own is in style.cpp, with the rest of the engine: here clip list
// 1 is `text`.
bool gea::embedded::ui::StyleValues::hasTextBackgroundClip(const ComputedStyle &style)
{
	return rstyle(style).bg_clip == 1;
}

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
		state.nodes[i].layout.width = 100;
		state.nodes[i].layout.height = 200;
	}
	state.nodes[2].type = gea::embedded::ui::NodeType::Text;
	state.nodes[2].style.text_alpha = 255;
	state.nodes[2].layout.width = 50;
	state.nodes[2].layout.height = 20;
}

// Whether a touch that hits a node of that tree is the interface's: on the text,
// or beside it.
bool claims(int node)
{
	return node == 2 ? gea::ios::interfaceClaimsTouchOn(2, 10, 10) : gea::ios::interfaceClaimsTouchOn(node, 80, 80);
}

bool paintsAt(int x, int y) { return gea::ios::interfaceClaimsTouchOn(-1, x, y); }

// The style fields an element seldom has. The engine's rstyleMut is in
// style.cpp, with the rest of the engine: take entries of the pool by hand.
gea::embedded::ui::RareStyle &rareStyleOf(gea::embedded::ui::Node &node)
{
	auto &pool = gea::embedded::ui::rareStylePool();
	pool.emplace_back();
	node.style.rare_style = static_cast<decltype(node.style.rare_style)>(pool.size() - 1);
	return pool[pool.size() - 1];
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

	// The two fade as one picture: once for what is left of them.
	app.opacity = 128;
	color = gea::ios::interfaceBackdrop();
	if (!expect(near(color.alpha, 0.375) && near(color.red, 1.0 / 3), "opacity should fade an element with what is in it once")) return 1;
	app.opacity = 255;
	app.bg_alpha = 255;
	app.opacity = 128;
	color = gea::ios::interfaceBackdrop();
	if (!expect(near(color.alpha, 0.5) && near(color.red, 0.5), "a faded opaque page should not count its background twice")) return 1;
	app.opacity = 255;
	app.bg_alpha = 128;

	// An overlay in a parent smaller than the screen, which cuts nothing off.
	state.nodes[1].layout.height = 20;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.5) && near(gea::ios::interfaceBackdrop().red, 0),
	            "an overlay that hangs out of a small parent should count alone")) return 1;
	app.overflow = 1;
	if (!expect(gea::ios::interfaceBackdrop().alpha == 0, "a parent that clips should cut the overlay")) return 1;
	app.overflow = 0;
	app.border_radius[2] = 4;
	if (!expect(gea::ios::interfaceBackdrop().alpha == 0, "a parent with round corners should cut the overlay")) return 1;
	app.border_radius[2] = 0;
	state.nodes[1].layout.height = 200;

	// The layout moves what is in a scrolled element.
	state.nodes[1].layout.scroll_y = 200;
	overlay.layout.y = -200;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.5), "a page scrolled out of view should not count")) return 1;
	overlay.layout.height = 400;
	if (!expect(near(gea::ios::interfaceBackdrop().alpha, 0.75), "a long page should count while it is scrolled")) return 1;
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

	node.style.bg_alpha = 0;
	node.style.bg_color = 0;
	node.style.bg_fill = 1;
	auto &rare = rareStyleOf(node);
	rare.bg_gradient_from_color = packNative8(200, 0, 0, 255);
	rare.bg_gradient_to_color = packNative8(100, 0, 0, 255);
	auto paint = gea::ios::backgroundPaint(node);
	if (!expect(paint.alpha == 255 && paint.color == packNative8(150, 0, 0, 255), "a gradient should show as the mix of its colours")) return 1;
	gea::framework::graphics::pixel::native_t windowColor = 0;
	state.mountedRoot = 1;
	if (!expect(gea::ios::mountedRootBackgroundColor(&windowColor) && windowColor == paint.color,
	            "the window should have the root's gradient colour")) return 1;
	state.mountedRoot = 0;

	// `background-clip: text` with a transparent text in the element.
	auto &text = state.nodes[2];
	text.style.text_color = grey;
	text.style.text_alpha = 0;
	if (!expect(gea::ios::textPaint(text).alpha == 0, "a transparent text should stay transparent")) return 1;
	rare.bg_clip = 1;
	if (!expect(gea::ios::backgroundPaint(node).alpha == 0, "a background clipped to the text should fill no box")) return 1;
	if (!expect(gea::ios::textPaint(text).alpha == 255 && gea::ios::textPaint(text).color == paint.color,
	            "a transparent text should show the background clipped to it")) return 1;
	text.style.text_alpha = 255;
	if (!expect(gea::ios::textPaint(text).color == grey, "an opaque text should keep its colour")) return 1;
	rare.bg_clip = 0;

	rare.bg_gradient_to_color = black;
	rare.bg_gradient_to_alpha = 0;
	paint = gea::ios::backgroundPaint(node);
	if (!expect(paint.alpha == 128 && paint.color == packNative8(200, 0, 0, 255), "a stop that fades out should not darken a gradient")) return 1;
	if (!expect(claims(1), "a gradient should claim its touches")) return 1;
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
	if (!expect(!claims(-1), "a miss should not claim a touch")) return 1;
	if (!expect(!claims(1), "a box that paints nothing should leave the touch to the surface")) return 1;
	if (!expect(claims(2), "a text should claim its touches")) return 1;

	state.nodes[0].style.has_bg = 1;
	state.nodes[0].style.bg_alpha = 0;
	if (!expect(!claims(1), "a transparent background should not claim a touch")) return 1;
	state.nodes[0].style.bg_alpha = 100;
	if (!expect(claims(1), "a dimming root should claim every touch")) return 1;
	state.nodes[0].style.opacity = 0;
	if (!expect(!claims(2), "an invisible interface should not claim touches")) return 1;

	mountLayoutTree();
	tree.setEventListener(1, "keydown", [](gea::framework::events::PointerEvent &) {});
	if (!expect(!claims(1), "a key listener should not claim touches")) return 1;
	tree.setEventListener(0, "click", [](gea::framework::events::PointerEvent &) {});
	if (!expect(!claims(1), "the body's delegated listeners should not claim touches")) return 1;
	tree.noteDelegatedListener(1, "click");
	if (!expect(claims(1), "a JSX click handler should claim its element's touches")) return 1;

	mountLayoutTree();
	tree.setEventListener(1, "touchstart", [](gea::framework::events::PointerEvent &) {});
	if (!expect(claims(1), "a touch listener should claim its element's touches")) return 1;

	for (const char *type : {"touchmove", "pointermove", "pointercancel"}) {
		mountLayoutTree();
		gea_ios_note_jsx_listener(1, type);
		if (!expect(claims(1), "a JSX handler for moves should claim its element's touches")) return 1;
	}
	mountLayoutTree();
	gea_ios_note_jsx_listener(1, "keydown");
	if (!expect(!claims(1), "a JSX key handler should not claim touches")) return 1;

	// A panel, and over it a clear layer as large as the root.
	mountLayoutTree();
	for (int i = 0; i < 3; i++) state.nodes[i].layout.width = state.nodes[i].layout.height = 100;
	auto &panel = state.nodes[1];
	auto &layer = state.nodes[2];
	layer.type = gea::embedded::ui::NodeType::View;
	layer.parent = 0;
	panel.first_child = -1;
	panel.next_sibling = 2;
	panel.layout.width = 50;
	panel.style.has_bg = 1;
	panel.style.bg_alpha = 255;
	if (!expect(paintsAt(10, 10), "a panel under a clear layer should claim its touches")) return 1;
	if (!expect(!paintsAt(60, 10), "beside the panel the touch should go to the surface")) return 1;
	panel.style.pointer_events = 1;
	if (!expect(!paintsAt(10, 10), "a panel without pointer events should leave the touch")) return 1;
	panel.style.pointer_events = 0;
	panel.style.display = 1;
	if (!expect(!paintsAt(10, 10), "a hidden panel should leave the touch")) return 1;

	// A touch through a clear element that hangs out of a painted one.
	mountLayoutTree();
	state.nodes[1].style.has_bg = 1;
	state.nodes[1].style.bg_alpha = 255;
	state.nodes[1].layout.width = 50;
	state.nodes[2].type = gea::embedded::ui::NodeType::View;
	state.nodes[2].layout.x = 60;
	if (!expect(gea::ios::interfaceClaimsTouchOn(1, 10, 10), "a painted element should claim its touches")) return 1;
	if (!expect(!gea::ios::interfaceClaimsTouchOn(2, 80, 10), "a painted ancestor should not claim a touch beside it")) return 1;

	// A list paints what its box does, and takes touches while it scrolls.
	mountLayoutTree();
	state.nodes[1].type = gea::embedded::ui::NodeType::VirtualList;
	state.nodes[1].layout.scroll_content_height = 100;
	if (!expect(!claims(1), "a clear list whose rows fit should leave the touch")) return 1;
	state.nodes[1].layout.scroll_content_height = 300;
	if (!expect(claims(1), "a list with more rows than fit should claim its touches")) return 1;
	state.nodes[1].layout.scroll_content_height = 0;
	state.nodes[1].style.has_bg = 1;
	state.nodes[1].style.bg_alpha = 255;
	if (!expect(claims(1), "a painted list should claim its touches")) return 1;

	// A text nobody sees, in a box and with a background.
	mountLayoutTree();
	state.nodes[2].style.text_alpha = 0;
	if (!expect(!claims(2), "a transparent text should leave the touch")) return 1;
	state.nodes[2].style.text_alpha = 1;
	if (!expect(claims(2), "a faint text should claim its touches")) return 1;
	state.nodes[2].style.text_alpha = 0;
	state.nodes[2].style.has_bg = 1;
	state.nodes[2].style.bg_alpha = 255;
	if (!expect(claims(2), "a transparent text with a background should claim its touches")) return 1;

	// 100 by 20, turned upright about its middle: x 40 to 60, y 50 to 150.
	mountLayoutTree();
	auto &bar = state.nodes[1];
	bar.first_child = -1;
	bar.style.has_bg = 1;
	bar.style.bg_alpha = 255;
	bar.layout.y = 90;
	bar.layout.height = 20;
	auto &turn = rareStyleOf(bar);
	turn.transform_rotate = 900;
	if (!expect(paintsAt(50, 60) && paintsAt(50, 140), "a turned element should claim touches where it is drawn")) return 1;
	if (!expect(!paintsAt(5, 100) && !paintsAt(95, 100), "a turned element should leave the touches where it was laid out")) return 1;
	// 45 degrees clockwise: its right end is at the bottom.
	turn.transform_rotate = 450;
	if (!expect(paintsAt(80, 130) && !paintsAt(80, 70), "an element should turn clockwise")) return 1;
	// UIKit's views are not moved by these.
	turn.transform_rotate = 0;
	turn.transform_translate_x = 60;
	if (!expect(paintsAt(5, 100), "the touches should follow what UIKit draws")) return 1;

	mountLayoutTree();
	if (!expect(!gea::ios::ignoresTouches(2), "an element should take touches")) return 1;
	state.nodes[1].style.pointer_events = 1;
	if (!expect(gea::ios::ignoresTouches(2) && !gea::ios::ignoresTouches(0), "pointer-events: none should hold for what is in the element")) return 1;

	// A list that can scroll, and one whose content fits.
	mountLayoutTree();
	state.nodes[1].layout.height = 100;
	state.nodes[1].layout.scroll_content_height = 300;
	if (!expect(!claims(1), "a box that does not scroll should leave the touch")) return 1;
	state.nodes[1].style.overflow = state.nodes[1].style.overflow_x = state.nodes[1].style.overflow_y = 2;
	if (!expect(claims(1), "a scrolling box should claim its touches")) return 1;
	state.nodes[1].layout.scroll_content_height = 100;
	if (!expect(!claims(1), "a list whose content fits should leave the touch")) return 1;
	state.nodes[1].style.has_active_bg = 1;
	if (!expect(claims(1), "an element with a pressed background should claim its touches")) return 1;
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
	state.nodes[0].style.bg_alpha = 255;

	color = 0;
	if (!expect(gea::ios::mountedRootBackgroundColor(&color), "mounted root background should be present")) return 1;
	if (!expect(color == 0x1234, "mounted root background should match root node color")) return 1;

	state.nodeCount = 2;
	state.nodes[1].style.has_bg = 1;
	state.nodes[1].style.bg_color = 0x4321;
	state.nodes[1].style.bg_alpha = 255;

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
