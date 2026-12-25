#include "ios_touch_claim.h"

#include "../../shared/pointer_claim.h"
#include "ios_root_background.h"

#include "ui/tree_internal.h"

extern "C" void gea_ui_note_delegated_listener(int node, const char *type);

namespace gea::ios {
namespace {

using namespace gea::embedded::ui;

// What the native views draw for a node (renderer/view_reconciler.mm).
bool paints(int id)
{
	const Node &node = Tree::instance().node(id);
	if (node.type != NodeType::View) return true;
	return backgroundPaint(node).alpha > 0 ||
	       (uniformBorderWidth(node.style) > 0 && node.style.border_alpha > 0);
}

constexpr gea::apple::ClaimRules kRules{paints};

}  // namespace

bool nodeClaimsTouch(int node) { return gea::apple::nodeClaimsPointer(node, kRules); }

bool interfacePaintsAt(int x, int y) { return gea::apple::interfacePaintsAt(x, y, kRules); }

bool interfaceClaimsTouch(int x, int y)
{
	return nodeClaimsTouch(Tree::instance().hitTestNode(x, y)) || interfacePaintsAt(x, y);
}

}  // namespace gea::ios

extern "C" void gea_ios_note_jsx_listener(int node, const char *type)
{
	// The engine marks a node only for the types that press it. A handler for
	// moves alone wants its touches as much.
	gea_ui_note_delegated_listener(node, type && gea::apple::isPointerEventType(type) ? "click" : type);
}
