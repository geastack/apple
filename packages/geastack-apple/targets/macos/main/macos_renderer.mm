#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
// CIGaussianBlur for `filter: blur()`. QuartzCore re-exports CoreImage, but the
// umbrella header only pulls it in when modules are off — import it directly.
#import <CoreImage/CoreImage.h>

#include "macos_extension_views.h"
#include "macos_renderer.h"
#include "ui/selector.h"
#include "ui/control_commit.h"
#include "ui/input_retirement.h"
#include <exception>
#include <stdexcept>
#include "macos_control_admission.h"
#include "canvas_view.h"
#include "color_convert.h"
#include "font_registry.h"
#include "image_bridge.h"
#include "press_bridge.h"
#include "pointer_modifiers.h"

#include "ui/tree_internal.h"
#include "ui/internal.h"
#include "ui/node_model.h"
#include "ui/style_values.h"
#include "ui/css_atom.h"
#import <ImageIO/ImageIO.h>
#include "ui/svg_element.h"
#if GEA_UI_SVG
#include "ui/svg_geometry.h"
#endif

#include "events.h"

#import <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <charconv>
#include <limits>
#include <string>
#include <cstring>
#include <cstdlib>
#include <vector>
#include <unordered_map>

// Native views retain the allocation they were bound to. A queued callback
// must not authenticate a reused integer id by looking up its NEW owner.
@interface GeaNativeBinding : NSObject {
@public
 int nodeId;
 gea::framework::identity::Owner owner;
 BOOL active;
}
- (instancetype)initWithNode:(int)node;
@end
@implementation GeaNativeBinding
- (instancetype)initWithNode:(int)node {
 if((self=[super init])){nodeId=node;owner=gea::framework::identity::node(node);active=YES;}
 return self;
}
@end
static bool geaViewBindingCurrent(NSView *view,int node) {
 GeaNativeBinding *binding=objc_getAssociatedObject(view,"gea.node_binding");
 return binding && binding->active && binding->nodeId==node && gea::framework::identity::current(node,binding->owner);
}

static bool geaControlAdmitted(NSView *view,int node) {
 GeaNativeBinding *binding=objc_getAssociatedObject(view,"gea.node_binding");
 return binding && binding->active && binding->nodeId==node && gea::macos::controlAdmitted(node,binding->owner);
}

// Native responder leases retain the allocation captured at the actual focus
// transition. The view is weak: retaining focus never extends a native view.
struct GeaFocusLease { __weak NSView* view=nil; gea::embedded::ui::NodeHandle node; };
static GeaFocusLease geaFocused;
static gea::embedded::ui::NodeHandle geaPendingFocus;
// A focus asked for before the node has an AppKit view (focus() or autoFocus
// in the frame an input mounts): applied by the sync that creates the view.
static gea::embedded::ui::NodeHandle geaDeferredFocus;
static bool geaOwnsResponder(NSView*view){if(!view||!view.window)return false;NSResponder*first=view.window.firstResponder;if(first==view)return true;return [view isKindOfClass:NSTextField.class]&&[(NSTextField*)view currentEditor]&&first==[(NSTextField*)view currentEditor];}
static void geaClearFocusedView(NSView*view,bool descendants=false){
 NSView*focused=geaFocused.view;if(!focused||!(focused==view||(descendants&&[focused isDescendantOf:view])))return;
 auto old=geaFocused.node;geaFocused.view=nil;geaFocused.node={};
 auto&t=gea::embedded::ui::Tree::instance();if(old.valid()&&t.activeInputId()==old.id())t.setActiveInput(-1);
}
static void geaNativeFocusBegan(NSView*view,int node,bool acceptedTransition=false){
 if(!view.window||(!acceptedTransition&&!geaOwnsResponder(view))||!geaControlAdmitted(view,node))return;
 gea::embedded::ui::NodeHandle owner(node);if(!owner.isConnected())return;
 geaFocused.view=view;geaFocused.node=owner;gea::embedded::ui::Tree::instance().setActiveInput(node);
}
static void geaNativeFocusEnded(NSView*view){geaClearFocusedView(view);}
static void geaRetireNativeView(NSView *view) {
 GeaNativeBinding *binding=objc_getAssociatedObject(view,"gea.node_binding");
 // A generic logical node can focus the root responder, which is an ancestor
 // rather than a descendant of its materialized view. Retire its exact subtree
 // allocation as well; ordinary responder-end callbacks stay exact-view only.
 if(binding&&binding->active&&gea::framework::identity::current(binding->nodeId,binding->owner)&&geaFocused.node.valid()&&gea::embedded::ui::Tree::instance().containsNode(binding->nodeId,geaFocused.node.id())){
  NSView*focused=geaFocused.view;geaClearFocusedView(focused);
 }else geaClearFocusedView(view,true);
 if(binding)binding->active=NO;
 PressBridge *bridge=objc_getAssociatedObject(view,"gea.press_bridge");
 if(bridge)bridge.nodeId=-1;
}

// NSTextField defaults to consuming mouse events even when bezeled / editable /
// selectable are all NO. Keep labels in hit testing so the press bridge can
// preserve their node identity and bubble through their logical ancestors.
// Forward mouse handling instead of entering NSTextField's tracking loop;
// excluding the label from hit testing loses handlers attached to text nodes.
// Editable controls use GeaInputField and retain normal AppKit text editing.
// NSTextFieldCell reserves a couple of pixels on each edge for the focus
// ring even when bezeled/bordered are NO — so a field sized for the
// measured text width clips a few pixels off the right glyph ("JUMP" →
// "JUM"). This subclass overrides drawingRectForBounds: to use the field's
// full bounds, with no implicit padding, so the text fits the same space
// our host measurement reported.
@interface GeaTextCell : NSTextFieldCell
@property(nonatomic, assign) NSEdgeInsets contentInsets;
@property(nonatomic, assign) BOOL verticallyCenters;
// CSS half-leading under a fixed line height. AppKit puts a line box's extra
// height above the glyphs; CSS splits it above and below. The text is drawn
// this much higher so each line sits centred in its box. (A baseline-offset
// attribute would centre it too, but AppKit takes the offset out of the fixed
// line height, so wrapped lines came out short and the box drew a gap.)
@property(nonatomic, assign) CGFloat baselineRaise;
@end
@implementation GeaTextCell
- (NSRect)drawingRectForBounds:(NSRect)bounds { return bounds; }
- (NSRect)titleRectForBounds:(NSRect)bounds { return bounds; }
- (NSRect)contentRectForBounds:(NSRect)bounds inView:(NSView *)view
{
	const NSEdgeInsets inset = self.contentInsets;
	bounds.origin.x += inset.left;
	bounds.origin.y += view.isFlipped ? inset.top : inset.bottom;
	bounds.size.width = std::max<CGFloat>(0, bounds.size.width - inset.left - inset.right);
	bounds.size.height = std::max<CGFloat>(0, bounds.size.height - inset.top - inset.bottom);
	if (self.baselineRaise > 0) {
		if (view.isFlipped) bounds.origin.y -= self.baselineRaise;
		bounds.size.height += self.baselineRaise;
	}
	return bounds;
}
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view
{
	// NSString drawing respects paragraph alignment without NSTextFieldCell's
	// extra centered-text margins. The engine owns the CSS border/content boxes.
	NSRect content = [self contentRectForBounds:frame inView:view];
 if (self.verticallyCenters) {
   const NSRect measured = [self.attributedStringValue boundingRectWithSize:NSMakeSize(content.size.width, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];
   content.origin.y += std::max<CGFloat>(0, (content.size.height - measured.size.height) / 2);
 }
 // `text-overflow: ellipsis` (applyTextProps sets truncatesLastVisibleLine):
 // the truncating-tail paragraph only cuts with "…" when drawing asks for it.
 NSStringDrawingOptions options = NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
 if (self.truncatesLastVisibleLine) options |= NSStringDrawingTruncatesLastVisibleLine;
 [self.attributedStringValue drawWithRect:content options:options];
}
@end

@interface GeaLabelTextField : NSTextField
// What applyTextProps last built this field from (0 = nothing yet), and the
// width it fitted an ellipsized line to (-1 = none): a sync that finds the
// same inputs leaves the field alone, so its layer is not redrawn and its text
// not shaped again -- a live resize moves every word on every step.
@property(nonatomic) uint64_t geaTextKey;
@property(nonatomic) CGFloat geaFittedWidth;
@end
@implementation GeaLabelTextField
+ (Class)cellClass { return [GeaTextCell class]; }
- (void)mouseDown:(NSEvent *)event { [self.nextResponder mouseDown:event]; }
- (void)mouseDragged:(NSEvent *)event { [self.nextResponder mouseDragged:event]; }
- (void)mouseUp:(NSEvent *)event { [self.nextResponder mouseUp:event]; }
@end

@interface GeaInputCell : NSTextFieldCell
@property(nonatomic, assign) NSEdgeInsets contentInsets;
@end
@implementation GeaInputCell
- (NSRect)drawingRectForBounds:(NSRect)bounds
{
	const NSEdgeInsets inset = self.contentInsets;
	bounds.origin.x += inset.left;
	bounds.origin.y += self.controlView.isFlipped ? inset.top : inset.bottom;
	bounds.size.width = std::max<CGFloat>(0, bounds.size.width - inset.left - inset.right);
	bounds.size.height = std::max<CGFloat>(0, bounds.size.height - inset.top - inset.bottom);
	return bounds;
}
- (NSRect)titleRectForBounds:(NSRect)bounds { return [self drawingRectForBounds:bounds]; }
- (void)editWithFrame:(NSRect)frame inView:(NSView *)view editor:(NSText *)editor delegate:(id)delegate event:(NSEvent *)event
{
	[super editWithFrame:[self drawingRectForBounds:frame] inView:view editor:editor delegate:delegate event:event];
}
- (void)selectWithFrame:(NSRect)frame inView:(NSView *)view editor:(NSText *)editor delegate:(id)delegate start:(NSInteger)start length:(NSInteger)length
{
	[super selectWithFrame:[self drawingRectForBounds:frame] inView:view editor:editor delegate:delegate start:start length:length];
}
@end

// Editable text field used to materialize `<input>` JSX elements. Holds the
// owning node id and forwards `controlTextDidChange:` to the framework as an
// `input` PointerEvent; the framework's per-node listener registry then routes
// it to whatever `onInput={...}` handler the app installed. We also override
// the field-editor's keyDown: path via NSTextViewDelegate's
// `textView:doCommandBySelector:` so Enter / arrows / etc. dispatch as
// `keydown` events with the corresponding `keyCode` value JS apps expect
// (matching the browser keyCode table for the few keys the framework cares
// about — Enter, Backspace, arrows, Escape, Tab).
@interface GeaInputField : NSTextField <NSTextFieldDelegate> { gea::embedded::ui::ControlCommit _geaCommit; BOOL _geaEditing; }
@property(nonatomic, assign) int nodeId;
@end

@implementation GeaInputField
+ (Class)cellClass { return [GeaInputCell class]; }

- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect])) {
		_nodeId = -1;
		self.delegate = self;
	}
	return self;
}

static inline const char *geaKeyNameForKeyCode(int keyCode); // macos_key_event.h, included below
static int geaKeyCodeForCommand(SEL sel)
{
	// Map AppKit's responder selectors (the field editor calls these on its
	// delegate when the user presses control keys) to the keyCode values JS
	// apps read from `event.keyCode`. Only the keys real apps actually
	// branch on; everything else falls through with 0 (no keydown fired).
	if (sel == @selector(insertNewline:)) return 13;          // Enter
	if (sel == @selector(insertLineBreak:)) return 13;        // Shift+Enter
	if (sel == @selector(insertTab:)) return 9;               // Tab
	if (sel == @selector(insertBacktab:)) return 9;
	if (sel == @selector(cancelOperation:)) return 27;        // Esc
	if (sel == @selector(deleteBackward:)) return 8;          // Backspace
	if (sel == @selector(deleteForward:)) return 46;          // Delete
	if (sel == @selector(moveLeft:)) return 37;
	if (sel == @selector(moveUp:)) return 38;
	if (sel == @selector(moveRight:)) return 39;
	if (sel == @selector(moveDown:)) return 40;
	return 0;
}

- (void)dispatchEventOfType:(gea::framework::events::PointerEventType)type withKeyCode:(int)keyCode
{
	using gea::framework::events::PointerEvent;
	if (_nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(self,_nodeId)) return;
	PointerEvent event;
	event.type = type;
	event.targetId = _nodeId;
	event.keyCode = keyCode;
	event.key = geaKeyNameForKeyCode(keyCode);
	tree.dispatchEvent(event);
}

- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,_nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,_nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)controlTextDidBeginEditing:(NSNotification *)note { (void)note;if(!geaControlAdmitted(self,_nodeId))return;geaNativeFocusBegan(self,_nodeId);_geaCommit.begin(_nodeId);_geaEditing=YES; }
- (void)controlTextDidEndEditing:(NSNotification *)note { (void)note;geaNativeFocusEnded(self);if(!_geaEditing)return;_geaEditing=NO;if(!geaControlAdmitted(self,_nodeId))return;auto commit=_geaCommit;commit.commit(); }
- (void)controlTextDidChange:(NSNotification *)note
{
	(void)note;
	if (_nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(self,_nodeId)) return;
	if(!_geaEditing){_geaCommit.begin(_nodeId);_geaEditing=YES;}
	const std::string newValue = std::string([self.stringValue UTF8String] ?: "");
	// Mirror the current text into the node's `value` attribute. The
	// framework's DOM-shim reads `event.currentTarget.value` by falling
	// through to `getAttribute("value")`, so the user's onInput handler sees
	// the latest text without us needing a dedicated event-payload slot.
	tree.setAttribute(_nodeId, "value", newValue.c_str());
	_geaCommit.edited(_nodeId);
	[self dispatchEventOfType:gea::framework::events::PointerEventType::Input withKeyCode:0];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector
{
	(void)control;
	(void)textView;
	const int keyCode = geaKeyCodeForCommand(commandSelector);
	if (keyCode != 0) {
		[self dispatchEventOfType:gea::framework::events::PointerEventType::KeyDown withKeyCode:keyCode];
		// Returning NO lets the field editor still process the command
		// (Enter still commits, arrows still move the caret). Apps that
		// want to override should call preventDefault on the event — not
		// yet wired through.
	}
	return NO;
}

@end

// Multi-line text editor. Materialized by `<textarea>` in JSX. The framework
// only knows about `<input>` (single-line NSTextField); textarea adds proper
// NSTextView semantics — Enter inserts a newline, soft-wrap, scrolling — for
// notes-style apps. Lives inside its own NSScrollView so long bodies scroll
// natively. Mirrors GeaInputField's contract: holds the owning node id,
// listens for text changes and reflects them to the node's `value` attribute
// so user code reading `event.currentTarget.value` (or observing the store
// bound to it) sees the latest text.
@interface GeaTextAreaView : NSTextView <NSTextViewDelegate> { gea::embedded::ui::ControlCommit _geaCommit; BOOL _geaEditing; }
@property(nonatomic, assign) int nodeId;
@property(nonatomic, assign) BOOL suppressChangeNotification;
@end

@implementation GeaTextAreaView
- (instancetype)initWithFrame:(NSRect)frameRect textContainer:(NSTextContainer *)container
{
	if ((self = [super initWithFrame:frameRect textContainer:container])) {
		_nodeId = -1;
		_suppressChangeNotification = NO;
		self.delegate = self;
		self.allowsUndo = YES;
		self.richText = NO;
		self.importsGraphics = NO;
		self.usesFontPanel = NO;
		self.usesRuler = NO;
		self.smartInsertDeleteEnabled = YES;
		self.automaticQuoteSubstitutionEnabled = NO;
		self.automaticDashSubstitutionEnabled = NO;
		self.automaticTextReplacementEnabled = NO;
		self.automaticSpellingCorrectionEnabled = NO;
	}
	return self;
}

- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,_nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,_nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)textDidBeginEditing:(NSNotification *)note { (void)note;if(!geaControlAdmitted(self,_nodeId))return;geaNativeFocusBegan(self,_nodeId);_geaCommit.begin(_nodeId);_geaEditing=YES; }
- (void)textDidEndEditing:(NSNotification *)note { (void)note;geaNativeFocusEnded(self);if(!_geaEditing)return;_geaEditing=NO;if(!geaControlAdmitted(self,_nodeId))return;auto commit=_geaCommit;commit.commit(); }
- (void)textDidChange:(NSNotification *)note
{
	(void)note;
	if (_nodeId < 0 || _suppressChangeNotification) return;
	using gea::framework::events::PointerEvent;
	using gea::framework::events::PointerEventType;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(self,_nodeId)) return;
	if(!_geaEditing){_geaCommit.begin(_nodeId);_geaEditing=YES;}
	const std::string newValue = std::string([self.string UTF8String] ?: "");
	tree.setAttribute(_nodeId, "value", newValue.c_str());
	_geaCommit.edited(_nodeId);
	PointerEvent event;
	event.type = PointerEventType::Input;
	event.targetId = _nodeId;
	event.keyCode = 0;
	tree.dispatchEvent(event);
}
@end

static bool geaBooleanAttribute(int nodeId, const char *name)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	const char *value = tree.getAttribute(nodeId, name);
	return tree.hasAttribute(nodeId, name) && (!value || (std::strcmp(value, "false") != 0 && std::strcmp(value, "0") != 0));
}

static void geaControlInput(NSView *view, int nodeId, const char *value, const char *checked = nullptr)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(view,nodeId)) return;
	gea::embedded::ui::ControlCommit commit;commit.begin(nodeId,checked?"checked":"value");
	if (value) tree.setAttribute(nodeId, "value", value);
	if (checked) tree.setAttribute(nodeId, "checked", checked);
	commit.edited(nodeId);
	gea::framework::events::PointerEvent event;
	event.type = gea::framework::events::PointerEventType::Input;
	event.targetId = nodeId;
	tree.dispatchEvent(event);
	commit.commit();
}

@interface GeaChoice : NSButton
@property(nonatomic, assign) int nodeId;
@property(nonatomic, assign) BOOL radio;
@end
@implementation GeaChoice
- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,self.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,self.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)geaChanged:(id)sender
{
	(void)sender;
	if (!geaControlAdmitted(self,self.nodeId)) return;
	if (self.radio) self.state = NSControlStateValueOn;
	geaControlInput(self, self.nodeId, nullptr, self.state == NSControlStateValueOn ? "true" : "false");
}
@end

@interface GeaPopUp : NSPopUpButton
@property(nonatomic, assign) int nodeId;
@end
@implementation GeaPopUp
- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,self.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,self.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)geaChanged:(id)sender
{
	(void)sender;
	NSString *value = self.selectedItem.representedObject ?: self.selectedItem.title;
	geaControlInput(self, self.nodeId, [value UTF8String] ?: "");
}
@end

@interface GeaStepper : NSStepper
@property(nonatomic, assign) int nodeId;
@end
@implementation GeaStepper
- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,self.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,self.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)geaChanged:(id)sender
{
	(void)sender;
	geaControlInput(self, self.nodeId, [[NSString stringWithFormat:@"%.15g", self.doubleValue] UTF8String]);
}
@end

// Root-level press handler. Installed once on the contentView during
// MacosRenderer::sync. On mouse-down, asks the recognizer for the location,
// hit-tests against the root, then walks up via nodeIdForView to find the
// deepest view that's tagged with a node id, and dispatches the gesture —
// touchstart, touchmove while dragging, touchend, then click — to that nodeId,
// each carrying tree coordinates. Matches the framework's event-delegation
// model — listeners bound on document.body fire and check event.target to
// figure out which node was pressed.
@interface GeaRootClickBridge : NSObject <NSGestureRecognizerDelegate>
@property(nonatomic, weak) NSView *rootView;
@property(nonatomic, assign) int pressedNodeId;  // -1 when no press in flight
@property(nonatomic,strong) GeaNativeBinding *pressedBinding;
// Tree-space origin of rootView: 0,0 for a window root, the pane node's
// layout.x/y for a split-view pane.
@property(nonatomic, assign) int originX;
@property(nonatomic, assign) int originY;
@property(nonatomic, assign) int startX;
@property(nonatomic, assign) int startY;
@property(nonatomic, assign) int lastX;
@property(nonatomic, assign) int lastY;
@property(nonatomic, assign) BOOL dragged;
- (void)fire:(NSGestureRecognizer *)gr;
- (void)fireSecondary:(NSGestureRecognizer *)gr;
// The node a press of the secondary (right) button went down on; -1: none.
@property(nonatomic, assign) int secondaryNodeId;
@property(nonatomic, assign) BOOL ending;
- (BOOL)closeInputBinding:(GeaNativeBinding *)binding;
@end

namespace gea::macos {
static NSView *hitTestInRoot(NSView *root, NSPoint point)
{
	// NSView hitTest: takes a point in its SUPERview's coordinates. Test the
	// same root we converted from, not its superview (which expects yet another
	// coordinate space and can select a sibling pane or the surrounding grid).
	return [root hitTest:[root convertPoint:point toView:root.superview]];
}

void publishControlEventBounds(int nodeId)
{
 auto &tree=gea::embedded::ui::Tree::instance();
        for(int control=nodeId;control>=0;control=tree.node(control).parent){
          if(std::strcmp(tree.getAttribute(control,"data-gea-control"),"true")!=0)continue;
          auto bounds=tree.node(control).layout;
          // Range values follow the thumb's actual travel, excluding arrow
          // buttons, frame padding, and the value label.
          const int owner=tree.node(control).parent;
          const char *ownerType=tree.getAttribute(owner,"data-xaml-type");
          if(std::strcmp(tree.getAttribute(control,"role"),"slider")==0 || std::strcmp(ownerType,"Slider")==0 || std::strcmp(ownerType,"LSSlider")==0){
            for(int thumb=0;thumb<tree.nodeCount();++thumb){
              const char *type=tree.getAttribute(thumb,"data-xaml-type");
              if(std::strcmp(type,"LSThumb")!=0&&std::strcmp(type,"Thumb")!=0)continue;
              bool belongs=false;
              for(int ancestor=tree.node(thumb).parent;ancestor>=0;ancestor=tree.node(ancestor).parent)if(ancestor==owner){belongs=true;break;}
              const int track=tree.node(thumb).parent;
              if(!belongs||track<0)continue;
              const auto &thumbBox=tree.node(thumb).layout;
              const auto &trackBox=tree.node(track).layout;
              if(trackBox.width>thumbBox.width){bounds.x=trackBox.x+thumbBox.width/2;bounds.width=trackBox.width-thumbBox.width;}
              break;
            }
          }
          tree.setAttribute(control,"data-gea-x",std::to_string(bounds.x).c_str());
          tree.setAttribute(control,"data-gea-y",std::to_string(bounds.y).c_str());
          tree.setAttribute(control,"data-gea-width",std::to_string(bounds.width).c_str());
          tree.setAttribute(control,"data-gea-height",std::to_string(bounds.height).c_str());
          break;
        }
}

int nodeIdForView(NSView *view)
{
	while (view) {
		NSNumber *n = objc_getAssociatedObject(view, "gea.node_id");
		if (n) return geaViewBindingCurrent(view,n.intValue)?n.intValue:-1;
		view = view.superview;
	}
	return -1;
}

// The child of an inline paragraph (renderInlineComposition) whose characters
// are under `local` (a point in the field's coordinates), or -1 off the text.
int inlineRunNodeAt(NSView *hit, NSPoint local)
{
	if (![hit isKindOfClass:[GeaLabelTextField class]]) return -1;
	GeaLabelTextField *field = (GeaLabelTextField *)hit;
	NSArray<NSArray<NSNumber *> *> *runs = objc_getAssociatedObject(field, "gea.inline_runs");
	if (runs.count == 0) return -1;
	const int paragraph = nodeIdForView(field);
	if (paragraph < 0) return -1;
	// The text laid out as GeaTextCell draws it: in the content rect, from
	// its top, with no line-fragment padding.
	const NSRect content = [(GeaTextCell *)field.cell contentRectForBounds:field.bounds inView:field];
	const NSPoint point = NSMakePoint(local.x - content.origin.x,
	                                  field.isFlipped ? local.y - content.origin.y : NSMaxY(content) - local.y);
	NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:field.attributedStringValue];
	NSLayoutManager *layout = [[NSLayoutManager alloc] init];
	NSTextContainer *container = [[NSTextContainer alloc] initWithSize:NSMakeSize(content.size.width, CGFLOAT_MAX)];
	container.lineFragmentPadding = 0;
	[layout addTextContainer:container];
	[storage addLayoutManager:layout];
	if (layout.numberOfGlyphs == 0) return -1;
	CGFloat fraction = 0;
	const NSUInteger glyph = [layout glyphIndexForPoint:point inTextContainer:container fractionOfDistanceThroughGlyph:&fraction];
	NSRange lineGlyphs;
	const NSRect line = [layout lineFragmentRectForGlyphAtIndex:glyph effectiveRange:&lineGlyphs];
	const NSRect used = [layout lineFragmentUsedRectForGlyphAtIndex:glyph effectiveRange:nullptr];
	// Past the end of a line, or below the last one: the paragraph itself.
	if (point.y < NSMinY(line) || point.y >= NSMaxY(line) || point.x < NSMinX(used) || point.x > NSMaxX(used)) return -1;
	const NSUInteger character = [layout characterIndexForGlyphAtIndex:glyph];
	auto &tree = gea::embedded::ui::Tree::instance();
	for (NSArray<NSNumber *> *run : runs) {
		const NSUInteger start = run[0].unsignedIntegerValue, length = run[1].unsignedIntegerValue;
		if (character < start || character >= start + length) continue;
		const int child = run[2].intValue;
		return child >= 0 && child < tree.nodeCount() && tree.node(child).parent == paragraph ? child : -1;
	}
	return -1;
}

// The node a press at `local` (in `hit`'s coordinates) lands on: the word of
// an inline paragraph under it, else the node `hit` shows.
int nodeIdAtPoint(NSView *hit, NSPoint local)
{
	const int run = inlineRunNodeAt(hit, local);
	return run >= 0 ? run : nodeIdForView(hit);
}
}  // namespace gea::macos

static void geaEmitRootCancellation(const gea::embedded::ui::NodeHandle &owner,int x,int y) {
 if(!owner.valid())return;
 gea::framework::events::PointerEvent event{};
 event.type=gea::framework::events::PointerEventType::PointerCancel;event.targetId=owner.id();event.pointerId=1;
 event.x=event.clientX=event.pageX=event.screenX=x;event.y=event.clientY=event.pageY=event.screenY=y;
 event.changedTouchesLength=1;event.changedTouches[0].identifier=1;
 event.changedTouches[0].target=gea::framework::events::EventTarget(owner.id());
 event.changedTouches[0].clientX=event.changedTouches[0].pageX=event.changedTouches[0].screenX=x;
 event.changedTouches[0].clientY=event.changedTouches[0].pageY=event.changedTouches[0].screenY=y;
 gea::embedded::ui::Tree::instance().dispatchEvent(event);
}

@implementation GeaRootClickBridge

- (instancetype)init
{
	if ((self = [super init])) {
		_pressedNodeId = -1;
	}
	return self;
}

- (void)fire:(NSGestureRecognizer *)gr
{
	using gea::framework::events::PointerEvent;
	using gea::framework::events::PointerEventType;
	using gea::framework::events::TouchPoint;
	NSView *root = self.rootView;
	if (!root) return;

	// Recognizer location → tree coordinates. The root is unflipped and
	// applyViewStyle maps layout units to points 1:1, flipping y against the
	// parent's height, so undo that flip and add the root's tree origin.
	const NSPoint pInRoot = [gr locationInView:root];
	const int x = static_cast<int>(std::lround(pInRoot.x)) + self.originX;
	const int y = static_cast<int>(std::lround(root.bounds.size.height - pInRoot.y)) + self.originY;

	// Same payload as TouchRuntime's dispatchPointer, so a handler reads
	// clientX/clientY (or touches[0]) identically on a canvas and a view.
	auto fireEvent = [&](int nodeId, PointerEventType type, int px, int py, bool activeTouch) {
		if (nodeId < 0) return;
		auto &tree = gea::embedded::ui::Tree::instance();
		if (nodeId >= tree.nodeCount()) return;
        if(!self.pressedBinding || !self.pressedBinding->active || self.pressedBinding->nodeId!=nodeId ||
           !gea::framework::identity::current(nodeId,self.pressedBinding->owner))return;
        bool retireDisabled=false;
        if(type!=PointerEventType::PointerCancel && !gea::macos::controlAdmitted(nodeId,self.pressedBinding->owner)) {
          if(type==PointerEventType::DblClick) return;
          if(type==PointerEventType::TouchStart || type==PointerEventType::Click) {
            self.pressedNodeId=-1;self.pressedBinding=nil;return;
          }
          type=PointerEventType::PointerCancel;retireDisabled=true;
        }
        gea::macos::publishControlEventBounds(nodeId);
        PointerEvent ev;
        ev.type = type;
        // The recognizer tracks the keys held through the press; the event
        // AppKit is handling when it fires is not always the mouse event.
        // AppKit gives the recognizer that property from macOS 26; before
        // it, the keyboard's own state when the action fires is the closest
        // answer that does not depend on the current event either.
        NSEventModifierFlags pointerModifiers = NSEvent.modifierFlags;
#if defined(__MAC_26_0)
        if (@available(macOS 26.0, *)) pointerModifiers = gr.modifierFlags;
#endif
        gea::macos::applyPointerModifiers(ev, pointerModifiers);
		// (the buttons as TouchRuntime's dispatchPointer gives them: a handler
		// that reads `buttons` sees the press on a view as it does on a canvas)
		ev.button = (type == PointerEventType::TouchStart || type == PointerEventType::TouchEnd || type == PointerEventType::Click || type == PointerEventType::DblClick) ? 0 : -1;
		ev.buttons = activeTouch ? 1u : 0u;
		ev.targetId = nodeId;
		ev.pointerId = 1;
		ev.x = px;
		ev.y = py;
		ev.clientX = px;
		ev.clientY = py;
		ev.pageX = px;
		ev.pageY = py;
		ev.screenX = px;
		ev.screenY = py;
		ev.touchesLength = activeTouch ? 1 : 0;
		ev.targetTouchesLength = activeTouch ? 1 : 0;
		ev.changedTouchesLength = 1;
		TouchPoint point{};
		point.identifier = 1;
		point.target = gea::framework::events::EventTarget(nodeId);
		point.clientX = px;
		point.clientY = py;
		point.pageX = px;
		point.pageY = py;
		point.screenX = px;
		point.screenY = py;
		ev.touches[0] = point;
		ev.targetTouches[0] = point;
		ev.changedTouches[0] = point;
		tree.dispatchEvent(ev);
        if(retireDisabled){self.pressedNodeId=-1;self.pressedBinding=nil;}
	};

	switch (gr.state) {
	case NSGestureRecognizerStateBegan: {
		// Clicking a non-editable target (a note/folder row, a button) ends any
		// in-flight text editing first — exactly like clicking away in Notes.
		// This commits the edit AND drops first-responder, so next frame the
		// editor's value guard no longer skips, letting the title/body refresh
		// to the newly selected note. (Clicks on editable fields never reach
		// this recognizer — the delegate declines them.)
		bool customInputs=false;
        auto &inputTree=gea::embedded::ui::Tree::instance();
        for(int i=0;i<inputTree.nodeCount();++i)if(std::strcmp(inputTree.getAttribute(i,"data-gea-inputs"),"true")==0){customInputs=true;break;}
        if(customInputs)[root.window makeFirstResponder:root];
        // The root keeps the keyboard (Escape, arrows, shortcuts reach the app's
        // key listeners); a root that takes no keys hands it to the window.
        else if(root.window.firstResponder!=root)[root.window makeFirstResponder:[root acceptsFirstResponder]?root:nil];

		// Mouse-down: hit-test now, remember the node so the move and up
		// phases dispatch to the same target even if the cursor drifts.
		NSView *hit = gea::macos::hitTestInRoot(root, pInRoot);
		self.pressedNodeId = hit ? gea::macos::nodeIdAtPoint(hit, [hit convertPoint:pInRoot fromView:root]) : -1;
		self.pressedBinding=[[GeaNativeBinding alloc] initWithNode:self.pressedNodeId];self.ending=NO;
		self.startX = x;
		self.startY = y;
		self.lastX = x;
		self.lastY = y;
		self.dragged = NO;
		fireEvent(self.pressedNodeId, PointerEventType::TouchStart, x, y, true);
		break;
	}
	case NSGestureRecognizerStateChanged: {
		if (self.pressedNodeId < 0) break;
		if (x == self.lastX && y == self.lastY) break;
		if (!self.dragged && (std::abs(x - self.startX) > 16 || std::abs(y - self.startY) > 16)) self.dragged = YES;
		self.lastX = x;
		self.lastY = y;
		fireEvent(self.pressedNodeId, PointerEventType::TouchMove, x, y, true);
		break;
	}
	case NSGestureRecognizerStateEnded:
	case NSGestureRecognizerStateCancelled:
	case NSGestureRecognizerStateFailed: {
		const int nodeId = self.pressedNodeId;
		GeaNativeBinding *terminalBinding=self.pressedBinding;
		self.pressedNodeId = -1;self.ending=YES;
        // Retire this terminal lease even when a user callback throws. A
        // reentrant Begin owns a different binding and must survive this frame.
        auto closeTerminal = [&]() {
          if(self.pressedBinding==terminalBinding){self.pressedBinding=nil;self.ending=NO;}
        };
        try {
          fireEvent(nodeId, gr.state==NSGestureRecognizerStateEnded?PointerEventType::TouchEnd:PointerEventType::PointerCancel, self.lastX, self.lastY, false);
          if (self.pressedBinding==terminalBinding && gr.state == NSGestureRecognizerStateEnded && !self.dragged) fireEvent(nodeId, PointerEventType::Click, self.lastX, self.lastY, false);
          // A second still release on the same element within the system's
          // double-click interval is a dblclick, as in a browser (where a
          // pointerdown preventDefault, a knob starting its drag, does not stop it).
          if (self.pressedBinding==terminalBinding && gr.state == NSGestureRecognizerStateEnded && !self.dragged && nodeId >= 0) {
            static int firstClickNode = -1;
            static int firstClickX = 0, firstClickY = 0;
            static NSTimeInterval firstClickAt = 0;
            const NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (firstClickNode == nodeId && now - firstClickAt <= NSEvent.doubleClickInterval &&
                std::abs(self.lastX - firstClickX) <= 8 && std::abs(self.lastY - firstClickY) <= 8) {
              firstClickNode = -1;
              fireEvent(nodeId, PointerEventType::DblClick, self.lastX, self.lastY, false);
            } else {
              firstClickNode = nodeId;
              firstClickX = self.lastX;
              firstClickY = self.lastY;
              firstClickAt = now;
            }
          }
        } catch (...) {
          closeTerminal();
          throw;
        }
        closeTerminal();
		break;
	}
	default:
		break;
	}
}

// The secondary (right) mouse button: pointerdown, pointermove while it is
// held and pointerup, with `button` 2 and `buttons` 2, to the element it went
// down on, as a browser gives them. It is no press of a control: no click
// follows, the keyboard stays where it is and the primary button's press
// (fire:) is not touched.
- (void)fireSecondary:(NSGestureRecognizer *)gr
{
	using gea::framework::events::PointerEvent;
	using gea::framework::events::PointerEventType;
	NSView *root = self.rootView;
	if (!root) return;
	const NSPoint pInRoot = [gr locationInView:root];
	const int x = static_cast<int>(std::lround(pInRoot.x)) + self.originX;
	const int y = static_cast<int>(std::lround(root.bounds.size.height - pInRoot.y)) + self.originY;
	auto send = [&](int nodeId, PointerEventType type, bool held) {
		auto &tree = gea::embedded::ui::Tree::instance();
		if (nodeId < 0 || nodeId >= tree.nodeCount()) return;
		PointerEvent ev;
		ev.type = type;
		gea::macos::applyPointerModifiers(ev);
		ev.button = type == PointerEventType::TouchMove ? -1 : 2;
		ev.buttons = held ? 2u : 0u;
		ev.targetId = nodeId;
		ev.pointerId = 1;
		ev.x = ev.clientX = ev.pageX = ev.screenX = x;
		ev.y = ev.clientY = ev.pageY = ev.screenY = y;
		tree.dispatchEvent(ev);
	};
	switch (gr.state) {
	case NSGestureRecognizerStateBegan: {
		NSView *hit = gea::macos::hitTestInRoot(root, pInRoot);
		self.secondaryNodeId = hit ? gea::macos::nodeIdAtPoint(hit, [hit convertPoint:pInRoot fromView:root]) : -1;
		send(self.secondaryNodeId, PointerEventType::TouchStart, true);
		break;
	}
	case NSGestureRecognizerStateChanged:
		send(self.secondaryNodeId, PointerEventType::TouchMove, true);
		break;
	case NSGestureRecognizerStateEnded:
	case NSGestureRecognizerStateCancelled:
	case NSGestureRecognizerStateFailed: {
		const int nodeId = self.secondaryNodeId;
		self.secondaryNodeId = -1;
		send(nodeId, gr.state == NSGestureRecognizerStateEnded ? PointerEventType::TouchEnd : PointerEventType::PointerCancel, false);
		break;
	}
	default:
		break;
	}
}

- (BOOL)closeInputBinding:(GeaNativeBinding *)binding {
 if(!binding || self.pressedBinding!=binding)return NO;
 const BOOL emit=!self.ending && gea::framework::identity::current(binding->nodeId,binding->owner);
 binding->active=NO;self.pressedBinding=nil;self.pressedNodeId=-1;self.ending=NO;
 return emit;
}

// Don't let the root press-recognizer swallow clicks that land on an editable
// text control (the note title <input> / body <textarea>). If we recognized
// those, the field never becomes first responder and the user can't focus or
// type. Returning NO lets the event flow through AppKit's normal hit-test /
// responder path so the field edits natively. Non-editable label rows (sidebar
// folders, note rows) still recognize → gea Press fires.
- (BOOL)gestureRecognizer:(NSGestureRecognizer *)gestureRecognizer
    shouldAttemptToRecognizeWithEvent:(NSEvent *)event
{
	(void)gestureRecognizer;
	NSView *root = self.rootView;
	if (!root || !root.window) return YES;
	const NSPoint p = [root convertPoint:event.locationInWindow fromView:nil];
	NSView *hit = gea::macos::hitTestInRoot(root, p);
	// The view of a host extension gets its presses itself.
	if (gea::macos::isExtensionHit(root, hit)) return NO;
	for (NSView *v = hit; v != nil; v = v.superview) {
		// Native controls own their tracking loops and dispatch their own actions.
		// Recognizing a root press as well steals drags, menu tracking and repeats.
		if ([v isKindOfClass:[NSButton class]] || [v isKindOfClass:[NSSlider class]] ||
		    [v isKindOfClass:[NSSwitch class]] || [v isKindOfClass:[NSStepper class]]) return NO;
		if ([v isKindOfClass:[NSTextView class]]) return NO;
		if ([v isKindOfClass:[NSTextField class]] && (((NSTextField *)v).isEditable || ((NSTextField *)v).isSelectable)) return NO;
		// A scroll container's scroller tracks its own knob drag; recognizing
		// the press here took the whole drag and the knob never moved.
		if ([v isKindOfClass:[NSScroller class]]) return NO;
	}
	return YES;
}
@end

// Flipped clip view so scroll content is TOP-aligned: the first row sits at the
// top of the viewport, and content shorter than the viewport leaves its empty
// space at the BOTTOM (natural for a top-down list). With the default
// (unflipped) clip view, short content bottom-aligns, leaving a gap above the
// first row. The document view itself stays unflipped, so syncRecursive's
// y-flip against scroll_content_height is unchanged.
//
// AppKit owns the scroll position, but the engine has to be told it: a
// VirtualList windows its rows from Tree::scrollTop, the engine offsets child
// layout by it, and Tree::setScrollTop is what dispatches `scroll`. Without the
// commit a trackpad scroll moved the document while the engine stayed at 0, so
// rows past the first window were blank and onScroll never fired. Like the iOS
// container, an overscrolled (rubber-banding) offset is not committed; the
// settled one is.
static int g_macosSyncDepth = 0;
struct GeaSyncDepthScope {
	GeaSyncDepthScope() { ++g_macosSyncDepth; }
	~GeaSyncDepthScope() { --g_macosSyncDepth; }
};

@interface GeaFlippedClipView : NSClipView
@property(nonatomic, assign) int nodeId;
@end
@implementation GeaFlippedClipView
- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect])) {
		_nodeId = -1;
		self.postsBoundsChangedNotifications = YES;
		[[NSNotificationCenter defaultCenter] addObserver:self
		                                         selector:@selector(geaBoundsDidChange:)
		                                             name:NSViewBoundsDidChangeNotification
		                                           object:self];
	}
	return self;
}
- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}
- (BOOL)isFlipped { return YES; }
- (void)geaBoundsDidChange:(NSNotification *)notification
{
	(void)notification;
	// A bounds change made by sync itself (content resized, offset clamped) is
	// committed after the walk: mid-walk it would move scrollTop under children
	// whose layout was computed for the old offset.
	if (g_macosSyncDepth > 0) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self commitScrollTop];
		});
		return;
	}
	[self commitScrollTop];
}
- (void)commitScrollTop
{
	if (self.nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (self.nodeId >= tree.nodeCount() || !geaViewBindingCurrent(self,self.nodeId)) return;
	const CGFloat y = self.bounds.origin.y;
	const CGFloat maxY = std::max<CGFloat>(0, NSHeight(self.documentView.frame) - NSHeight(self.bounds));
	if (y < -0.5 || y > maxY + 0.5) return;
	tree.setScrollTop(self.nodeId, static_cast<int>(std::lround(std::clamp<CGFloat>(y, 0, maxY))));
	static const bool trace = std::getenv("GEA_MACOS_SCROLL_TRACE") != nullptr;
	if (trace) std::fprintf(stderr, "[gea.scroll] commit t=%.1f node=%d y=%.1f\n", CACurrentMediaTime() * 1000.0, self.nodeId, y);
}
@end

// A scroll container nested in another hands a wheel gesture on to the one
// around it when it is already at its edge in the gesture's direction, as
// browsers chain scrolling: at the bottom of a transcript, the page scrolls on.
// A trackpad gesture is decided once, on its first moving event, and keeps that
// decision through its momentum, so a gesture that scrolls the inner view never
// jumps out of it halfway. The gesture's `began` waits for that decision, so the
// view that scrolls is the one that saw the gesture begin. A notched mouse wheel
// decides on every click.
@interface GeaScrollView : NSScrollView {
	BOOL _geaDecided;
	BOOL _geaChaining;
	NSEvent *_geaHeldBegan;
}
@end
@implementation GeaScrollView
// AppKit's delta: positive moves the content down, toward the top.
- (BOOL)geaCanScrollBy:(CGFloat)delta
{
	NSClipView *clip = self.contentView;
	const CGFloat y = clip.bounds.origin.y;
	const CGFloat maxY = std::max<CGFloat>(0, NSHeight(self.documentView.frame) - NSHeight(clip.bounds));
	if (delta > 0) return y > 0.5;
	if (delta < 0) return y < maxY - 0.5;
	return YES;
}
- (void)geaSend:(NSEvent *)event to:(NSScrollView *)outer
{
	if (_geaChaining && outer) [outer scrollWheel:event];
	else [super scrollWheel:event];
}
- (void)scrollWheel:(NSEvent *)event
{
	NSScrollView *outer = self.superview.enclosingScrollView;
	if (!outer) {
		[super scrollWheel:event];
		return;
	}
	const NSEventPhase phase = event.phase;
	const NSEventPhase momentum = event.momentumPhase;
	const CGFloat dy = event.scrollingDeltaY;
	const bool vertical = std::fabs(dy) >= std::fabs(event.scrollingDeltaX);
	if (phase == NSEventPhaseNone && momentum == NSEventPhaseNone) {
		_geaChaining = vertical && dy != 0 && ![self geaCanScrollBy:dy];
		[self geaSend:event to:outer];
		return;
	}
	if (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) {
		_geaDecided = NO;
		_geaChaining = NO;
		_geaHeldBegan = event;
		return;
	}
	if (!_geaDecided && phase != NSEventPhaseNone && (dy != 0 || event.scrollingDeltaX != 0 || (phase & (NSEventPhaseEnded | NSEventPhaseCancelled)))) {
		_geaDecided = YES;
		_geaChaining = vertical && dy != 0 && ![self geaCanScrollBy:dy];
		if (_geaHeldBegan) [self geaSend:_geaHeldBegan to:outer];
		_geaHeldBegan = nil;
	}
	[self geaSend:event to:outer];
}
@end

// NSSlider materialized by `<input type="range">`. Continuous; on each value
// change it writes its integer value into the node's `value` attribute and
// dispatches an `input` PointerEvent, so the app's onInput handler reads the new
// value off event.currentTarget.value (same convention as GeaInputField).
@interface GeaSlider : NSSlider { gea::embedded::ui::ControlCommit _geaCommit; }
@property(nonatomic, assign) int nodeId;
@property(nonatomic, assign) BOOL geaDragging;
@end

@implementation GeaSlider
- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,self.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,self.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect])) {
		_nodeId = -1;
		_geaDragging = NO;
	}
	return self;
}
- (void)mouseDown:(NSEvent *)event
{
	// Guard the tracking loop so applySliderProps doesn't fight the user's drag
	// by writing back a (possibly lagging) bound value mid-gesture.
	if(!geaControlAdmitted(self,_nodeId))return;
	_geaCommit.begin(_nodeId);_geaDragging = YES;
	[super mouseDown:event];
	_geaDragging = NO;
	auto commit=_geaCommit;commit.commit();
}
- (void)geaChanged:(id)sender
{
	(void)sender;
	if (_nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(self,_nodeId)) return;
	gea::embedded::ui::ControlCommit discreteCommit;if(!_geaDragging)discreteCommit.begin(_nodeId);
	// Keep the range contract in doubles: signed fractional controls (gain,
	// pan) must not pass through the former unsigned integer rounding path.
	const double minimum = self.minValue, maximum = self.maxValue;
	double v = self.doubleValue;
	if (!std::isfinite(v) || !std::isfinite(minimum) ||
	    !std::isfinite(maximum) || maximum < minimum) return;
	v = std::clamp(v, minimum, maximum);
	const char *stepAttribute = tree.getAttribute(_nodeId, "step");
	if (!stepAttribute || std::strcmp(stepAttribute, "any") != 0) {
		double step = 1.0;
		if (stepAttribute && stepAttribute[0]) {
			char *end = nullptr;
			const double parsed = std::strtod(stepAttribute, &end);
			if (end != stepAttribute && *end == '\0' && std::isfinite(parsed) && parsed > 0)
				step = parsed;
		}
		const long double span = ((long double)maximum - minimum) / step;
		// Attribute doubles can put an aligned maximum a few ulps below its
		// integer index. Admit that endpoint, but never an out-of-range step.
		const long double tolerance = 8 * std::numeric_limits<double>::epsilon() * std::max(1.0L, std::abs(span));
		const long double last = std::floor(span + tolerance);
		const long double index = std::clamp(std::floor(((long double)v - minimum) / step + 0.5L), 0.0L, last);
		v = std::clamp((double)((long double)minimum + index * step), minimum, maximum);
	}
	// Shortest round-trippable decimal, without to_string's six-digit loss.
	char value[64];
	const auto encoded = std::to_chars(value, value + sizeof(value), v == 0 ? 0.0 : v);
	if (encoded.ec != std::errc{}) return;
	tree.setAttribute(_nodeId, "value", std::string(value, encoded.ptr).c_str());
	if(_geaDragging)_geaCommit.edited(_nodeId);else discreteCommit.edited(_nodeId);
	gea::framework::events::PointerEvent event;
	event.type = gea::framework::events::PointerEventType::Input;
	event.targetId = _nodeId;
	tree.dispatchEvent(event);
	if(!_geaDragging)discreteCommit.commit();
}
@end

// NSSwitch materialized by `<input type="checkbox">`. On toggle it writes
// "true"/"false" into the node's `checked` attribute and dispatches an `input`
// PointerEvent, so the app's onInput handler flips the bound store field.
@interface GeaSwitch : NSSwitch
@property(nonatomic, assign) int nodeId;
@end

@implementation GeaSwitch
- (BOOL)becomeFirstResponder {if(!geaControlAdmitted(self,self.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,self.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect])) {
		_nodeId = -1;
	}
	return self;
}
- (void)geaChanged:(id)sender
{
	(void)sender;
	if (_nodeId < 0) return;
	auto &tree = gea::embedded::ui::Tree::instance();
	if (!geaControlAdmitted(self,_nodeId)) return;
	const bool on = self.state == NSControlStateValueOn;
	geaControlInput(self,_nodeId,nullptr,on?"true":"false");
}
@end

#include "macos_key_event.h"
static bool geaDispatchButtonKey(NSButton *button,NSEvent *native,bool up) {
 PressBridge *bridge=objc_getAssociatedObject(button,"gea.press_bridge");
 if(!bridge || !geaControlAdmitted(button,bridge.nodeId))return true;
 auto event=geaNativeKey(native,false,up);event.targetId=bridge.nodeId;
 gea::embedded::ui::dispatchRootKeyEvent(event);
 return event.defaultPrevented;
}
@interface GeaButton : NSButton
@property(nonatomic) NSUInteger geaKeyboardTicket;
@property(nonatomic) unsigned short geaHeldKey;
- (void)geaTrackMouseEvent:(NSEvent *)event;
@end
@implementation GeaButton
- (BOOL)becomeFirstResponder {PressBridge*b=objc_getAssociatedObject(self,"gea.press_bridge");if(!b||!geaControlAdmitted(self,b.nodeId))return NO;const BOOL accepted=[super becomeFirstResponder];if(accepted)geaNativeFocusBegan(self,b.nodeId,true);return accepted;}
- (BOOL)resignFirstResponder {const BOOL accepted=[super resignFirstResponder];if(accepted)geaNativeFocusEnded(self);return accepted;}
- (void)geaTrackMouseEvent:(NSEvent *)event { [super mouseDown:event]; }
- (void)mouseDown:(NSEvent *)event {
 if(!self.enabled || !geaControlAdmitted(self,[(PressBridge*)objc_getAssociatedObject(self,"gea.press_bridge") nodeId]))return;
 PressBridge *bridge=objc_getAssociatedObject(self,"gea.press_bridge");
 const auto ticket=[bridge beginPointerPress:event];if(!ticket)return;
 @try { [self geaTrackMouseEvent:event]; }
 @finally { [bridge endPressTracking:ticket]; }
}
- (void)cancelOperation:(id)sender {
 PressBridge *bridge=objc_getAssociatedObject(self,"gea.press_bridge");
 [bridge cancelPress:sender];
 if(self.geaKeyboardTicket)[bridge endPressTracking:self.geaKeyboardTicket];
 self.geaKeyboardTicket=0;[self highlight:NO];
}
- (void)keyDown:(NSEvent *)event {
 if(event.keyCode==53 && self.geaKeyboardTicket)[self cancelOperation:self];
 if(geaDispatchButtonKey(self,event,false))return;
 if(event.keyCode!=49 && event.keyCode!=36 && event.keyCode!=76){[super keyDown:event];return;}
 if(!self.enabled || event.isARepeat || self.geaKeyboardTicket)return;
 PressBridge *bridge=objc_getAssociatedObject(self,"gea.press_bridge");
 self.geaKeyboardTicket=[bridge beginKeyboardPress:self];self.geaHeldKey=event.keyCode;
 if(self.geaKeyboardTicket)[self highlight:YES];
}
- (void)keyUp:(NSEvent *)event {
 PressBridge *admission=objc_getAssociatedObject(self,"gea.press_bridge");
 if(!geaControlAdmitted(self,admission.nodeId)){[self cancelOperation:self];return;}
 const bool handled=geaDispatchButtonKey(self,event,true);
 if(!self.geaKeyboardTicket || event.keyCode!=self.geaHeldKey){
  // A cancelled/repeated activation key has no native default to replay.
  if(!handled && event.keyCode!=49 && event.keyCode!=36 && event.keyCode!=76)[super keyUp:event];
  return;
 }
 PressBridge *bridge=objc_getAssociatedObject(self,"gea.press_bridge");
 const auto ticket=self.geaKeyboardTicket;self.geaKeyboardTicket=0;
 if(handled)[bridge cancelPress:self];else [bridge fire:self];
 [bridge endPressTracking:ticket];[self highlight:NO];
}
- (void)setEnabled:(BOOL)enabled { if(!enabled)[self cancelOperation:self];[super setEnabled:enabled]; }
- (void)viewWillMoveToWindow:(NSWindow *)window {
 if(!window)[self cancelOperation:self];[super viewWillMoveToWindow:window];
}
@end

// A plain box. CSS lets a child paint and take presses outside its parent
// when the parent does not clip -- a dropdown menu hanging below a button row
// -- but NSView's hitTest stops at its own frame, so a press on the part that
// overflowed went to whatever lay under it. Unclipped, the children are asked
// too, topmost first, as they are drawn. A box with `pointer-events: none` (a
// decorative overlay laid over a panel) is never the target, nor is anything
// inside it: the press goes to what lies beneath, as in the browser. A box asks
// that for its children too, since a label or a field is an AppKit view that
// knows nothing of it.
@interface GeaBoxView : NSView
@end

static bool geaIgnoresPointers(NSView *view)
{
	NSNumber *bound = objc_getAssociatedObject(view, "gea.node_id");
	if (!bound) return false;
	gea::embedded::ui::Tree &tree = gea::embedded::ui::Tree::instance();
	const int id = bound.intValue;
	return id >= 0 && id < tree.nodeCount() && tree.node(id).computedStyle().pointer_events == 1;
}

// The point to hit test a child with (both in `parent`'s coordinates). `scale`
// and `rotate` are on the child's layer (applyViewStyle), where AppKit's hit
// test does not see them: undo them, so that the element takes the presses where
// it is drawn. False when it is scaled to nothing.
static bool geaPointBeforeTransform(NSView *parent, NSView *child, NSPoint &point)
{
	CALayer *layer = child.layer;
	if (!layer || CATransform3DIsIdentity(layer.transform)) return true;
	const CGAffineTransform drawn = CATransform3DGetAffineTransform(layer.transform);
	if (std::fabs(drawn.a * drawn.d - drawn.b * drawn.c) < 1e-9) return false;
	const CGPoint local = [layer convertPoint:point fromLayer:parent.layer];
	point = NSMakePoint(NSMinX(child.frame) + local.x - NSMinX(layer.bounds), NSMinY(child.frame) + local.y - NSMinY(layer.bounds));
	return true;
}

@implementation GeaBoxView
- (NSView *)hitTest:(NSPoint)point
{
	if (geaIgnoresPointers(self)) return nil;
	if (self.hidden || self.alphaValue <= 0) return nil;
	const BOOL inside = NSPointInRect(point, self.frame);
	if (!inside && self.layer.masksToBounds) return nil;
	// Children topmost first (subviews are sorted in stacking order), each asked even where the point is outside
	// this frame or theirs: a menu dropped out of a button must win over the waveform or panel drawn beneath it.
	// AppKit's own hitTest asked the children only inside their parent's frame, so that press went underneath.
	const NSPoint local = [self convertPoint:point fromView:self.superview];
	for (NSView *child in self.subviews.reverseObjectEnumerator) {
		NSPoint asked = local;
		if (geaIgnoresPointers(child) || !geaPointBeforeTransform(self, child, asked)) continue;
		if (NSView *hit = [child hitTest:asked]) return hit;
	}
	return inside ? self : nil;
}
@end

namespace gea::macos {

namespace {

// nodeId → NSView. Lifetimes are owned by the dictionary (strong refs); when
// teardown removes the entry the view is released and removeFromSuperview is
// idempotent so we don't leak stale subview pointers.
NSMutableDictionary<NSNumber *, NSView *> *nodeIdToView()
{
	static NSMutableDictionary<NSNumber *, NSView *> *map = [NSMutableDictionary new];
	return map;
}

bool isScrollView(NSView *view)
{
	return [view isKindOfClass:[NSScrollView class]];
}

NSView *makeTextField()
{
	GeaLabelTextField *tf = [[GeaLabelTextField alloc] initWithFrame:NSZeroRect];
	tf.bezeled = NO;
	tf.bordered = NO;
	tf.drawsBackground = NO;
	tf.editable = NO;
	tf.selectable = NO;
	tf.usesSingleLineMode = NO;
	// Word-wrap so multi-word labels break at spaces — applyTextProps
	// builds the actual attributed string with the same setting plus
	// kerning=0 + fixed line height, so AppKit's rendered geometry
	// matches what the framework's layout engine measured.
	tf.lineBreakMode = NSLineBreakByWordWrapping;
	tf.cell.wraps = YES;
	tf.cell.truncatesLastVisibleLine = NO;
	[tf setWantsLayer:YES];
	return tf;
}

NSView *makeCanvasView()
{
	GeaCanvasView *cv = [[GeaCanvasView alloc] initWithFrame:NSZeroRect];
	[cv setWantsLayer:YES];
	return cv;
}

NSView *makeScrollView()
{
	NSScrollView *sv = [[GeaScrollView alloc] initWithFrame:NSZeroRect];
	// The engine places the document itself. Left on, AppKit insets it for a
	// full-size content view's title bar band and every scrolling box's content
	// sat that much low, always taller than its box and always scrollable.
	sv.automaticallyAdjustsContentInsets = NO;
	sv.hasVerticalScroller = YES;
	sv.hasHorizontalScroller = NO;
	sv.autohidesScrollers = YES;
	sv.borderType = NSNoBorder;
	sv.drawsBackground = NO;
	sv.verticalScrollElasticity = NSScrollElasticityAllowed;
	sv.horizontalScrollElasticity = NSScrollElasticityNone;
	sv.usesPredominantAxisScrolling = YES;
	// The clip view (NSClipView) draws controlBackgroundColor (gray) by default,
	// which shows through wherever the scrolled content is transparent. Turn it
	// off so the app's own background shows behind the scroll content.
	GeaFlippedClipView *clip = [[GeaFlippedClipView alloc] initWithFrame:NSZeroRect];
	clip.drawsBackground = NO;
	sv.contentView = clip;
	NSView *content = [[GeaBoxView alloc] initWithFrame:NSZeroRect];
	[content setWantsLayer:YES];
	sv.documentView = content;
	return sv;
}

NSView *makeImageView()
{
	NSImageView *iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
	iv.imageScaling = NSImageScaleAxesIndependently;
	iv.editable = NO;
	[iv setWantsLayer:YES];
	return iv;
}

NSView *makeSlider()
{
	GeaSlider *sl = [[GeaSlider alloc] initWithFrame:NSZeroRect];
	sl.sliderType = NSSliderTypeLinear;
	sl.minValue = 0;
	sl.maxValue = 100;
	sl.continuous = YES;
	sl.target = sl;
	sl.action = @selector(geaChanged:);
	return sl;
}

NSView *makeSwitch()
{
	GeaSwitch *sw = [[GeaSwitch alloc] initWithFrame:NSZeroRect];
	sw.target = sw;
	sw.action = @selector(geaChanged:);
	return sw;
}

NSView *makeChoice(bool radio)
{
	GeaChoice *choice = [[GeaChoice alloc] initWithFrame:NSZeroRect];
	choice.nodeId = -1;
	choice.radio = radio;
	choice.buttonType = radio ? NSButtonTypeRadio : NSButtonTypeSwitch;
	choice.title = @"";
	choice.target = choice;
	choice.action = @selector(geaChanged:);
	return choice;
}

NSView *makePopUp()
{
	GeaPopUp *popup = [[GeaPopUp alloc] initWithFrame:NSZeroRect pullsDown:NO];
	popup.nodeId = -1;
	popup.menu.autoenablesItems = NO;
	popup.target = popup;
	popup.action = @selector(geaChanged:);
	return popup;
}

NSView *makeStepper()
{
	GeaStepper *stepper = [[GeaStepper alloc] initWithFrame:NSZeroRect];
	stepper.nodeId = -1;
	stepper.minValue = 0;
	stepper.maxValue = 100;
	stepper.increment = 1;
	stepper.valueWraps = NO;
	stepper.target = stepper;
	stepper.action = @selector(geaChanged:);
	return stepper;
}

NSView *makeButton()
{
	NSButton *btn = [[GeaButton alloc] initWithFrame:NSZeroRect];
	btn.buttonType = NSButtonTypeMomentaryLight;
	btn.bezelStyle = NSBezelStyleRounded;
	[btn setWantsLayer:YES];
	PressBridge *bridge = [[PressBridge alloc] init];
	bridge.nodeId = -1;  // set during applyButtonProps
	objc_setAssociatedObject(btn, "gea.press_bridge", bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	btn.target = bridge;
	btn.action = @selector(fire:);
	return btn;
}

NSView *makeInputField()
{
	GeaInputField *tf = [[GeaInputField alloc] initWithFrame:NSZeroRect];
	tf.bezeled = NO;
	tf.bordered = NO;
	tf.drawsBackground = NO;
	tf.editable = YES;
	tf.selectable = YES;
	tf.usesSingleLineMode = YES;
	tf.focusRingType = NSFocusRingTypeNone;
	[tf setWantsLayer:YES];
	return tf;
}

NSVisualEffectMaterial vibrancyMaterialFromString(const char *name)
{
	if (!name || !name[0]) return NSVisualEffectMaterialSidebar;
	if (std::strcmp(name, "sidebar") == 0) return NSVisualEffectMaterialSidebar;
	if (std::strcmp(name, "header") == 0) return NSVisualEffectMaterialHeaderView;
	if (std::strcmp(name, "content") == 0) return NSVisualEffectMaterialContentBackground;
	if (std::strcmp(name, "under-window") == 0) return NSVisualEffectMaterialUnderWindowBackground;
	if (std::strcmp(name, "under-page") == 0) return NSVisualEffectMaterialUnderPageBackground;
	if (std::strcmp(name, "window-background") == 0) return NSVisualEffectMaterialWindowBackground;
	if (std::strcmp(name, "titlebar") == 0) return NSVisualEffectMaterialTitlebar;
	if (std::strcmp(name, "menu") == 0) return NSVisualEffectMaterialMenu;
	if (std::strcmp(name, "popover") == 0) return NSVisualEffectMaterialPopover;
	if (std::strcmp(name, "hud") == 0) return NSVisualEffectMaterialHUDWindow;
	if (std::strcmp(name, "selection") == 0) return NSVisualEffectMaterialSelection;
	if (std::strcmp(name, "tooltip") == 0) return NSVisualEffectMaterialToolTip;
	if (std::strcmp(name, "fullscreen-ui") == 0) return NSVisualEffectMaterialFullScreenUI;
	return NSVisualEffectMaterialSidebar;
}

NSVisualEffectBlendingMode vibrancyBlendingFromString(const char *name)
{
	if (!name || !name[0]) return NSVisualEffectBlendingModeBehindWindow;
	if (std::strcmp(name, "within") == 0) return NSVisualEffectBlendingModeWithinWindow;
	if (std::strcmp(name, "within-window") == 0) return NSVisualEffectBlendingModeWithinWindow;
	if (std::strcmp(name, "behind") == 0) return NSVisualEffectBlendingModeBehindWindow;
	if (std::strcmp(name, "behind-window") == 0) return NSVisualEffectBlendingModeBehindWindow;
	return NSVisualEffectBlendingModeBehindWindow;
}

NSView *makeVibrancyView()
{
	NSVisualEffectView *ve = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
	ve.material = NSVisualEffectMaterialSidebar;
	ve.blendingMode = NSVisualEffectBlendingModeBehindWindow;
	ve.state = NSVisualEffectStateFollowsWindowActiveState;
	ve.wantsLayer = YES;
	return ve;
}

// `<symbol data-symbol="folder">` → NSImageView showing the named SF Symbol.
// SF Symbols are template images; contentTintColor (from CSS color via
// data-color, or labelColor) colors them. Tagged so applyTypeSpecificProps
// routes it to applySymbolProps rather than the bitmap-image path.
NSView *makeSymbolView()
{
	NSImageView *iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
	iv.imageScaling = NSImageScaleProportionallyUpOrDown;
	iv.imageAlignment = NSImageAlignCenter;
	iv.editable = NO;
	[iv setWantsLayer:YES];
	objc_setAssociatedObject(iv, "gea.is_symbol", @(YES), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return iv;
}

// `<textarea>` materializes as an NSScrollView containing a GeaTextAreaView.
// applyViewStyle frames the scroll view; applyTextAreaProps drives the inner
// text view's string / font / color and pushes user edits back into the
// node's `value` attribute. The text view's textContainer is set up to track
// the scroll view's content width, so wrapping behaves like a typical
// document editor.
NSView *makeTextArea()
{
	NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
	sv.automaticallyAdjustsContentInsets = NO;
	sv.hasVerticalScroller = YES;
	sv.hasHorizontalScroller = NO;
	sv.autohidesScrollers = YES;
	sv.borderType = NSNoBorder;
	sv.drawsBackground = NO;
	sv.verticalScrollElasticity = NSScrollElasticityAllowed;
	sv.horizontalScrollElasticity = NSScrollElasticityNone;
	[sv setWantsLayer:YES];

	const NSSize cs = sv.contentSize;
	NSTextContainer *tc = [[NSTextContainer alloc] initWithContainerSize:NSMakeSize(cs.width, CGFLOAT_MAX)];
	tc.widthTracksTextView = YES;
	tc.lineFragmentPadding = 0;
	NSLayoutManager *lm = [[NSLayoutManager alloc] init];
	[lm addTextContainer:tc];
	NSTextStorage *ts = [[NSTextStorage alloc] init];
	[ts addLayoutManager:lm];

	GeaTextAreaView *tv = [[GeaTextAreaView alloc] initWithFrame:NSMakeRect(0, 0, cs.width, cs.height)
	                                                textContainer:tc];
	tv.minSize = NSMakeSize(0, cs.height);
	tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
	tv.verticallyResizable = YES;
	tv.horizontallyResizable = NO;
	tv.autoresizingMask = NSViewWidthSizable;
	tv.drawsBackground = NO;
	tv.textContainerInset = NSMakeSize(0, 0);

	sv.documentView = tv;
	objc_setAssociatedObject(sv, "gea.text_view", tv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return sv;
}

// `<input>` JSX elements go through createElement with no special tag handling
// at the framework level — they fall through to `createView()`, so node.type
// is View but node.tag_name == "input". The renderer-side dispatch teaches
// makeViewForType about that distinction so an editable NSTextField gets
// materialized instead of an empty NSView. Calls to applyInputProps later
// pick up placeholder / value / font / color from the node.
NSView *makeViewForType(gea::embedded::ui::NodeType type, const char *tagName,
                        const gea::embedded::ui::ComputedStyle &style, const char *inputType, bool checkboxButton)
{
	using gea::embedded::ui::NodeType;
	if (type == NodeType::View && tagName && std::strcmp(tagName, "input") == 0) {
		if (inputType && std::strcmp(inputType, "range") == 0) return makeSlider();
		if (inputType && std::strcmp(inputType, "radio") == 0) return makeChoice(true);
		if (checkboxButton) return makeChoice(false);
		if (inputType && std::strcmp(inputType, "checkbox") == 0) return makeSwitch();
		return makeInputField();
	}
	if (type == NodeType::View && tagName && std::strcmp(tagName, "select") == 0) return makePopUp();
	if (type == NodeType::View && tagName && std::strcmp(tagName, "stepper") == 0) return makeStepper();
	if (type == NodeType::View && tagName && std::strcmp(tagName, "progress") == 0) {
		NSProgressIndicator *progress = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
		progress.indeterminate = NO;
		progress.maxValue = 100;
		return progress;
	}
	if (type == NodeType::View && tagName && std::strcmp(tagName, "textarea") == 0) {
		return makeTextArea();
	}
	if (type == NodeType::View && tagName && std::strcmp(tagName, "vibrancy") == 0) {
		return makeVibrancyView();
	}
	if (type == NodeType::View && tagName && std::strcmp(tagName, "symbol") == 0) {
		return makeSymbolView();
	}
	switch (type) {
	case NodeType::Text:
		return makeTextField();
	case NodeType::Button:
		return makeButton();
	case NodeType::Image:
		return makeImageView();
	case NodeType::Canvas:
		return makeCanvasView();
	case NodeType::VirtualList:
		return makeScrollView();
	case NodeType::View:
	default: {
		// overflow == 2 is `scroll` in the framework's style enum. Materialize
		// such a View as an NSScrollView so AppKit handles wheel/trackpad
		// scrolling and clipping natively, matching what the framework's
		// pixel-renderer would do on hardware.
		if (style.overflow == 2) return makeScrollView();
		NSView *view = [[GeaBoxView alloc] initWithFrame:NSZeroRect];
		[view setWantsLayer:YES];
		return view;
	}
	}
}

// ---------------------------------------------------------------------------
// CSS border-radius (incl. percentages), filter: blur() and box-shadow.
//
// This target does not rasterise with the engine — it maps the node tree onto
// real AppKit views — so anything the engine expresses only inside its software
// rasteriser is lost unless it is re-expressed with CALayer primitives here.
// Three properties were in exactly that state: parsed, stored, then dropped.
//
//  * `border-radius: <percent>` lives in ComputedStyle::border_radius_percent[]
//    (ui/node_model.h), a SEPARATE array from the pixel radii, and resolves to
//    an ELLIPTICAL rx/ry pair (w*p, h*p). CALayer.cornerRadius is a single
//    scalar: it cannot express rx != ry, nor four different corners. Those
//    cases need a real path, so they get a CAShapeLayer.
//  * `filter: blur(n)` maps to CALayer.filters — NOT backgroundFilters: CSS
//    `filter` blurs the element and its subtree, `backgroundFilters` blurs what
//    is painted behind it (that is CSS `backdrop-filter`).
//  * `box-shadow`: the engine's parser only ever stores an INSET shadow — see
//    style.cpp parseInsetBoxShadow, which `continue`s past every non-inset
//    layer and zeroes box_shadow_alpha. So an inset shadow is the only shadow
//    that reaches a node, and CALayer's shadow* properties (which cast
//    outwards) cannot draw it directly; it is drawn from a shadowPath ring.
//
// The radius resolution mirrors the engine's own rule — ui/view.cpp
// resolvedBorderRadii8 and ui/tree_render.cpp resolveNodeCircularRadii:
// percent → (w*p, h*p), pixel → (r, r), then the CSS 9.4 overlap scale-down so
// two radii on one side never sum past that side's length. It is restated here
// rather than shared because both engine helpers are file-local to raster
// translation units this target never links against.
// ---------------------------------------------------------------------------

struct ResolvedRadii {
	CGFloat rx[4];  // CSS corner order: top-left, top-right, bottom-right, bottom-left
	CGFloat ry[4];
	bool uniform;  // all four corners circular AND equal → layer.cornerRadius suffices
};

ResolvedRadii resolveRadii(const gea::embedded::ui::Node &node, CGFloat w, CGFloat h)
{
	ResolvedRadii out{};
	const double width = std::max(0.0, static_cast<double>(w));
	const double height = std::max(0.0, static_cast<double>(h));
	double rx[4]{};
	double ry[4]{};
	for (int i = 0; i < 4; ++i) {
		if (node.style.border_radius_percent[i] != gea::embedded::ui::kUnset) {
			const double p = static_cast<double>(node.style.border_radius_percent[i]) / 1000.0;
			rx[i] = std::max(0.0, width * p);
			ry[i] = std::max(0.0, height * p);
		} else {
			const double r = std::max(0, static_cast<int>(node.style.border_radius[i]));
			rx[i] = r;
			ry[i] = r;
		}
	}

	double scale = 1.0;
	const auto constrain = [&](double limit, double sum) {
		if (limit > 0.0 && sum > limit) scale = std::min(scale, limit / sum);
	};
	constrain(width, rx[0] + rx[1]);
	constrain(width, rx[3] + rx[2]);
	constrain(height, ry[0] + ry[3]);
	constrain(height, ry[1] + ry[2]);

	out.uniform = true;
	for (int i = 0; i < 4; ++i) {
		out.rx[i] = static_cast<CGFloat>(rx[i] * scale);
		out.ry[i] = static_cast<CGFloat>(ry[i] * scale);
		if (std::fabs(out.rx[i] - out.ry[i]) > 0.5) out.uniform = false;
		if (std::fabs(out.rx[i] - out.rx[0]) > 0.5) out.uniform = false;
		if (std::fabs(out.ry[i] - out.ry[0]) > 0.5) out.uniform = false;
	}
	return out;
}

// Rounded rect with per-corner ELLIPTICAL radii. CGPathAddArcToPoint only draws
// circular arcs, so each corner is the standard cubic approximation of a
// quarter ellipse (kappa = 4/3 * (sqrt(2) - 1)).
//
// `flipped` is the owning view's isFlipped: an unflipped NSView's layer has y
// growing upward, so CSS "top" is max-y; a flipped one (NSClipView and friends)
// has y growing downward and the top/bottom corner pairs swap.
CGPathRef createRoundedRectPath(CGRect rect, const CGFloat rxIn[4], const CGFloat ryIn[4], bool flipped)
{
	static const CGFloat kKappa = 0.5522847498307936;
	// Index by visual position in the layer's own coordinate space.
	const int upperLeft = flipped ? 3 : 0;
	const int upperRight = flipped ? 2 : 1;
	const int lowerRight = flipped ? 1 : 2;
	const int lowerLeft = flipped ? 0 : 3;
	const CGFloat x = CGRectGetMinX(rect);
	const CGFloat y = CGRectGetMinY(rect);
	const CGFloat w = CGRectGetWidth(rect);
	const CGFloat h = CGRectGetHeight(rect);
	const CGFloat ulx = rxIn[upperLeft], uly = ryIn[upperLeft];
	const CGFloat urx = rxIn[upperRight], ury = ryIn[upperRight];
	const CGFloat lrx = rxIn[lowerRight], lry = ryIn[lowerRight];
	const CGFloat llx = rxIn[lowerLeft], lly = ryIn[lowerLeft];

	CGMutablePathRef path = CGPathCreateMutable();
	CGPathMoveToPoint(path, NULL, x + llx, y);
	CGPathAddLineToPoint(path, NULL, x + w - lrx, y);
	CGPathAddCurveToPoint(path, NULL, x + w - lrx + kKappa * lrx, y, x + w, y + lry - kKappa * lry,
	                      x + w, y + lry);
	CGPathAddLineToPoint(path, NULL, x + w, y + h - ury);
	CGPathAddCurveToPoint(path, NULL, x + w, y + h - ury + kKappa * ury,
	                      x + w - urx + kKappa * urx, y + h, x + w - urx, y + h);
	CGPathAddLineToPoint(path, NULL, x + ulx, y + h);
	CGPathAddCurveToPoint(path, NULL, x + ulx - kKappa * ulx, y + h, x, y + h - uly + kKappa * uly,
	                      x, y + h - uly);
	CGPathAddLineToPoint(path, NULL, x, y + lly);
	CGPathAddCurveToPoint(path, NULL, x, y + lly - kKappa * lly, x + llx - kKappa * llx, y,
	                      x + llx, y);
	CGPathCloseSubpath(path);
	return path;
}

// Layers this file attaches to a view are cached on it (keyed by the address of
// one of the k*Key bytes below) so a sync pass that changes nothing allocates
// nothing.
CAShapeLayer *cachedShapeLayer(NSView *view, const void *key)
{
	CAShapeLayer *layer = objc_getAssociatedObject(view, key);
	if (!layer) {
		layer = [CAShapeLayer layer];
		// Sync passes run every frame; implicit CA animations would smear every
		// geometry change over a quarter second and lag the node tree.
		layer.actions = @{
			@"path" : [NSNull null],
			@"bounds" : [NSNull null],
			@"position" : [NSNull null],
			@"fillColor" : [NSNull null],
			@"strokeColor" : [NSNull null],
			@"shadowPath" : [NSNull null],
			@"shadowOpacity" : [NSNull null],
			@"hidden" : [NSNull null],
		};
		objc_setAssociatedObject(view, key, layer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	return layer;
}

void dropShapeLayer(NSView *view, const void *key)
{
	CAShapeLayer *layer = objc_getAssociatedObject(view, key);
	if (!layer) return;
	if (layer.superlayer) [layer removeFromSuperlayer];
	if (view.layer.mask == layer) view.layer.mask = nil;
	objc_setAssociatedObject(view, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Association keys — the ADDRESSES identify the slot, so these must not be
// `const` (identical const objects are mergeable, which would alias the slots).
char kShapeMaskKey;    // CAShapeLayer installed as view.layer.mask
char kShapeFillKey;    // CAShapeLayer painting bg + border when a mask can't be used
char kShapeStrokeKey;  // CAShapeLayer drawing the border along a non-rect shape
char kBorderBoxKey;    // CAShapeLayer whose own border draws a uniform border behind the subviews

// A layer this file paints for the view's own box (a border) goes behind the
// view's subviews and above its background fill: CSS paints an element's
// border under its content. Appended last, or drawn as the view layer's own
// borderWidth, it was composited over every subview, so a menu dropped out of
// a field showed the panel's border line through its items.
void placeBehindSubviews(NSView *view, CALayer *layer)
{
	CALayer *host = view.layer;
	NSArray<CALayer *> *layers = host.sublayers;
	NSUInteger firstSubview = layers.count;
	for (NSView *subview in view.subviews) {
		const NSUInteger at = subview.layer ? [layers indexOfObjectIdenticalTo:subview.layer] : NSNotFound;
		if (at != NSNotFound && at < firstSubview) firstSubview = at;
	}
	CALayer *fill = objc_getAssociatedObject(view, &kShapeFillKey);
	const NSUInteger fillAt = fill && fill != layer ? [layers indexOfObjectIdenticalTo:fill] : NSNotFound;
	const NSUInteger at = [layers indexOfObjectIdenticalTo:layer];
	if (at != NSNotFound && at < firstSubview && (fillAt == NSNotFound || at > fillAt)) return;
	if (firstSubview < layers.count) [host insertSublayer:layer below:layers[firstSubview]];
	else if (fillAt != NSNotFound) [host insertSublayer:layer above:fill];
	else [host addSublayer:layer];
}

CAShapeLayer *borderBoxLayer(NSView *view)
{
	CAShapeLayer *layer = cachedShapeLayer(view, &kBorderBoxKey);
	if (!layer.actions[@"borderWidth"]) {
		NSMutableDictionary *actions = [layer.actions mutableCopy] ?: [NSMutableDictionary dictionary];
		for (NSString *key in @[ @"borderWidth", @"borderColor", @"cornerRadius", @"frame" ]) actions[key] = [NSNull null];
		layer.actions = actions;
	}
	return layer;
}

// Runs after applyCornerRadius: the border box follows the view's bounds and
// uniform corner radius, and gives way where a shape layer took the border over.
void syncBorderBox(NSView *view)
{
	CAShapeLayer *box = objc_getAssociatedObject(view, &kBorderBoxKey);
	if (!box) return;
	if (objc_getAssociatedObject(view, &kShapeFillKey) || objc_getAssociatedObject(view, &kShapeStrokeKey)) {
		dropShapeLayer(view, &kBorderBoxKey);
		return;
	}
	box.frame = view.layer.bounds;
	if (box.cornerRadius != view.layer.cornerRadius) box.cornerRadius = view.layer.cornerRadius;
	placeBehindSubviews(view, box);
}
char kInsetShadowKey;  // CAShapeLayer casting the inset box-shadow

CGColorRef createStyleCGColor(gea::embedded::ui::style_color_t color, uint8_t alpha)
{
	CGColor *base = gea::macos::nativeToCGColor(color);
	if (alpha == 255) return base;
	CGColor *faded = CGColorCreateCopyWithAlpha(base, alpha / 255.0);
	CGColorRelease(base);
	return faded;
}

bool needsEdgeBorders(const gea::embedded::ui::ComputedStyle &style);

// border-radius. Uniform circular radii stay on layer.cornerRadius (the cheap
// path every already-correct app takes); elliptical or per-corner radii get a
// CAShapeLayer, because cornerRadius is one scalar and physically cannot say
// rx != ry — a `border-radius: 50%` on a 360x34 box is an ellipse, not a
// stadium, and rendered square before this.
void applyCornerRadius(NSView *view, const gea::embedded::ui::Node &node, CGFloat w, CGFloat h,
                       bool blurred)
{
	const ResolvedRadii radii = resolveRadii(node, w, h);
	// Dashed/dotted and per-side borders are applyEdgeBorders' strokes.
	const CGFloat borderWidth = needsEdgeBorders(node.style)
	    ? 0 : static_cast<CGFloat>(std::max(0, gea::embedded::ui::uniformBorderWidth(node.style)));

	if (radii.uniform) {
		dropShapeLayer(view, &kShapeMaskKey);
		dropShapeLayer(view, &kShapeFillKey);
		dropShapeLayer(view, &kShapeStrokeKey);
		if (view.layer.mask) view.layer.mask = nil;
		if (view.layer.cornerRadius != radii.rx[0]) view.layer.cornerRadius = radii.rx[0];
		const BOOL clips = view.layer.cornerRadius > 0 || node.style.overflow == 1;
		if (view.layer.masksToBounds != clips) view.layer.masksToBounds = clips;
		return;
	}

	view.layer.cornerRadius = 0;
	const CGRect bounds = CGRectMake(0, 0, w, h);
	const bool flipped = view.isFlipped;

	if (blurred) {
		// A `filter: blur()` halo extends far past the element's box (CSS blurs
		// the rendered element, then composites). A layer mask is applied to the
		// layer's FINAL composite, so masking to the shape would shear the halo
		// off at the element edge. Paint the shape into a sublayer instead and
		// leave the view's own layer unclipped.
		//
		// The fill path is inset by half the border width and stroked with the
		// full width, so the stroke's outer edge lands exactly on the border box
		// — CSS borders are drawn inside the box — and one layer covers both.
		dropShapeLayer(view, &kShapeMaskKey);
		dropShapeLayer(view, &kShapeStrokeKey);
		view.layer.mask = nil;
		CAShapeLayer *fill = cachedShapeLayer(view, &kShapeFillKey);
		if (fill.superlayer != view.layer) [view.layer insertSublayer:fill atIndex:0];
		fill.frame = bounds;
		const CGFloat inset = borderWidth * 0.5;
		CGFloat rx[4];
		CGFloat ry[4];
		for (int i = 0; i < 4; ++i) {
			rx[i] = std::max<CGFloat>(0, radii.rx[i] - inset);
			ry[i] = std::max<CGFloat>(0, radii.ry[i] - inset);
		}
		CGPathRef path = createRoundedRectPath(CGRectInset(bounds, inset, inset), rx, ry, flipped);
		fill.path = path;
		CGPathRelease(path);
		if (node.style.has_bg) {
			CGColorRef bg = createStyleCGColor(node.style.bg_color, node.style.bg_alpha);
			fill.fillColor = bg;
			CGColorRelease(bg);
		} else {
			fill.fillColor = nil;
		}
		if (borderWidth > 0) {
			CGColorRef bc = createStyleCGColor(node.style.border_color, node.style.border_alpha);
			fill.strokeColor = bc;
			CGColorRelease(bc);
			fill.lineWidth = borderWidth;
		} else {
			fill.strokeColor = nil;
			fill.lineWidth = 0;
		}
		// The shape layer now owns background and border; the view's layer must
		// not paint a rectangular one underneath it.
		view.layer.backgroundColor = nil;
		view.layer.borderWidth = 0;
		view.layer.masksToBounds = NO;
		return;
	}

	dropShapeLayer(view, &kShapeFillKey);
	CAShapeLayer *mask = cachedShapeLayer(view, &kShapeMaskKey);
	mask.frame = bounds;
	CGPathRef path = createRoundedRectPath(bounds, radii.rx, radii.ry, flipped);
	mask.path = path;
	CGPathRelease(path);
	mask.fillColor = CGColorGetConstantColor(kCGColorBlack);
	if (view.layer.mask != mask) view.layer.mask = mask;
	// The mask already clips this layer and its subviews to the shape.
	view.layer.masksToBounds = node.style.overflow == 1;

	// layer.borderWidth strokes the RECTANGULAR bounds; under the mask that
	// leaves a border on the straight edges and nothing on the curves. Stroke
	// the real shape instead, inset by half the width so it stays inside the
	// border box (and so the mask does not eat its outer half).
	if (borderWidth > 0) {
		view.layer.borderWidth = 0;
		CAShapeLayer *stroke = cachedShapeLayer(view, &kShapeStrokeKey);
		placeBehindSubviews(view, stroke);
		stroke.frame = bounds;
		const CGFloat inset = borderWidth * 0.5;
		CGFloat rx[4];
		CGFloat ry[4];
		for (int i = 0; i < 4; ++i) {
			rx[i] = std::max<CGFloat>(0, radii.rx[i] - inset);
			ry[i] = std::max<CGFloat>(0, radii.ry[i] - inset);
		}
		CGPathRef strokePath = createRoundedRectPath(CGRectInset(bounds, inset, inset), rx, ry, flipped);
		stroke.path = strokePath;
		CGPathRelease(strokePath);
		stroke.fillColor = nil;
		CGColorRef bc = createStyleCGColor(node.style.border_color, node.style.border_alpha);
		stroke.strokeColor = bc;
		CGColorRelease(bc);
		stroke.lineWidth = borderWidth;
	} else {
		dropShapeLayer(view, &kShapeStrokeKey);
	}
}

// CSS borders the layer's own uniform `borderWidth` cannot draw: dashed or
// dotted `border-style`, and per-side widths or colors (`border-bottom: 1px
// dashed #0a4a20`). Up to four CAShapeLayer strokes, one per side, or one
// stroke along the rounded border box when every side matches and a corner is
// rounded. applyViewStyle and applyCornerRadius leave the border to these.
char kBorderEdgeKeys[4];

bool needsEdgeBorders(const gea::embedded::ui::ComputedStyle &style)
{
	using namespace gea::embedded::ui;
	return hasBrokenBorderStyle(style) || hasSideBorder(style) || (hasAnyBorder(style) && borderColorsDiffer(style));
}

CAShapeLayer *edgeBorderLayer(NSView *view, int side)
{
	CAShapeLayer *layer = cachedShapeLayer(view, &kBorderEdgeKeys[side]);
	if (!layer.actions[@"lineWidth"]) {
		NSMutableDictionary *actions = [layer.actions mutableCopy] ?: [NSMutableDictionary dictionary];
		for (NSString *key in @[ @"lineWidth", @"lineDashPattern", @"lineDashPhase", @"lineCap", @"frame" ])
			actions[key] = [NSNull null];
		layer.actions = actions;
	}
	placeBehindSubviews(view, layer);
	return layer;
}

// Browser-like dash geometry for a stroke of `length` px drawn `width` px wide:
// dashed = dashes of 3x the width (at least 4px) with equal gaps, dotted =
// width-sized dots (round once they are 3px or more). The gap stretches so the
// stroke starts and ends on a dash, as Chrome does along each edge. `closed`
// strokes (a rounded border box) instead divide the perimeter evenly.
void applyDashPattern(CAShapeLayer *layer, int style, CGFloat width, CGFloat length, bool closed)
{
	using gea::embedded::ui::kBorderStyleDotted;
	layer.lineCap = kCALineCapButt;
	layer.lineDashPhase = 0;
	if (length <= 0 || width <= 0) { layer.lineDashPattern = nil; return; }
	const bool dotted = style == kBorderStyleDotted;
	const bool round = dotted && width >= 3;
	const CGFloat dash = dotted ? (round ? 0 : width) : std::max<CGFloat>(4, 3 * width);
	const CGFloat mark = dotted ? width : dash;  // painted length of one dash/dot
	const CGFloat gap = dotted ? width : dash;
	if (round) layer.lineCap = kCALineCapRound;
	CGFloat period;
	if (closed) {
		const CGFloat count = std::max<CGFloat>(1, std::round(length / (mark + gap)));
		period = length / count;
	} else {
		// Open edges: n marks with n-1 stretched gaps. Round dots are centred,
		// so the stroke passed in is already shortened by one dot diameter.
		const CGFloat span = round ? length : length - mark;
		const CGFloat count = std::floor(span / (mark + gap));
		if (count < 1) { layer.lineDashPattern = nil; return; }  // too short: one solid run
		period = span / count;
	}
	layer.lineDashPattern = @[ @(dash), @(std::max<CGFloat>(0.01, period - dash)) ];
}

// Perimeter of the rounded border box a closed stroke follows (Ramanujan's
// approximation for each quarter ellipse).
CGFloat roundedRectPerimeter(CGFloat w, CGFloat h, const CGFloat rx[4], const CGFloat ry[4])
{
	CGFloat total = 2 * (w + h);
	for (int i = 0; i < 4; ++i) {
		const CGFloat a = rx[i], b = ry[i];
		if (a <= 0 || b <= 0) continue;
		const CGFloat quarter = M_PI * (3 * (a + b) - std::sqrt((3 * a + b) * (a + 3 * b))) / 4;
		total += quarter - a - b;
	}
	return total;
}

void applyEdgeBorders(NSView *view, const gea::embedded::ui::Node &node, CGFloat w, CGFloat h)
{
	using namespace gea::embedded::ui;
	const ComputedStyle &style = node.style;
	if (!needsEdgeBorders(style) || w <= 0 || h <= 0) {
		for (int side = 0; side < 4; ++side) dropShapeLayer(view, &kBorderEdgeKeys[side]);
		return;
	}
	CGFloat widths[4];
	int styles[4];
	bool uniform = true;
	for (int side = 0; side < 4; ++side) {
		widths[side] = std::max(0, computedBorderWidth(style, side));
		styles[side] = borderSideStyle(style, side);
		if (styles[side] >= 1 && styles[side] <= 4) styles[side] = 0;  // relief draws flat here
		if (side > 0 && (widths[side] != widths[0] || styles[side] != styles[0] ||
		                 borderPaintColor(style, side) != borderPaintColor(style, 0) ||
		                 borderPaintAlpha(style, side) != borderPaintAlpha(style, 0))) uniform = false;
	}
	const ResolvedRadii radii = resolveRadii(node, w, h);
	bool rounded = false;
	for (int i = 0; i < 4; ++i) rounded |= radii.rx[i] > 0 && radii.ry[i] > 0;
	const bool flipped = view.isFlipped;
	const CGRect bounds = CGRectMake(0, 0, w, h);

	if (uniform && rounded) {
		// One stroke along the border box, inset by half the width so it stays
		// inside it (CSS borders paint inside the box).
		for (int side = 1; side < 4; ++side) dropShapeLayer(view, &kBorderEdgeKeys[side]);
		if (widths[0] <= 0) { dropShapeLayer(view, &kBorderEdgeKeys[0]); return; }
		CAShapeLayer *stroke = edgeBorderLayer(view, 0);
		stroke.frame = bounds;
		const CGFloat inset = widths[0] * 0.5;
		CGFloat rx[4], ry[4];
		for (int i = 0; i < 4; ++i) {
			rx[i] = std::max<CGFloat>(0, radii.rx[i] - inset);
			ry[i] = std::max<CGFloat>(0, radii.ry[i] - inset);
		}
		const CGRect rect = CGRectInset(bounds, inset, inset);
		CGPathRef path = createRoundedRectPath(rect, rx, ry, flipped);
		stroke.path = path;
		CGPathRelease(path);
		stroke.fillColor = nil;
		CGColorRef color = createStyleCGColor(borderPaintColor(style, 0), borderPaintAlpha(style, 0));
		stroke.strokeColor = color;
		CGColorRelease(color);
		stroke.lineWidth = widths[0];
		if (styles[0] == kBorderStyleDashed || styles[0] == kBorderStyleDotted)
			applyDashPattern(stroke, styles[0], widths[0], roundedRectPerimeter(rect.size.width, rect.size.height, rx, ry), true);
		else
			stroke.lineDashPattern = nil;
		return;
	}

	// One straight stroke per side. Top and bottom span the full width; left
	// and right run between them, so a corner is painted once.
	const auto layerY = [&](CGFloat cssY) { return flipped ? cssY : h - cssY; };
	for (int side = 0; side < 4; ++side) {
		const CGFloat width = widths[side];
		if (width <= 0) { dropShapeLayer(view, &kBorderEdgeKeys[side]); continue; }
		CGFloat x0, y0, x1, y1;
		const CGFloat half = width * 0.5;
		switch (side) {
		case 0: x0 = 0; x1 = w; y0 = y1 = half; break;
		case 2: x0 = 0; x1 = w; y0 = y1 = h - half; break;
		case 1: x0 = x1 = w - half; y0 = widths[0]; y1 = h - widths[2]; break;
		default: x0 = x1 = half; y0 = widths[0]; y1 = h - widths[2]; break;
		}
		const bool horizontal = side == 0 || side == 2;
		CGFloat length = horizontal ? x1 - x0 : y1 - y0;
		if (length <= 0) { dropShapeLayer(view, &kBorderEdgeKeys[side]); continue; }
		const int lineStyle = styles[side];
		// Round dots sit inside the edge: shorten the stroke by a dot diameter.
		if (lineStyle == kBorderStyleDotted && width >= 3 && length > width) {
			if (horizontal) { x0 += half; x1 -= half; } else { y0 += half; y1 -= half; }
			length -= width;
		}
		CAShapeLayer *stroke = edgeBorderLayer(view, side);
		stroke.frame = bounds;
		CGMutablePathRef path = CGPathCreateMutable();
		CGPathMoveToPoint(path, NULL, x0, layerY(y0));
		CGPathAddLineToPoint(path, NULL, x1, layerY(y1));
		stroke.path = path;
		CGPathRelease(path);
		stroke.fillColor = nil;
		CGColorRef color = createStyleCGColor(borderPaintColor(style, side), borderPaintAlpha(style, side));
		stroke.strokeColor = color;
		CGColorRelease(color);
		stroke.lineWidth = width;
		if (lineStyle == kBorderStyleDashed || lineStyle == kBorderStyleDotted)
			applyDashPattern(stroke, lineStyle, width, length, false);
		else {
			stroke.lineDashPattern = nil;
			stroke.lineCap = kCALineCapButt;
		}
	}
}

// filter: blur(<n>px). CALayer.filters applies Core Image to the layer AND its
// sublayers, which is CSS `filter`'s scope (the element plus its subtree).
// NSView refuses to route CIFilters into its backing layer unless
// layerUsesCoreImageFilters is set, and the halo is clipped unless the layer
// stops masking to its bounds.
void applyFilterBlur(NSView *view, const gea::embedded::ui::Node &node)
{
	const int radius = gea::embedded::ui::rstyle(node.style).filter_blur_radius;
	if (radius <= 0) {
		if (view.layer.filters != nil) view.layer.filters = nil;
		return;
	}
	if (!view.layerUsesCoreImageFilters) view.layerUsesCoreImageFilters = YES;
	view.layer.masksToBounds = NO;
	NSNumber *applied = [view.layer valueForKey:@"geaFilterBlurRadius"];
	if (applied && applied.intValue == radius && view.layer.filters.count == 1) return;
	CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
	if (!blur) return;
	[blur setDefaults];
	// CSS blur(<len>) is a Gaussian with standard deviation <len>, which is what
	// CIGaussianBlur's inputRadius is (it is the sigma, not the kernel extent).
	[blur setValue:@(static_cast<double>(radius)) forKey:@"inputRadius"];
	view.layer.filters = @[ blur ];
	[view.layer setValue:@(radius) forKey:@"geaFilterBlurRadius"];
}

// box-shadow. The engine's parser keeps only inset shadows (style.cpp
// parseInsetBoxShadow skips every non-inset layer and leaves box_shadow_alpha
// at 0), so an inset shadow is the only one a node can carry.
//
// CALayer's shadow casts OUTWARD from the layer's silhouette, so it cannot draw
// an inset shadow directly. The construction: a layer with no content at all
// whose shadowPath is (a rect well outside the box) MINUS (the box's own shape,
// moved by the offset and shrunk by the spread) — a ring whose shadow therefore
// falls INWARD — with masksToBounds clipping it to the element. shadowPath makes
// the shadow independent of the layer's (empty) contents, so nothing is painted;
// the subtraction is by opposite winding, see the path build below.
//
// Measured against the CSS model (sigma = blur/2, alpha, offset) on a
// `inset 0 8px 26px rgba(0,0,0,0.75)` probe: the rendered edge profile matched
// 255*(1 - a*Phi((offset-d)/sigma)) to within 3/255 at every depth d.
char kLinearGradientKey;      // CAGradientLayer showing CSS linear-gradient(...)
char kOutsetShadowLayersKey;  // NSMutableArray<CAShapeLayer *>, one per outset layer, CSS order
char kInsetShadowLayersKey;   // NSMutableArray<CAShapeLayer *>, one per inset layer, CSS order

struct BoxShadowSpec {
	CGFloat offsetX;
	CGFloat offsetY;
	CGFloat blur;
	CGFloat spread;
	gea::embedded::ui::style_color_t color;
	uint8_t alpha;
};

CAShapeLayer *newBoxShadowLayer()
{
	NSDictionary *noActions = @{
		@"path" : [NSNull null],
		@"bounds" : [NSNull null],
		@"position" : [NSNull null],
		@"frame" : [NSNull null],
		@"shadowPath" : [NSNull null],
		@"shadowColor" : [NSNull null],
		@"shadowOpacity" : [NSNull null],
		@"shadowRadius" : [NSNull null],
		@"shadowOffset" : [NSNull null],
		@"hidden" : [NSNull null],
	};
	CAShapeLayer *layer = [CAShapeLayer layer];
	layer.actions = noActions;
	layer.fillColor = nil;
	layer.strokeColor = nil;
	CAShapeLayer *clip = [CAShapeLayer layer];
	clip.actions = noActions;
	clip.fillColor = CGColorGetConstantColor(kCGColorBlack);
	layer.mask = clip;
	return layer;
}

// Returns `count` shadow layers for `key`, recreating the set when the count
// changed or a layer was detached; `reinsert` says the caller must place them.
NSMutableArray<CAShapeLayer *> *syncBoxShadowLayers(NSView *view, const void *key, NSUInteger count, bool &reinsert)
{
	NSMutableArray<CAShapeLayer *> *layers = objc_getAssociatedObject(view, key);
	reinsert = false;
	bool attached = layers.count == count;
	for (CAShapeLayer *layer in layers)
		if (layer.superlayer != view.layer) attached = false;
	if (attached) return layers;
	for (CAShapeLayer *layer in layers) [layer removeFromSuperlayer];
	if (count == 0) {
		objc_setAssociatedObject(view, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		return nil;
	}
	if (layers.count != count) {
		layers = [NSMutableArray arrayWithCapacity:count];
		for (NSUInteger i = 0; i < count; ++i) [layers addObject:newBoxShadowLayer()];
		objc_setAssociatedObject(view, key, layers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	reinsert = true;
	return layers;
}

void setBoxShadowAppearance(CAShapeLayer *layer, const BoxShadowSpec &spec)
{
	CGColorRef color = createStyleCGColor(spec.color, 255);
	if (!layer.shadowColor || !CGColorEqualToColor(layer.shadowColor, color)) layer.shadowColor = color;
	CGColorRelease(color);
	// CSS blur-radius is twice the Gaussian sigma; CALayer.shadowRadius is the sigma.
	layer.shadowRadius = spec.blur * 0.5;
	layer.shadowOpacity = spec.alpha / 255.0f;
}

// box-shadow, every layer. The engine keeps the first outset and first inset
// layer in RareStyle's primary slots and the rest in extra_box_shadows, in
// authored order; CSS paints the first layer of each kind on top.
//
// Outset: CALayer gives a layer one shadow, so each outset layer is its own
// content-less sublayer whose shadowPath is the box grown by the spread, masked
// to everything OUTSIDE the border box (CSS never paints an outset shadow under
// the element). They sit at the bottom of the view's sublayers.
//
// Inset: CALayer's shadow casts OUTWARD from the layer's silhouette, so it
// cannot draw an inset shadow directly. The construction: a layer with no
// content at all whose shadowPath is (a rect well outside the box) MINUS (the
// box's own shape, moved by the offset and shrunk by the spread) — a ring whose
// shadow therefore falls INWARD — masked to the element's rounded shape.
// shadowPath makes the shadow independent of the layer's (empty) contents, so
// nothing is painted; the subtraction is by opposite winding, see below.
//
// Measured against the CSS model (sigma = blur/2, alpha, offset) on a
// `inset 0 8px 26px rgba(0,0,0,0.75)` probe: the rendered edge profile matched
// 255*(1 - a*Phi((offset-d)/sigma)) to within 3/255 at every depth d.
void applyBoxShadow(NSView *view, const gea::embedded::ui::Node &node, CGFloat w, CGFloat h)
{
	const auto &rare = gea::embedded::ui::rstyle(node.style);
	const CGRect bounds = CGRectMake(0, 0, w, h);
	const bool flipped = view.isFlipped;
	const bool hasArea = w > 0 && h > 0;

	BoxShadowSpec outsets[1 + gea::embedded::ui::kExtraBoxShadowLayers];
	BoxShadowSpec insets[1 + gea::embedded::ui::kExtraBoxShadowLayers];
	NSUInteger outsetCount = 0;
	NSUInteger insetCount = 0;
	if (hasArea && rare.outset_shadow_alpha > 0) {
		outsets[outsetCount++] = {static_cast<CGFloat>(rare.outset_shadow_offset_x), static_cast<CGFloat>(rare.outset_shadow_offset_y),
		                          static_cast<CGFloat>(std::max<int>(0, rare.outset_shadow_blur_radius)), static_cast<CGFloat>(rare.outset_shadow_spread),
		                          rare.outset_shadow_color, rare.outset_shadow_alpha};
	}
	if (hasArea && rare.box_shadow_inset && rare.box_shadow_alpha > 0) {
		insets[insetCount++] = {static_cast<CGFloat>(rare.box_shadow_offset_x), static_cast<CGFloat>(rare.box_shadow_offset_y),
		                        static_cast<CGFloat>(std::max<int>(0, rare.box_shadow_blur_radius)), static_cast<CGFloat>(rare.box_shadow_spread),
		                        rare.box_shadow_color, rare.box_shadow_alpha};
	}
	for (int i = 0; hasArea && i < gea::embedded::ui::kExtraBoxShadowLayers; ++i) {
		const auto &layer = rare.extra_box_shadows[i];
		if (layer.alpha == 0) break;
		const BoxShadowSpec spec = {static_cast<CGFloat>(layer.offset_x), static_cast<CGFloat>(layer.offset_y),
		                            static_cast<CGFloat>(std::max<int>(0, layer.blur_radius)), static_cast<CGFloat>(layer.spread),
		                            layer.color, layer.alpha};
		if (layer.inset) insets[insetCount++] = spec;
		else outsets[outsetCount++] = spec;
	}

	// Shadows now live on sublayers; clear anything an older build put on the
	// view's own layer, and the old single inset layer.
	if (view.layer.shadowOpacity != 0.0f) {
		view.layer.shadowOpacity = 0.0f;
		view.layer.shadowPath = NULL;
	}
	dropShapeLayer(view, &kInsetShadowKey);

	const ResolvedRadii radii = resolveRadii(node, w, h);

	// 1. Outset drop shadows / glows.
	bool reinsert = false;
	NSMutableArray<CAShapeLayer *> *outsetLayers = syncBoxShadowLayers(view, &kOutsetShadowLayersKey, outsetCount, reinsert);
	if (reinsert) {
		// Inserting each at the bottom leaves the first CSS layer on top.
		for (CAShapeLayer *layer in outsetLayers) [view.layer insertSublayer:layer atIndex:0];
	}
	if (outsetCount > 0) {
		// The shadows spread past the box; the view's own clip would cut them.
		const bool clipsOverflow = node.style.overflow != 0 || node.style.overflow_x != 0 || node.style.overflow_y != 0;
		if (!clipsOverflow && view.layer.masksToBounds) view.layer.masksToBounds = NO;
	}
	for (NSUInteger i = 0; i < outsetCount; ++i) {
		const BoxShadowSpec &spec = outsets[i];
		CAShapeLayer *layer = outsetLayers[i];
		layer.frame = bounds;
		CGFloat rx[4];
		CGFloat ry[4];
		for (int c = 0; c < 4; ++c) {
			rx[c] = std::max<CGFloat>(0, radii.rx[c] + spec.spread);
			ry[c] = std::max<CGFloat>(0, radii.ry[c] + spec.spread);
		}
		const CGRect shape = CGRectInset(bounds, -spec.spread, -spec.spread);
		if (shape.size.width <= 0 || shape.size.height <= 0) {
			layer.shadowOpacity = 0.0f;
			continue;
		}
		CGPathRef shadowPath = createRoundedRectPath(shape, rx, ry, flipped);
		layer.shadowPath = shadowPath;
		CGPathRelease(shadowPath);
		layer.shadowOffset = CGSizeMake(spec.offsetX, flipped ? spec.offsetY : -spec.offsetY);
		setBoxShadowAppearance(layer, spec);
		// Mask: a rect covering the whole shadow, minus the border box (even-odd).
		CAShapeLayer *clip = static_cast<CAShapeLayer *>(layer.mask);
		const CGFloat reach = spec.blur * 3 + std::fabs(spec.offsetX) + std::fabs(spec.offsetY) + std::fabs(spec.spread) + 8;
		clip.frame = bounds;
		CGMutablePathRef outside = CGPathCreateMutable();
		CGPathAddRect(outside, NULL, CGRectInset(bounds, -reach, -reach));
		CGPathRef box = createRoundedRectPath(bounds, radii.rx, radii.ry, flipped);
		CGPathAddPath(outside, NULL, box);
		CGPathRelease(box);
		clip.fillRule = kCAFillRuleEvenOdd;
		clip.path = outside;
		CGPathRelease(outside);
	}

	// 2. Inset shadows / edge highlights, above the background and linear
	// gradient, below the borders and children.
	NSMutableArray<CAShapeLayer *> *insetLayers = syncBoxShadowLayers(view, &kInsetShadowLayersKey, insetCount, reinsert);
	// CSS draws inset shadows inside the PADDING box: the border box minus each
	// side's border width, corner radii shrunk by the adjacent borders (the
	// rasterizer's insetShadowClip). Using the border box put a 1px top
	// highlight under the 1px border, which then painted over it.
	int border[4];  // top, right, bottom, left
	for (int side = 0; side < 4; ++side) border[side] = std::max(0, gea::embedded::ui::computedBorderWidth(node.style, side));
	const CGFloat padW = std::max<CGFloat>(0, w - border[3] - border[1]);
	const CGFloat padH = std::max<CGFloat>(0, h - border[0] - border[2]);
	const CGRect padding = CGRectMake(border[3], flipped ? border[0] : border[2], padW, padH);
	CGFloat padRx[4];
	CGFloat padRy[4];
	for (int c = 0; c < 4; ++c) {
		padRx[c] = std::max<CGFloat>(0, radii.rx[c] - border[(c == 0 || c == 3) ? 3 : 1]);
		padRy[c] = std::max<CGFloat>(0, radii.ry[c] - border[c < 2 ? 0 : 2]);
	}
	if (reinsert) {
		CALayer *grad = objc_getAssociatedObject(view, &kLinearGradientKey);
		const bool aboveGrad = grad && grad.superlayer == view.layer;
		// Each insert lands directly above the anchor, so iterating in CSS order
		// leaves the first layer on top.
		for (CAShapeLayer *layer in insetLayers) {
			if (aboveGrad) [view.layer insertSublayer:layer above:grad];
			else [view.layer insertSublayer:layer atIndex:static_cast<unsigned>(outsetCount)];
		}
	}
	for (NSUInteger i = 0; i < insetCount; ++i) {
		const BoxShadowSpec &spec = insets[i];
		CAShapeLayer *layer = insetLayers[i];
		layer.frame = bounds;
		// The ring's shadow also covers the ring itself, i.e. the corners of the
		// bounds outside a rounded shape, so clip to the element's own shape:
		// a white inset highlight on a round knob otherwise paints a square.
		CAShapeLayer *clip = static_cast<CAShapeLayer *>(layer.mask);
		clip.frame = bounds;
		clip.fillRule = kCAFillRuleNonZero;
		CGPathRef clipPath = createRoundedRectPath(padding, padRx, padRy, flipped);
		clip.path = clipPath;
		CGPathRelease(clipPath);

		// The shadow-casting hole: the padding box shrunk by the spread and moved
		// by the CSS offset. AppKit's y grows upward on an unflipped view, so a
		// positive CSS offsetY (downward) is a negative dy here.
		const CGFloat dy = flipped ? spec.offsetY : -spec.offsetY;
		CGRect hole = CGRectInset(padding, spec.spread, spec.spread);
		hole = CGRectOffset(hole, spec.offsetX, dy);
		CGFloat rx[4];
		CGFloat ry[4];
		for (int c = 0; c < 4; ++c) {
			rx[c] = std::max<CGFloat>(0, padRx[c] - spec.spread);
			ry[c] = std::max<CGFloat>(0, padRy[c] - spec.spread);
		}
		const CGFloat margin = spec.blur * 3 + std::fabs(spec.offsetX) + std::fabs(spec.offsetY) + std::fabs(spec.spread) + 8;
		// CALayer fills shadowPath with the NON-ZERO winding rule, so the hole only
		// survives if it winds opposite to the outer rect. createRoundedRectPath
		// runs counter-clockwise, so the outer rect is emitted clockwise by hand —
		// CGPathAddRect would wind the same way and blanket the whole view in
		// shadow (measured: a 0.75-alpha inset shadow flooded the entire element).
		const CGRect outer = CGRectInset(bounds, -margin, -margin);
		CGMutablePathRef ring = CGPathCreateMutable();
		CGPathMoveToPoint(ring, NULL, CGRectGetMinX(outer), CGRectGetMinY(outer));
		CGPathAddLineToPoint(ring, NULL, CGRectGetMinX(outer), CGRectGetMaxY(outer));
		CGPathAddLineToPoint(ring, NULL, CGRectGetMaxX(outer), CGRectGetMaxY(outer));
		CGPathAddLineToPoint(ring, NULL, CGRectGetMaxX(outer), CGRectGetMinY(outer));
		CGPathCloseSubpath(ring);
		if (hole.size.width > 0 && hole.size.height > 0) {
			CGPathRef inner = createRoundedRectPath(hole, rx, ry, flipped);
			CGPathAddPath(ring, NULL, inner);
			CGPathRelease(inner);
		}
		layer.shadowPath = ring;
		CGPathRelease(ring);
		layer.shadowOffset = CGSizeZero;  // already folded into the hole's position
		setBoxShadowAppearance(layer, spec);
	}
}

// CSS `background-image: radial-gradient(...)`, with `background-size` tiling,
// `background-position` and `background-repeat` — e.g. a dot field:
//   background: radial-gradient(circle, #03140a 1px, transparent 1.4px) 0 0 / 14px 14px, #000;
// The engine has already parsed the layer into RareStyle (stops in permille of
// the radius, or absolute centi-px with kRadialGradientPxStops) and resolves
// the placement per layer (StyleValues::backgroundPlacement); this only
// rasterises it. One tile is drawn with CoreGraphics at the backing scale and
// cached by its parameters, the tiles are composed into one bitmap for the
// painting area, and that bitmap is the contents of a sublayer sitting above
// the background colour (view.layer.backgroundColor) and below the inset
// shadow, borders and children — the CSS paint order. The composed bitmap is
// rebuilt only when its key (gradient, placement, area, scale) changes.
char kBackgroundImageKey;     // CALayer showing the composed background image
char kBackgroundImageTagKey;  // NSString key of what that layer currently shows
char kSvgContentKey;          // CALayer showing rasterized inline <svg>

void unpackStyleColor(gea::embedded::ui::style_color_t color, uint8_t alpha, CGFloat out[4])
{
	int r, g, b, a;
	gea::framework::graphics::pixel::unpackNative8(color, &r, &g, &b, &a);
	out[0] = r / 255.0;
	out[1] = g / 255.0;
	out[2] = b / 255.0;
	out[3] = alpha / 255.0;
}

CGImageRef createRadialGradientTile(const gea::embedded::ui::RareStyle &r, int tileW, int tileH, CGFloat scale)
{
	using namespace gea::embedded::ui;
	const size_t pw = static_cast<size_t>(std::ceil(tileW * scale));
	const size_t ph = static_cast<size_t>(std::ceil(tileH * scale));
	if (pw == 0 || ph == 0 || pw > 8192 || ph > 8192) return nullptr;
	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb,
	                                         kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	if (!ctx) { CGColorSpaceRelease(srgb); return nullptr; }

	// CSS interpolates gradient colours premultiplied (so `#03140a` fading to
	// `transparent` keeps its hue); CGGradient interpolates straight colour.
	// Sample the premultiplied ramp and hand CG the unpremultiplied samples.
	CGFloat from[4], to[4];
	unpackStyleColor(r.bg_radial_gradient_from_color, r.bg_radial_gradient_from_alpha, from);
	unpackStyleColor(r.bg_radial_gradient_to_color, r.bg_radial_gradient_to_alpha, to);
	constexpr int kSamples = 17;
	CGFloat components[kSamples * 4];
	CGFloat locations[kSamples];
	for (int i = 0; i < kSamples; ++i) {
		const CGFloat t = static_cast<CGFloat>(i) / (kSamples - 1);
		const CGFloat a = from[3] + (to[3] - from[3]) * t;
		for (int c = 0; c < 3; ++c) {
			const CGFloat premultiplied = from[c] * from[3] + (to[c] * to[3] - from[c] * from[3]) * t;
			components[i * 4 + c] = a > 0 ? std::min<CGFloat>(1, premultiplied / a) : 0;
		}
		components[i * 4 + 3] = a;
		locations[i] = t;
	}
	CGGradientRef gradient = CGGradientCreateWithColorComponents(srgb, components, locations, kSamples);

	// Draw in CSS px with y growing downward, so the tile's first row is its top.
	CGContextScaleCTM(ctx, scale, scale);
	CGContextTranslateCTM(ctx, 0, tileH);
	CGContextScaleCTM(ctx, 1, -1);
	const CGFloat cx = tileW * r.bg_radial_gradient_cx / 1000.0;
	const CGFloat cy = tileH * r.bg_radial_gradient_cy / 1000.0;
	CGFloat startRadius, endRadius, aspect;
	if (r.bg_radial_gradient_units & kRadialGradientPxStops) {
		// Absolute stops: distances from the centre along the x radius.
		startRadius = r.bg_radial_gradient_from_stop / 100.0;
		endRadius = r.bg_radial_gradient_stop / 100.0;
		aspect = (r.bg_radial_gradient_units & kRadialGradientCircle) || r.bg_radial_gradient_rx <= 0
		    ? 1.0 : (static_cast<CGFloat>(tileH) * r.bg_radial_gradient_ry) / (static_cast<CGFloat>(tileW) * r.bg_radial_gradient_rx);
	} else {
		// Radius-relative stops, radii as the engine rasteriser derives them.
		const CGFloat radiusX = std::max<CGFloat>(1, tileW * r.bg_radial_gradient_rx / 1000.0);
		const CGFloat radiusY = std::max<CGFloat>(1, tileH * r.bg_radial_gradient_ry / 1000.0);
		startRadius = radiusX * std::min<int>(r.bg_radial_gradient_from_stop, r.bg_radial_gradient_stop) / 1000.0;
		endRadius = radiusX * r.bg_radial_gradient_stop / 1000.0;
		aspect = radiusY / radiusX;
	}
	endRadius = std::max<CGFloat>(endRadius, startRadius + 0.001);
	CGContextTranslateCTM(ctx, cx, cy);
	CGContextScaleCTM(ctx, 1, std::max<CGFloat>(aspect, 0.001));
	CGContextDrawRadialGradient(ctx, gradient, CGPointZero, startRadius, CGPointZero, endRadius,
	                            kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
	CGGradientRelease(gradient);
	CGImageRef image = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	CGColorSpaceRelease(srgb);
	return image;
}

// The image a CSS `url(...)` names, decoded once per URL. The build inlines
// every image a stylesheet references as a data: URL (Vite library mode), so
// that is the form decoded here, base64 or percent-encoded; any other URL is
// read as a file relative to the bundle's resources. Nil when the image
// cannot be read or decoded.
CGImageRef cssUrlImage(gea::embedded::ui::CssAtomId atom)
{
	static NSMutableDictionary<NSNumber *, id> *images = [NSMutableDictionary dictionary];
	if (atom == gea::embedded::ui::kInvalidCssAtom) return nullptr;
	if (id cached = images[@(atom)]) return cached == [NSNull null] ? nullptr : (__bridge CGImageRef)cached;
	NSString *url = [NSString stringWithUTF8String:gea::embedded::ui::cssAtomText(atom)] ?: @"";
	NSData *data = nil;
	if ([url.lowercaseString hasPrefix:@"data:"]) {
		const NSRange comma = [url rangeOfString:@","];
		if (comma.location != NSNotFound) {
			NSString *meta = [url substringToIndex:comma.location].lowercaseString;
			NSString *payload = [url substringFromIndex:comma.location + 1];
			if ([meta hasSuffix:@";base64"])
				data = [[NSData alloc] initWithBase64EncodedString:payload.stringByRemovingPercentEncoding ?: payload
				                                           options:NSDataBase64DecodingIgnoreUnknownCharacters];
			else
				data = [payload.stringByRemovingPercentEncoding ?: payload dataUsingEncoding:NSUTF8StringEncoding];
		}
	} else {
		NSString *name = [url componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]].firstObject;
		NSString *resources = NSBundle.mainBundle.resourcePath;
		if (name.length && resources) data = [NSData dataWithContentsOfFile:[resources stringByAppendingPathComponent:name]];
	}
	CGImageRef image = nullptr;
	if (data.length) {
		// ImageIO keeps a bitmap's full pixel size; NSImage covers what it does
		// not decode (SVG, drawn at its intrinsic size).
		if (CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr)) {
			if (CGImageSourceGetCount(source) > 0) image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
			CFRelease(source);
		}
		if (!image) {
			NSImage *decoded = [[NSImage alloc] initWithData:data];
			NSRect rect = NSMakeRect(0, 0, decoded.size.width, decoded.size.height);
			if (CGImageRef drawn = [decoded CGImageForProposedRect:&rect context:nil hints:nil]) image = CGImageRetain(drawn);
		}
	}
	images[@(atom)] = image ? (__bridge_transfer id)image : [NSNull null];
	return image;
}

// Tiles are shared across views (a dot field and a chart grid reuse theirs
// every frame); the key is everything the tile's pixels depend on.
CGImageRef cachedRadialGradientTile(const gea::embedded::ui::RareStyle &r, int tileW, int tileH, CGFloat scale)
{
	static NSCache<NSString *, id> *tiles = [] {
		NSCache *cache = [[NSCache alloc] init];
		cache.countLimit = 64;
		return cache;
	}();
	NSString *key = [NSString stringWithFormat:@"%x/%u>%x/%u|%u-%u|%u|%d,%d,%d,%d|%dx%d@%.2f",
	    static_cast<unsigned>(r.bg_radial_gradient_from_color), r.bg_radial_gradient_from_alpha,
	    static_cast<unsigned>(r.bg_radial_gradient_to_color), r.bg_radial_gradient_to_alpha,
	    r.bg_radial_gradient_from_stop, r.bg_radial_gradient_stop, r.bg_radial_gradient_units,
	    r.bg_radial_gradient_cx, r.bg_radial_gradient_cy, r.bg_radial_gradient_rx, r.bg_radial_gradient_ry,
	    tileW, tileH, scale];
	id cached = [tiles objectForKey:key];
	if (cached) return (__bridge CGImageRef)cached;
	CGImageRef tile = createRadialGradientTile(r, tileW, tileH, scale);
	if (!tile) return nullptr;
	[tiles setObject:(__bridge_transfer id)tile forKey:key];
	return (__bridge CGImageRef)[tiles objectForKey:key];
}

void dropLinearGradient(NSView *view)
{
	CALayer *layer = objc_getAssociatedObject(view, &kLinearGradientKey);
	if (!layer) return;
	[layer removeFromSuperlayer];
	objc_setAssociatedObject(view, &kLinearGradientKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void applyLinearGradient(NSView *view, const gea::embedded::ui::Node &node, int w, int h)
{
	using namespace gea::embedded::ui;
	if (!node.style.bg_fill || w <= 0 || h <= 0 || [view isKindOfClass:[NSVisualEffectView class]]) {
		dropLinearGradient(view);
		return;
	}
	const RareStyle &r = rstyle(node.style);
	CAGradientLayer *grad = objc_getAssociatedObject(view, &kLinearGradientKey);
	if (!grad) {
		grad = [CAGradientLayer layer];
		grad.actions = @{
			@"bounds" : [NSNull null],
			@"position" : [NSNull null],
			@"frame" : [NSNull null],
			@"colors" : [NSNull null],
			@"locations" : [NSNull null],
			@"startPoint" : [NSNull null],
			@"endPoint" : [NSNull null],
			@"cornerRadius" : [NSNull null],
		};
		objc_setAssociatedObject(view, &kLinearGradientKey, grad, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	CALayer *fill = objc_getAssociatedObject(view, &kShapeFillKey);
	const bool fillBelow = fill && fill.superlayer == view.layer;
	NSArray<CALayer *> *sublayers = view.layer.sublayers;
	const NSUInteger want = fillBelow ? [sublayers indexOfObject:fill] + 1 : 0;
	if (grad.superlayer != view.layer || want >= sublayers.count || sublayers[want] != grad) {
		[grad removeFromSuperlayer];
		if (fillBelow) [view.layer insertSublayer:grad above:fill];
		else [view.layer insertSublayer:grad atIndex:0];
	}
	const CGRect frame = CGRectMake(0, 0, w, h);
	if (!CGRectEqualToRect(grad.frame, frame)) grad.frame = frame;
	const CGFloat cornerRadius = view.layer.cornerRadius;
	if (grad.cornerRadius != cornerRadius) grad.cornerRadius = cornerRadius;
	if (!grad.masksToBounds) grad.masksToBounds = YES;

	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGFloat from[4], mid[4], to[4];
	unpackStyleColor(r.bg_gradient_from_color, r.bg_gradient_from_alpha, from);
	unpackStyleColor(r.bg_gradient_to_color, r.bg_gradient_to_alpha, to);
	CGColorRef cFrom = CGColorCreate(srgb, from);
	CGColorRef cTo = CGColorCreate(srgb, to);
	const CGFloat toLoc = std::clamp(r.bg_gradient_to_stop / 1000.0, 0.0, 1.0);
	if (r.bg_gradient_has_mid) {
		unpackStyleColor(r.bg_gradient_mid_color, r.bg_gradient_mid_alpha, mid);
		CGColorRef cMid = CGColorCreate(srgb, mid);
		const CGFloat midLoc = std::clamp(r.bg_gradient_mid_stop / 1000.0, 0.0, toLoc);
		grad.colors = @[ (__bridge id)cFrom, (__bridge id)cMid, (__bridge id)cTo ];
		grad.locations = @[ @(0.0), @(midLoc), @(toLoc) ];
		CGColorRelease(cMid);
	} else {
		grad.colors = @[ (__bridge id)cFrom, (__bridge id)cTo ];
		grad.locations = @[ @(0.0), @(toLoc) ];
	}
	CGColorRelease(cFrom);
	CGColorRelease(cTo);
	CGColorSpaceRelease(srgb);

	const double rad = (r.bg_gradient_angle / 10.0) * (M_PI / 180.0);
	const CGFloat dx = static_cast<CGFloat>(std::sin(rad));
	const CGFloat dyCss = static_cast<CGFloat>(-std::cos(rad));
	const CGFloat dy = grad.contentsAreFlipped ? dyCss : -dyCss;
	grad.startPoint = CGPointMake(0.5 - dx * 0.5, 0.5 - dy * 0.5);
	grad.endPoint = CGPointMake(0.5 + dx * 0.5, 0.5 + dy * 0.5);
}

#if GEA_UI_SVG
void dropSvgContent(NSView *view)
{
	CALayer *layer = objc_getAssociatedObject(view, &kSvgContentKey);
	if (!layer) return;
	[layer removeFromSuperlayer];
	objc_setAssociatedObject(view, &kSvgContentKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

}  // namespace
}  // namespace gea::macos
// Shows a rasterized <svg>. Whether the layer's contents are flipped depends on
// the layer hierarchy it sits in, which a newly added layer is not part of yet,
// so the orientation is decided when the layer draws, not when the image is set.
// Deciding it up front drew every new icon upside down for one frame.
@interface GeaSvgLayer : CALayer
@property(nonatomic) CGImageRef image;
@end
@implementation GeaSvgLayer
- (void)setImage:(CGImageRef)image
{
	if (image == _image) return;
	CGImageRetain(image);
	CGImageRelease(_image);
	_image = image;
	[self setNeedsDisplay];
}
- (void)dealloc
{
	CGImageRelease(_image);
}
- (void)drawInContext:(CGContextRef)ctx
{
	if (!_image) return;
	const CGRect bounds = self.bounds;
	if (self.contentsAreFlipped) {
		CGContextTranslateCTM(ctx, 0, bounds.size.height);
		CGContextScaleCTM(ctx, 1, -1);
	}
	CGContextDrawImage(ctx, bounds, _image);
}
@end
namespace gea::macos {
namespace {
void applySvgContent(NSView *view, const gea::embedded::ui::Node &node, int nodeId, int w, int h)
{
	using namespace gea::embedded::ui;
	if (!svg::isRoot(node) || w <= 0 || h <= 0) {
		dropSvgContent(view);
		return;
	}
	svg::ensureScene(node);
	CGFloat scale = view.window.backingScaleFactor;
	if (scale <= 0) scale = NSScreen.mainScreen.backingScaleFactor;
	if (scale <= 0) scale = 2;

	const size_t pw = static_cast<size_t>(std::ceil(w * scale));
	const size_t ph = static_cast<size_t>(std::ceil(h * scale));
	if (pw == 0 || ph == 0 || pw > 8192 || ph > 8192) {
		dropSvgContent(view);
		return;
	}
	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb,
	                                         static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) | kCGBitmapByteOrder32Big);
	if (!ctx) { CGColorSpaceRelease(srgb); return; }
	// Flip to SVG's top-left origin in logical px.
	CGContextTranslateCTM(ctx, 0, static_cast<CGFloat>(ph));
	CGContextScaleCTM(ctx, scale, -scale);

	struct DrawCtx { CGContextRef cg; };
	DrawCtx dctx{ctx};
	svg::visitScene(nodeId, [](void *user, const svg::ScenePaint &paint) {
		CGContextRef cg = static_cast<DrawCtx *>(user)->cg;
		CGFloat rgba[4];
		unpackStyleColor(paint.color, static_cast<uint8_t>(std::clamp(paint.alpha, 0.0f, 1.0f) * 255.0f + 0.5f), rgba);
		if (paint.text) {
			NSString *str = [NSString stringWithUTF8String:paint.text];
			if (str.length > 0) {
				NSGraphicsContext *prev = [NSGraphicsContext currentContext];
				[NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithCGContext:cg flipped:YES]];
				NSFont *font = [NSFont monospacedSystemFontOfSize:std::max(6, paint.fontSizePx) weight:NSFontWeightMedium];
				NSColor *color = [NSColor colorWithSRGBRed:rgba[0] green:rgba[1] blue:rgba[2] alpha:rgba[3]];
				NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: color };
				[str drawAtPoint:NSMakePoint(paint.textX, paint.textY) withAttributes:attrs];
				[NSGraphicsContext setCurrentContext:prev];
			}
			return;
		}
		if (!paint.geometry || paint.geometry->empty()) return;
		CGMutablePathRef path = CGPathCreateMutable();
		for (std::size_t ci = 0; ci < paint.geometry->contours.size(); ++ci) {
			const auto &c = paint.geometry->contours[ci];
			if (c.empty()) continue;
			CGPathMoveToPoint(path, nullptr, c[0].x, c[0].y);
			for (std::size_t pi = 1; pi < c.size(); ++pi) CGPathAddLineToPoint(path, nullptr, c[pi].x, c[pi].y);
			if (ci < paint.geometry->closed.size() && paint.geometry->closed[ci]) CGPathCloseSubpath(path);
		}
		CGContextAddPath(cg, path);
		if (!paint.stroke) {
			CGContextSetRGBFillColor(cg, rgba[0], rgba[1], rgba[2], rgba[3]);
			if (paint.evenOdd) CGContextEOFillPath(cg);
			else CGContextFillPath(cg);
		} else {
			CGContextSetRGBStrokeColor(cg, rgba[0], rgba[1], rgba[2], rgba[3]);
			CGContextSetLineWidth(cg, paint.stroke->width);
			CGLineCap cap = kCGLineCapButt;
			if (paint.stroke->cap == svg::LineCap::Round) cap = kCGLineCapRound;
			else if (paint.stroke->cap == svg::LineCap::Square) cap = kCGLineCapSquare;
			CGContextSetLineCap(cg, cap);
			CGLineJoin join = kCGLineJoinMiter;
			if (paint.stroke->join == svg::LineJoin::Round) join = kCGLineJoinRound;
			else if (paint.stroke->join == svg::LineJoin::Bevel) join = kCGLineJoinBevel;
			CGContextSetLineJoin(cg, join);
			CGContextSetMiterLimit(cg, paint.stroke->miterLimit);
			CGContextStrokePath(cg);
		}
		CGPathRelease(path);
	}, &dctx);

	CGImageRef image = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	CGColorSpaceRelease(srgb);
	if (!image) return;

	GeaSvgLayer *layer = objc_getAssociatedObject(view, &kSvgContentKey);
	if (!layer) {
		layer = [GeaSvgLayer layer];
		layer.actions = @{
			@"contents" : [NSNull null],
			@"bounds" : [NSNull null],
			@"position" : [NSNull null],
			@"frame" : [NSNull null],
			@"transform" : [NSNull null],
		};
		objc_setAssociatedObject(view, &kSvgContentKey, layer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	if (layer.superlayer != view.layer) [view.layer addSublayer:layer];
	const CGRect frame = CGRectMake(0, 0, w, h);
	if (!CGRectEqualToRect(layer.frame, frame)) layer.frame = frame;
	if (layer.contentsScale != scale) layer.contentsScale = scale;
	layer.image = image;
	CGImageRelease(image);
}
#endif

// CSS mix-blend-mode (engine BlendMode order) as the Core Image compositing
// filter that blends the view's layer with what is already drawn behind it.
NSString *coreImageBlendFilter(int mode)
{
	static NSString *const kFilters[] = {nil, @"CIMultiplyBlendMode", @"CIScreenBlendMode", @"CIOverlayBlendMode",
	    @"CIDarkenBlendMode", @"CILightenBlendMode", @"CIColorDodgeBlendMode", @"CIColorBurnBlendMode",
	    @"CIHardLightBlendMode", @"CISoftLightBlendMode", @"CIDifferenceBlendMode", @"CIExclusionBlendMode",
	    @"CIHueBlendMode", @"CISaturationBlendMode", @"CIColorBlendMode", @"CILuminosityBlendMode", @"CIAdditionCompositing"};
	return mode > 0 && mode < static_cast<int>(sizeof(kFilters) / sizeof(kFilters[0])) ? kFilters[mode] : nil;
}

char kBlendModeKey;  // NSNumber: the mix-blend-mode the view's filter was made for
void applyMixBlendMode(NSView *view, int mode)
{
	NSNumber *current = objc_getAssociatedObject(view, &kBlendModeKey);
	if ((current ? current.intValue : 0) == mode) return;
	NSString *name = coreImageBlendFilter(mode);
	CIFilter *filter = name ? [CIFilter filterWithName:name] : nil;
	view.compositingFilter = filter;
	view.layer.compositingFilter = filter;
	objc_setAssociatedObject(view, &kBlendModeKey, mode ? @(mode) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void dropBackgroundImage(NSView *view)
{
	CALayer *layer = objc_getAssociatedObject(view, &kBackgroundImageKey);
	if (!layer) return;
	[layer removeFromSuperlayer];
	objc_setAssociatedObject(view, &kBackgroundImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void applyBackgroundImage(NSView *view, const gea::embedded::ui::Node &node, int w, int h)
{
	using namespace gea::embedded::ui;
	const RareStyle &r = rstyle(node.style);
	// The composed layer paints one image layer: the radial gradient, or else
	// a `url(...)` image. (A node with both shows the gradient only.)
	const bool radial = r.bg_radial_gradient != 0;
	CGImageRef urlImage = radial ? nullptr : cssUrlImage(r.bg_url);
	if ((!radial && !urlImage) || w <= 0 || h <= 0 || [view isKindOfClass:[NSVisualEffectView class]]) {
		dropBackgroundImage(view);
		return;
	}
	const Tree &tree = Tree::instance();
	const std::ptrdiff_t index = &node - tree.nodes();
	const int nodeId = index >= 0 && index < tree.nodeCount() ? static_cast<int>(index) : -1;
	const int layerIndex = radial ? r.bg_radial_gradient_layer : r.bg_url_layer;
	// Everything below is in CSS px relative to the border box, y downward.
	const BackgroundPlacement p = StyleValues::backgroundPlacement(node.style, nodeId, layerIndex, 0, 0, w, h);
	int clipX = 0, clipY = 0, clipW = w, clipH = h;
	const int clip = StyleValues::backgroundClip(node.style, layerIndex);
	if (clip == 1 || clip == 2) {
		int inset[4];
		for (int i = 0; i < 4; ++i)
			inset[i] = computedBorderWidth(node.style, i) + (clip == 2 ? std::max<int>(0, node.style.padding[i]) : 0);
		clipX += inset[3]; clipY += inset[0];
		clipW -= inset[1] + inset[3]; clipH -= inset[0] + inset[2];
	}
	if (p.width <= 0 || p.height <= 0 || clipW <= 0 || clipH <= 0) {
		dropBackgroundImage(view);
		return;
	}

	CGFloat scale = view.window.backingScaleFactor;
	if (scale <= 0) scale = NSScreen.mainScreen.backingScaleFactor;
	if (scale <= 0) scale = 2;

	CALayer *layer = objc_getAssociatedObject(view, &kBackgroundImageKey);
	if (!layer) {
		layer = [CALayer layer];
		layer.actions = @{
			@"contents" : [NSNull null],
			@"bounds" : [NSNull null],
			@"position" : [NSNull null],
			@"frame" : [NSNull null],
			@"transform" : [NSNull null],
			@"hidden" : [NSNull null],
		};
		layer.contentsGravity = kCAGravityResize;
		objc_setAssociatedObject(view, &kBackgroundImageKey, layer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	// Above a shape layer that paints the background colour (applyCornerRadius'
	// blurred path), else the bottom-most sublayer: under the inset shadow,
	// the border strokes and every child view.
	CALayer *fill = objc_getAssociatedObject(view, &kShapeFillKey);
	const bool fillBelow = fill && fill.superlayer == view.layer;
	NSArray<CALayer *> *sublayers = view.layer.sublayers;
	const NSUInteger want = fillBelow ? [sublayers indexOfObject:fill] + 1 : 0;
	if (layer.superlayer != view.layer || want >= sublayers.count || sublayers[want] != layer) {
		[layer removeFromSuperlayer];
		if (fillBelow) [view.layer insertSublayer:layer above:fill];
		else [view.layer insertSublayer:layer atIndex:0];
	}
	const bool flipped = view.isFlipped;
	const CGRect frame = CGRectMake(clipX, flipped ? clipY : h - clipY - clipH, clipW, clipH);
	if (!CGRectEqualToRect(layer.frame, frame)) layer.frame = frame;
	if (layer.contentsScale != scale) layer.contentsScale = scale;
	// The bitmap's first row is the area's top. A layer whose ancestors flip
	// geometry renders its contents flipped; undo that so the top stays up.
	const bool contentsFlipped = layer.contentsAreFlipped;
	const CGAffineTransform transform = contentsFlipped ? CGAffineTransformMakeScale(1, -1) : CGAffineTransformIdentity;
	if (!CGAffineTransformEqualToTransform(layer.affineTransform, transform)) layer.affineTransform = transform;
	// A pattern that repeats both ways is composed over the clip rounded up to
	// a 512pt step and cropped to the layer's bounds from its top-left corner:
	// the tiles it covers do not depend on the clip's size, so a window being
	// resized re-composes (and Core Animation re-uploads and colour-converts)
	// the bitmap once per step of 512pt rather than on every frame of the drag.
	const bool tiled = p.repeatX != 1 && p.repeatX != 3 && p.repeatY != 1 && p.repeatY != 3;
	constexpr int kTiledStep = 512;
	const int drawW = tiled ? (clipW + kTiledStep - 1) / kTiledStep * kTiledStep : clipW;
	const int drawH = tiled ? (clipH + kTiledStep - 1) / kTiledStep * kTiledStep : clipH;
	NSString *gravity = !tiled ? kCAGravityResize : contentsFlipped ? kCAGravityBottomLeft : kCAGravityTopLeft;
	if (![layer.contentsGravity isEqualToString:gravity]) layer.contentsGravity = gravity;
	if (layer.masksToBounds != tiled) layer.masksToBounds = tiled;

	NSString *tag = [NSString stringWithFormat:@"%s%u|%x/%u>%x/%u|%u-%u|%u|%d,%d,%d,%d|tile %d,%d %dx%d r%d,%d area %d,%d %dx%d|clip %d,%d %dx%d@%.2f",
	    radial ? "radial" : "url", radial ? 0u : static_cast<unsigned>(r.bg_url),
	    static_cast<unsigned>(r.bg_radial_gradient_from_color), r.bg_radial_gradient_from_alpha,
	    static_cast<unsigned>(r.bg_radial_gradient_to_color), r.bg_radial_gradient_to_alpha,
	    r.bg_radial_gradient_from_stop, r.bg_radial_gradient_stop, r.bg_radial_gradient_units,
	    r.bg_radial_gradient_cx, r.bg_radial_gradient_cy, r.bg_radial_gradient_rx, r.bg_radial_gradient_ry,
	    p.x, p.y, p.width, p.height, p.repeatX, p.repeatY, tiled ? 0 : p.areaX, tiled ? 0 : p.areaY,
	    tiled ? 0 : p.areaWidth, tiled ? 0 : p.areaHeight, clipX, clipY, drawW, drawH, scale];
	if ([tag isEqualToString:objc_getAssociatedObject(layer, &kBackgroundImageTagKey)]) return;
	// Composed bitmaps are shared by every layer with the same tag. A list that
	// rebuilds its rows gives each row a new layer; handing it the same image
	// spares the compose and Core Animation's colour conversion of a new one
	// (CA::Render::copy_image led a window resize's profile).
	static NSCache<NSString *, id> *composedImages = [] {
		NSCache *cache = [[NSCache alloc] init];
		cache.countLimit = 48;
		return cache;
	}();
	if (id shared = [composedImages objectForKey:tag]) {
		layer.contents = shared;
		objc_setAssociatedObject(layer, &kBackgroundImageTagKey, tag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		return;
	}

	CGImageRef tile = radial ? cachedRadialGradientTile(r, p.width, p.height, scale) : urlImage;
	const size_t pw = static_cast<size_t>(std::ceil(drawW * scale));
	const size_t ph = static_cast<size_t>(std::ceil(drawH * scale));
	CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = tile && pw <= 16384 && ph <= 16384
	    ? CGBitmapContextCreate(nullptr, pw, ph, 8, 0, srgb, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
	    : nullptr;
	CGColorSpaceRelease(srgb);
	if (!ctx) {
		layer.contents = nil;
		objc_setAssociatedObject(layer, &kBackgroundImageTagKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		return;
	}
	// Gradient tiles are drawn at device size; a url() image is scaled to its
	// background-size, which wants filtering like a browser's.
	CGContextSetInterpolationQuality(ctx, radial ? kCGInterpolationNone : kCGInterpolationHigh);
	CGContextScaleCTM(ctx, scale, scale);
	// CSS coordinates of the painting area: y downward, origin at the clip box.
	CGContextTranslateCTM(ctx, 0, drawH);
	CGContextScaleCTM(ctx, 1, -1);
	CGContextTranslateCTM(ctx, -clipX, -clipY);

	// Tile placement per axis, as the engine's display list records it
	// (view.cpp recordPlacedBackgrounds): repeat / round tile from the
	// positioned image outward, no-repeat paints once, space spreads whole tiles.
	struct Axis { double start, step; int count; };
	auto axis = [](int position, int size, int mode, int area, int areaSize, int clipStart, int clipSize) -> Axis {
		if (mode == 1) return {static_cast<double>(position), static_cast<double>(size), 1};
		if (mode == 3) {
			const int count = areaSize / size;
			if (count < 2) return {static_cast<double>(position), static_cast<double>(size), 1};
			return {static_cast<double>(area), static_cast<double>(areaSize - size) / (count - 1), count};
		}
		const int start = position + static_cast<int>(std::floor(static_cast<double>(clipStart - position) / size)) * size;
		return {static_cast<double>(start), static_cast<double>(size), (clipStart + clipSize - start + size - 1) / size};
	};
	const Axis ax = axis(p.x, p.width, p.repeatX, p.areaX, p.areaWidth, clipX, drawW);
	const Axis ay = axis(p.y, p.height, p.repeatY, p.areaY, p.areaHeight, clipY, drawH);
	for (int row = 0; row < ay.count; ++row) {
		for (int col = 0; col < ax.count; ++col) {
			const double tx = ax.start + col * ax.step, ty = ay.start + row * ay.step;
			if (tx >= clipX + drawW || ty >= clipY + drawH || tx + p.width <= clipX || ty + p.height <= clipY) continue;
			// The tile bitmap is top-row-first; the CTM is y-down, so flip it
			// back locally to draw it upright.
			CGContextSaveGState(ctx);
			CGContextTranslateCTM(ctx, tx, ty + p.height);
			CGContextScaleCTM(ctx, 1, -1);
			CGContextDrawImage(ctx, CGRectMake(0, 0, p.width, p.height), tile);
			CGContextRestoreGState(ctx);
		}
	}
	CGImageRef composed = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	layer.contents = (__bridge id)composed;
	if (composed) [composedImages setObject:(__bridge id)composed forKey:tag];
	CGImageRelease(composed);
	objc_setAssociatedObject(layer, &kBackgroundImageTagKey, tag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// layout.x/y are ABSOLUTE document coordinates after resolveAbsoluteCoords.
// Convert to coordinates relative to the parent NSView, then y-flip against
// the parent's height to land in AppKit's (default-unflipped) bottom-left
// origin space.
NSRect frameForNode(const gea::embedded::ui::Node &node, int parentAbsX, int parentAbsY, int parentHeight)
{
	const int relX = node.layout.x - parentAbsX;
	const int w = node.layout.width;
	const int h = node.layout.height;
	const int relY = node.layout.y - parentAbsY;
	// `translate` moves the view itself, not its layer: AppKit then finds and
	// tracks a moved button, field or slider where it is drawn. Lengths are
	// pixels, a percentage is per mille of the box; Y goes up in the view, down
	// in CSS.
	const auto &rare = gea::embedded::ui::rstyle(node.style);
	const CGFloat moveX = static_cast<CGFloat>(gea::embedded::ui::composedTranslateX(rare)) +
	    static_cast<CGFloat>(gea::embedded::ui::composedTranslateXPercent(rare)) / 1000.0 * w;
	const CGFloat moveY = static_cast<CGFloat>(gea::embedded::ui::composedTranslateY(rare)) +
	    static_cast<CGFloat>(gea::embedded::ui::composedTranslateYPercent(rare)) / 1000.0 * h;
	return NSMakeRect(relX + moveX, static_cast<CGFloat>(parentHeight - relY - h) - moveY, w, h);
}

void applyViewStyle(NSView *view, const gea::embedded::ui::Node &node,
                    int parentAbsX, int parentAbsY, int parentHeight)
{
	// Every setter below marks the view or its layer changed even when handed the
	// value it already has; a sync of a whole window (each live-resize step)
	// would otherwise commit and redraw every layer in it.
	const NSRect frame = frameForNode(node, parentAbsX, parentAbsY, parentHeight);
	if (!NSEqualRects(view.frame, frame)) view.frame = frame;
	const int w = node.layout.width;
	const int h = node.layout.height;

	// `filter: blur()` needs CIFilter-backed layer filters, and NSView rebuilds
	// its backing layer when this flag flips — so it has to be set before
	// anything (background, mask, shape sublayers) is put on that layer.
	if (gea::embedded::ui::rstyle(node.style).filter_blur_radius > 0 && !view.layerUsesCoreImageFilters)
		view.layerUsesCoreImageFilters = YES;

	// NSVisualEffectView IS the background — the system renders the chosen
	// material into the view's bounds, and a layer-level backgroundColor on
	// top would defeat the vibrancy entirely. Skip the CSS background-color
	// channel for these views; corner radius / border still apply below.
	if (![view isKindOfClass:[NSVisualEffectView class]]) {
		if (node.style.has_bg) {
			// rgb565 carries no alpha channel — the style system keeps the CSS
			// alpha in bg_alpha (255 = opaque). Without honoring it, translucent
			// backgrounds (weather's rgba(255,255,255,0.12) city chips) painted
			// fully opaque.
			CGColor *bg = gea::macos::nativeToCGColor(node.style.bg_color);
			if (node.style.bg_alpha != 255) {
				CGColor *faded = CGColorCreateCopyWithAlpha(bg, node.style.bg_alpha / 255.0);
				CGColorRelease(bg);
				bg = faded;
			}
			if (!view.layer.backgroundColor || !CGColorEqualToColor(view.layer.backgroundColor, bg)) view.layer.backgroundColor = bg;
			CGColorRelease(bg);
		} else if (view.layer.backgroundColor) {
			view.layer.backgroundColor = nil;
		}
	}

	const CGFloat alpha = static_cast<CGFloat>(node.style.opacity) / 255.0;
	if (view.alphaValue != alpha) view.alphaValue = alpha;
	applyMixBlendMode(view, rstyle(node.style).mix_blend_mode);
	// Visibility preserves the arranged box, but suppresses its native artwork
	// and hit testing. Gea checkmarks toggle this independently of display.
	const BOOL hidden = node.style.display == 1 || node.style.visibility != 0;
	if (view.hidden != hidden) view.hidden = hidden;

	// Border (border_alpha carries the CSS alpha, same as bg_alpha above).
	// Dashed/dotted and per-side borders are drawn by applyEdgeBorders below.
	// A uniform border is its own layer behind the subviews (syncBorderBox),
	// never the view layer's borderWidth, which is composited over them.
	if (view.layer.borderWidth != 0) view.layer.borderWidth = 0;
	if (const int uniformWidth = gea::embedded::ui::uniformBorderWidth(node.style); uniformWidth > 0 && !needsEdgeBorders(node.style)) {
		CAShapeLayer *box = borderBoxLayer(view);
		if (box.borderWidth != uniformWidth) box.borderWidth = uniformWidth;
		CGColor *bc = gea::macos::nativeToCGColor(node.style.border_color);
		if (node.style.border_alpha != 255) {
			CGColor *faded = CGColorCreateCopyWithAlpha(bc, node.style.border_alpha / 255.0);
			CGColorRelease(bc);
			bc = faded;
		}
		if (!box.borderColor || !CGColorEqualToColor(box.borderColor, bc)) box.borderColor = bc;
		CGColorRelease(bc);
	} else {
		dropShapeLayer(view, &kBorderBoxKey);
	}

	// Corner radius. Uniform circular radii ride layer.cornerRadius; percent
	// radii on a non-square box (rx != ry) and per-corner radii need a real
	// path, which applyCornerRadius installs as a CAShapeLayer. It also takes
	// over background/border painting on the blurred path, so it must run after
	// both are set above.
	const bool nodeIsBlurred = gea::embedded::ui::rstyle(node.style).filter_blur_radius > 0;
	applyCornerRadius(view, node, w, h, nodeIsBlurred);
	syncBorderBox(view);
	applyEdgeBorders(view, node, w, h);
	applyLinearGradient(view, node, w, h);
	applyBoxShadow(view, node, w, h);
	applyBackgroundImage(view, node, w, h);
#if GEA_UI_SVG
	const auto &svgTree = gea::embedded::ui::Tree::instance();
	const std::ptrdiff_t svgIdx = &node - svgTree.nodes();
	if (svgIdx >= 0 && svgIdx < svgTree.nodeCount()) applySvgContent(view, node, static_cast<int>(svgIdx), w, h);
#endif

	// Rotation. transform_rotate is stored as TENTHS of degrees (see
	// style.cpp's numericRotateTenths — `degrees * 10`). CSS rotate is
	// clockwise-positive; in an unflipped NSView (Y-up), CATransform3D's
	// Z-rotation is counter-clockwise-positive, so negate.
	//
	// We do NOT touch view.layer.anchorPoint to position the rotation pivot
	// — AppKit owns the anchor for layer-backed NSViews and silently keeps
	// it at (0, 0) (the layer's bottom-left in local coords), so any
	// anchorPoint we set is reverted. CALayer applies the layer's transform
	// AS IF the anchor were the origin, which means our rotation pivots
	// around layer-local (0, 0) by default. To pivot around the CSS
	// transform-origin (px, py) in layer-local coords instead, compose
	// translate(px,py) · rotate · translate(−px,−py): bring the pivot to
	// the anchor, rotate, then send it back.
	// Scale rides the same layer transform, about the same pivot, in per mille.
	// Translate is in the view's frame (frameForNode).
	const auto &transformStyle = gea::embedded::ui::rstyle(node.style);
	const CGFloat scaleX = static_cast<CGFloat>(transformStyle.transform_scale_x) / 1000.0 * (static_cast<CGFloat>(transformStyle.scale_x) / 1000.0);
	const CGFloat scaleY = static_cast<CGFloat>(transformStyle.transform_scale_y) / 1000.0 * (static_cast<CGFloat>(transformStyle.scale_y) / 1000.0);
	if (transformStyle.transform_rotate != 0 || scaleX != 1 || scaleY != 1) {
		const CGFloat degrees = static_cast<CGFloat>(transformStyle.transform_rotate) / 10.0;
		const CGFloat radians = -degrees * (M_PI / 180.0);
		// transform_origin is stored per-mille (0..1000) of the layer's
		// bounds, in CSS coords (Y top→bottom). Convert to NSView local
		// coords (Y bottom→top) so the pivot lines up with the visual
		// position the CSS author intended.
		const CGFloat px = static_cast<CGFloat>(transformStyle.transform_origin_x) / 1000.0 * w;
		const CGFloat cssPivotY = static_cast<CGFloat>(transformStyle.transform_origin_y) / 1000.0 * h;
		const CGFloat py = h - cssPivotY;
		CATransform3D t = CATransform3DIdentity;
		t = CATransform3DTranslate(t, px, py, 0);
		t = CATransform3DRotate(t, radians, 0, 0, 1);
		t = CATransform3DScale(t, scaleX, scaleY, 1);
		t = CATransform3DTranslate(t, -px, -py, 0);
		if (!CATransform3DEqualToTransform(view.layer.transform, t)) view.layer.transform = t;
	} else if (!CATransform3DIsIdentity(view.layer.transform)) {
		view.layer.transform = CATransform3DIdentity;
	}

	// Last: the blur clears masksToBounds so its halo can spread, and every
	// branch above may have set it.
	applyFilterBlur(view, node);
}

void addTextDecorationAttributes(NSMutableDictionary *attrs, int textDecoration)
{
	if (!attrs) return;
	NSNumber *style = @((NSInteger)NSUnderlineStyleSingle);
	if (textDecoration == 1) {
		attrs[NSUnderlineStyleAttributeName] = style;
	} else if (textDecoration == 2) {
		attrs[NSStrikethroughStyleAttributeName] = style;
	}
}

NSMutableDictionary *textAttributes(NSFont *font, NSColor *color, int textDecoration)
{
	NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
	attrs[NSFontAttributeName] = font ?: [NSFont systemFontOfSize:12];
	attrs[NSForegroundColorAttributeName] = color ?: [NSColor labelColor];
	addTextDecorationAttributes(attrs, textDecoration);
	return attrs;
}

// The string a text node draws: its authored text with CSS text-transform and
// white-space collapsing applied by the engine's own TextRenderer::prepareText,
// which is exactly what the measurement hook was handed. Node::text stays the
// authored string.
NSString *displayText(const gea::embedded::ui::Node &node)
{
	if (node.text.empty()) return @"";
	std::string storage;
	const char *text = gea::embedded::ui::TextRenderer::prepareText(node.text.c_str(), node.style.text_transform,
	                                                                node.style.white_space, storage);
	return [NSString stringWithUTF8String:text ? text : ""] ?: @"";
}

bool attributedStringHasTextDecoration(NSAttributedString *value)
{
	if (!value || value.length == 0) return false;
	return [value attribute:NSUnderlineStyleAttributeName atIndex:0 effectiveRange:nil] != nil ||
	       [value attribute:NSStrikethroughStyleAttributeName atIndex:0 effectiveRange:nil] != nil;
}

// Everything applyTextProps builds a field from, folded into one number: the
// text, its type style, its padding and borders, its width, and the holder's
// nowrap/ellipsis box. Position is not in it -- a field that only moved keeps
// what it draws.
uint64_t textPropsKey(const gea::embedded::ui::Node &node, int nodeId, NSFont *font)
{
	uint64_t hash = 1469598103934665603ull;
	auto mix = [&hash](uint64_t value) {
		hash ^= value + 0x9e3779b97f4a7c15ull + (hash << 6) + (hash >> 2);
	};
	const auto &tree = gea::embedded::ui::Tree::instance();
	const auto &style = node.style;
	mix(std::hash<std::string_view>{}(std::string_view(node.text.data(), node.text.size())));
	mix(reinterpret_cast<uintptr_t>((__bridge void *)font));
	mix(static_cast<uint64_t>(style.text_color));
	mix(static_cast<uint64_t>(style.text_transform));
	mix(static_cast<uint64_t>(style.white_space));
	mix(static_cast<uint64_t>(style.text_overflow));
	mix(static_cast<uint64_t>(style.text_align));
	mix(static_cast<uint64_t>(style.text_decoration));
	mix(static_cast<uint64_t>(static_cast<int64_t>(style.letter_spacing)));
	mix(static_cast<uint64_t>(static_cast<int64_t>(style.line_height)));
	mix(static_cast<uint64_t>(static_cast<int64_t>(style.font_size)));
	for (int side = 0; side < 4; ++side) {
		mix(static_cast<uint64_t>(static_cast<int64_t>(style.padding[side])));
		mix(static_cast<uint64_t>(static_cast<int64_t>(gea::embedded::ui::computedBorderWidth(style, side))));
	}
	mix(static_cast<uint64_t>(static_cast<int64_t>(node.layout.width)));
	const char *vertical = tree.getAttribute(nodeId, "data-text-valign");
	mix(vertical ? std::hash<std::string_view>{}(std::string_view(vertical)) : 0);
	if (node.parent >= 0) {
		const auto &holder = tree.node(node.parent);
		mix(static_cast<uint64_t>(holder.style.white_space));
		mix(static_cast<uint64_t>(holder.style.text_overflow));
		// An ellipsized line is cut at the holder's content edge, measured from
		// the field's own x.
		if (holder.style.text_overflow == 1 || style.text_overflow == 1) {
			mix(static_cast<uint64_t>(static_cast<int64_t>(node.layout.x)));
			mix(static_cast<uint64_t>(static_cast<int64_t>(holder.layout.x)));
			mix(static_cast<uint64_t>(static_cast<int64_t>(holder.layout.width)));
			mix(static_cast<uint64_t>(static_cast<int64_t>(holder.style.padding[1])));
			mix(static_cast<uint64_t>(static_cast<int64_t>(gea::embedded::ui::computedBorderWidth(holder.style, 1))));
		}
	}
	return hash == 0 ? 1 : hash;
}

void applyTextProps(NSTextField *tf, const gea::embedded::ui::Node &node, int nodeId)
{
	NSFont *font = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
	GeaLabelTextField *label = [tf isKindOfClass:[GeaLabelTextField class]] ? (GeaLabelTextField *)tf : nil;
	const uint64_t key = label ? textPropsKey(node, nodeId, font) : 0;
	if (label && key == label.geaTextKey) {
		// applyViewStyle put the frame back at the layout width; an ellipsized
		// line ends at its holder's edge again.
		if (label.geaFittedWidth >= 0 && tf.frame.size.width != label.geaFittedWidth)
			[tf setFrameSize:NSMakeSize(label.geaFittedWidth, tf.frame.size.height)];
		return;
	}
	if (label) label.geaFittedWidth = -1;
	NSString *raw = displayText(node);
	const CGFloat kern = gea::macos::letterSpacingKern(node.style.letter_spacing);
	NSColor *color = gea::macos::nativeToNSColor(node.style.text_color);
	GeaTextCell *cell = (GeaTextCell *)tf.cell;
	const char *vertical = gea::embedded::ui::Tree::instance().getAttribute(nodeId, "data-text-valign");
	const BOOL centers = vertical && std::strcmp(vertical, "center") == 0;
	if (cell.verticallyCenters != centers) cell.verticallyCenters = centers;
	const NSEdgeInsets insets = NSEdgeInsetsMake(
	    node.style.padding[0] + gea::embedded::ui::computedBorderWidth(node.style, 0),
	    node.style.padding[3] + gea::embedded::ui::computedBorderWidth(node.style, 3),
	    node.style.padding[2] + gea::embedded::ui::computedBorderWidth(node.style, 2),
	    node.style.padding[1] + gea::embedded::ui::computedBorderWidth(node.style, 1));
	if (!NSEdgeInsetsEqual(cell.contentInsets, insets)) cell.contentInsets = insets;

	NSTextAlignment alignment;
	switch (node.style.text_align) {
	case 1: alignment = NSTextAlignmentCenter; break;
	case 2: alignment = NSTextAlignmentRight; break;
	default: alignment = NSTextAlignmentLeft;
	}

	NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
	const CGFloat contentWidth = node.layout.width - cell.contentInsets.left - cell.contentInsets.right;
	const CGFloat availableWidth = node.layout.width > 0 ? std::max<CGFloat>(0, contentWidth) : CGFLOAT_MAX;
	// `white-space: nowrap` keeps the text on one line; with `text-overflow:
	// ellipsis` AppKit cuts it with "…" where it meets the box's edge, as a
	// browser does. Either may sit on the text itself or on the element that
	// holds it (a `<div class>` whose only child is the text).
	const auto &textTree = gea::embedded::ui::Tree::instance();
	const gea::embedded::ui::Node *holder = node.parent >= 0 ? &textTree.node(node.parent) : nullptr;
	const bool noWrap = node.style.white_space == 1 || (holder && holder->style.white_space == 1);
	const bool ellipsis = noWrap && (node.style.text_overflow == 1 || (holder && holder->style.text_overflow == 1));
	paragraph.lineBreakMode = ellipsis ? NSLineBreakByTruncatingTail
	                          : noWrap ? NSLineBreakByClipping
	                                   : gea::macos::lineBreakModeForText(raw, font, availableWidth, kern);
	// Each of these setters redraws the field, even with the value it has.
	if (tf.cell.wraps == noWrap) tf.cell.wraps = !noWrap;
	if (tf.cell.truncatesLastVisibleLine != ellipsis) tf.cell.truncatesLastVisibleLine = ellipsis;
	if (tf.lineBreakMode != paragraph.lineBreakMode) tf.lineBreakMode = paragraph.lineBreakMode;
	// A nowrap line keeps its full width in layout and overflows the element
	// holding it; the ellipsis belongs at that element's content edge, so the
	// field ends there (applyViewStyle already placed it at layout width).
	if (ellipsis && holder && node.style.text_overflow != 1) {
		const int holderRight = holder->layout.x + holder->layout.width - holder->style.padding[1] -
		                        gea::embedded::ui::computedBorderWidth(holder->style, 1);
		const CGFloat fitted = std::max(0, std::min<int>(node.layout.width, holderRight - node.layout.x));
		if (tf.frame.size.width != fitted) [tf setFrameSize:NSMakeSize(fitted, tf.frame.size.height)];
		if (label) label.geaFittedWidth = fitted;
	}
	paragraph.alignment = alignment;
	if (node.style.line_height > 0) {
		paragraph.minimumLineHeight = node.style.line_height;
		paragraph.maximumLineHeight = node.style.line_height;
	}
	NSMutableDictionary *attrs = textAttributes(font ?: [NSFont systemFontOfSize:node.style.font_size > 0 ? node.style.font_size : 12],
	                                            color,
	                                            node.style.text_decoration);
	attrs[NSParagraphStyleAttributeName] = paragraph;
	// A fixed line height taller than the font: AppKit sets the baseline at the
	// bottom of the line (all the extra space above the glyphs), CSS splits it
	// as half-leading above and below -- as the engine's own text layout does.
	// Raise each line by that half so text sits centred in its line box.
	{
		CGFloat raise = 0;
		if (node.style.line_height > 0) {
			NSFont *drawn = attrs[NSFontAttributeName];
			raise = std::max<CGFloat>(0, (node.style.line_height - (drawn.ascender - drawn.descender + drawn.leading)) / 2);
		}
		if ([tf.cell isKindOfClass:[GeaTextCell class]] && ((GeaTextCell *)tf.cell).baselineRaise != raise) {
			((GeaTextCell *)tf.cell).baselineRaise = raise;
			[tf setNeedsDisplay:YES];
		}
	}
	// CSS letter-spacing: the same kern the measurement hook applied, so the
	// drawn run is exactly as wide as the box layout gave it.
	if (kern != 0) attrs[NSKernAttributeName] = @(kern);
	NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:raw attributes:attrs];
	if (![tf.attributedStringValue isEqualToAttributedString:attributed]) {
		tf.attributedStringValue = attributed;
	}
	if (tf.alignment != alignment) tf.alignment = alignment;
	if (![tf.textColor isEqual:color]) tf.textColor = color;
	if (font ? ![tf.font isEqual:font] : tf.font != nil) tf.font = font;
	if (label) label.geaTextKey = key;
}

void applyInputProps(GeaInputField *tf, const gea::embedded::ui::Node &node, int nodeId)
{
	using gea::embedded::ui::Tree;
	tf.nodeId = nodeId;
	tf.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	tf.editable = tf.enabled && !geaBooleanAttribute(nodeId, "readOnly") && !geaBooleanAttribute(nodeId, "readonly");
	((GeaInputCell *)tf.cell).contentInsets = NSEdgeInsetsMake(
	    node.style.padding[0] + gea::embedded::ui::computedBorderWidth(node.style, 0),
	    node.style.padding[3] + gea::embedded::ui::computedBorderWidth(node.style, 3),
	    node.style.padding[2] + gea::embedded::ui::computedBorderWidth(node.style, 2),
	    node.style.padding[1] + gea::embedded::ui::computedBorderWidth(node.style, 1));

	// The store drives `value` via the framework's reactive-attribute machinery,
	// which writes to `node.setAttribute("value", ...)`. Mirror that to the
	// field's stringValue — but only when the displayed string actually differs
	// from the desired value. While the user is typing, `controlTextDidChange:`
	// keeps `value` in sync with every keystroke, so `tf.stringValue == desired`
	// and we skip the redundant assignment (which would otherwise reset the
	// caret/selection). When a programmatic change fires (note selection, new
	// note), the values genuinely differ and we always update — regardless of
	// whether the field is currently focused — so the editor clears correctly.
	auto &tree = Tree::instance();
	const char *value = tree.getAttribute(nodeId, "value");
	tf.textColor = gea::macos::nativeToNSColor(node.style.text_color);
	tf.font = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
	switch (node.style.text_align) {
	case 1: tf.alignment = NSTextAlignmentCenter; break;
	case 2: tf.alignment = NSTextAlignmentRight; break;
	default: tf.alignment = NSTextAlignmentLeft;
	}
	NSMutableDictionary *attrs = textAttributes(tf.font, tf.textColor, node.style.text_decoration);

	if (value) {
		NSString *desired = [NSString stringWithUTF8String:value] ?: @"";
		if (node.style.text_decoration != 0) {
			NSAttributedString *decoratedValue = [[NSAttributedString alloc] initWithString:desired attributes:attrs];
			if (![tf.attributedStringValue isEqualToAttributedString:decoratedValue]) tf.attributedStringValue = decoratedValue;
		} else if (![tf.stringValue isEqualToString:desired] ||
		           attributedStringHasTextDecoration(tf.attributedStringValue)) {
			tf.stringValue = desired;
		}
	}

	const char *placeholder = tree.getAttribute(nodeId, "placeholder");
	if (placeholder && placeholder[0]) {
		NSString *p = [NSString stringWithUTF8String:placeholder] ?: @"";
		if (![tf.placeholderString isEqualToString:p]) tf.placeholderString = p;
	}
}

void applySliderProps(GeaSlider *sl, const gea::embedded::ui::Node &node, int nodeId)
{
	(void)node;
	using gea::embedded::ui::Tree;
	auto &tree = Tree::instance();
	sl.nodeId = nodeId;
	sl.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	const char *minA = tree.getAttribute(nodeId, "min");
	const char *maxA = tree.getAttribute(nodeId, "max");
	if (minA && minA[0]) sl.minValue = atof(minA);
	if (maxA && maxA[0]) sl.maxValue = atof(maxA);
	// `value` is driven reactively; atof ignores a trailing unit (e.g. "75%").
	// Don't overwrite the thumb while the user is actively dragging.
	const char *value = tree.getAttribute(nodeId, "value");
	if (value && value[0] && !sl.geaDragging) {
		const double v = atof(value);
		if (sl.doubleValue != v) sl.doubleValue = v;
	}
}

void applySwitchProps(GeaSwitch *sw, const gea::embedded::ui::Node &node, int nodeId)
{
	(void)node;
	using gea::embedded::ui::Tree;
	auto &tree = Tree::instance();
	sw.nodeId = nodeId;
	sw.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	const char *checked = tree.getAttribute(nodeId, "checked");
	const bool hasChecked = tree.hasAttribute(nodeId, "checked");
	const bool explicitlyOff = checked && (std::strcmp(checked, "false") == 0 || std::strcmp(checked, "0") == 0);
	const bool on = hasChecked && !explicitlyOff;
	const NSControlStateValue want = on ? NSControlStateValueOn : NSControlStateValueOff;
	if (sw.state != want) sw.state = want;
}

void applyChoiceProps(GeaChoice *choice, int nodeId)
{
	choice.nodeId = nodeId;
	choice.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	const NSControlStateValue state = geaBooleanAttribute(nodeId, "checked") ? NSControlStateValueOn : NSControlStateValueOff;
	if (choice.state != state) choice.state = state;
}

NSString *controlText(int nodeId)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	std::string result;
	std::vector<int> stack{nodeId};
	while (!stack.empty()) {
		const int id = stack.back();
		stack.pop_back();
		const auto &node = tree.node(id);
		if (!node.text.empty()) result += node.text.c_str();
		std::vector<int> children;
		for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling) children.push_back(child);
		for (auto it = children.rbegin(); it != children.rend(); ++it) stack.push_back(*it);
	}
	return [NSString stringWithUTF8String:result.c_str()] ?: @"";
}

void applyPopUpProps(GeaPopUp *popup, const gea::embedded::ui::Node &node, int nodeId)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	popup.nodeId = nodeId;
	popup.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	popup.font = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
	NSMutableArray<NSString *> *titles = [NSMutableArray array], *values = [NSMutableArray array];
	std::vector<bool> disabled;
	NSInteger selected = -1;
	const char *value = tree.getAttribute(nodeId, "value");
	NSString *desired = tree.hasAttribute(nodeId, "value") ? [NSString stringWithUTF8String:value] : nil;
	for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling) {
		const char *tag = tree.tagName(child);
		if (!tag || std::strcmp(tag, "option") != 0) continue;
		NSString *title = controlText(child);
		const char *optionValue = tree.getAttribute(child, "value");
		NSString *itemValue = tree.hasAttribute(child, "value") ? [NSString stringWithUTF8String:optionValue] : title;
		if ((desired && [desired isEqualToString:itemValue]) || (!desired && geaBooleanAttribute(child, "selected"))) selected = titles.count;
		[titles addObject:title];
		[values addObject:itemValue ?: @""];
		disabled.push_back(gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), child));
	}
	BOOL changed = popup.numberOfItems != (NSInteger)titles.count;
	for (NSUInteger i = 0; !changed && i < titles.count; ++i) {
		NSMenuItem *item = [popup itemAtIndex:i];
		changed = ![item.title isEqualToString:titles[i]] || ![item.representedObject isEqual:values[i]];
	}
	if (changed) {
		[popup removeAllItems];
		for (NSUInteger i = 0; i < titles.count; ++i) {
			NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:titles[i] action:nil keyEquivalent:@""];
			item.representedObject = values[i];
			[popup.menu addItem:item];
		}
	}
	for (NSUInteger i = 0; i < titles.count; ++i) [popup itemAtIndex:i].enabled = !disabled[i];
	if (selected >= 0 && popup.indexOfSelectedItem != selected) [popup selectItemAtIndex:selected];
}

void applyStepperProps(GeaStepper *stepper, int nodeId)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	stepper.nodeId = nodeId;
	stepper.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);
	const char *min = tree.getAttribute(nodeId, "min"), *max = tree.getAttribute(nodeId, "max");
	const char *step = tree.getAttribute(nodeId, "step"), *value = tree.getAttribute(nodeId, "value");
	stepper.minValue = min && min[0] ? atof(min) : 0;
	stepper.maxValue = max && max[0] ? atof(max) : 100;
	stepper.increment = step && atof(step) > 0 ? atof(step) : 1;
	if (value && value[0]) stepper.doubleValue = atof(value);
}

void applyProgressProps(NSProgressIndicator *progress, int nodeId)
{
	auto &tree = gea::embedded::ui::Tree::instance();
	const char *style = tree.getAttribute(nodeId, "data-style");
	const NSProgressIndicatorStyle desiredStyle = style && std::strcmp(style, "spinner") == 0 ? NSProgressIndicatorStyleSpinning : NSProgressIndicatorStyleBar;
	const bool styleChanged = progress.style != desiredStyle;
	if (styleChanged) progress.style = desiredStyle;
	const bool indeterminate = geaBooleanAttribute(nodeId, "indeterminate");
	const bool modeChanged = progress.indeterminate != indeterminate;
	if (modeChanged) progress.indeterminate = indeterminate;
	const char *max = tree.getAttribute(nodeId, "max"), *value = tree.getAttribute(nodeId, "value");
	progress.maxValue = max && atof(max) > 0 ? atof(max) : 100;
	if (value && value[0]) progress.doubleValue = atof(value);
	const bool running = indeterminate && (!tree.hasAttribute(nodeId, "data-running") || geaBooleanAttribute(nodeId, "data-running"));
	NSNumber *previous = objc_getAssociatedObject(progress, "gea.progress_running");
	if (!previous || previous.boolValue != running || styleChanged || modeChanged) {
		if (running) [progress startAnimation:nil];
		else [progress stopAnimation:nil];
		objc_setAssociatedObject(progress, "gea.progress_running", @(running), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
}

void applySymbolProps(NSImageView *iv, const gea::embedded::ui::Node &node, int nodeId)
{
	using gea::embedded::ui::Tree;
	Tree &tree = Tree::instance();
	const char *symbol = tree.getAttribute(nodeId, "data-symbol");
	NSNumber *currentSym = objc_getAssociatedObject(iv, "gea.symbol_name_hash");
	const NSUInteger wantHash = symbol ? [[NSString stringWithUTF8String:symbol] hash] : 0;
	if (!currentSym || currentSym.unsignedIntegerValue != wantHash) {
		if (symbol && symbol[0]) {
			NSString *name = [NSString stringWithUTF8String:symbol];
			NSImage *img = nil;
			if (@available(macOS 11.0, *)) {
				img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:name];
			}
			iv.image = img;
		} else {
			iv.image = nil;
		}
		objc_setAssociatedObject(iv, "gea.symbol_name_hash", @(wantHash), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	// SF Symbols render as template images; tint with the node's CSS color
	// (falls back to the system label color so they adapt to dark mode).
	if (node.style.text_color != 0) {
		iv.contentTintColor = gea::macos::nativeToNSColor(node.style.text_color);
	} else {
		iv.contentTintColor = [NSColor labelColor];
	}
}

void applyVibrancyProps(NSVisualEffectView *ve, const gea::embedded::ui::Node &node, int nodeId)
{
	(void)node;
	using gea::embedded::ui::Tree;
	Tree &tree = Tree::instance();
	const char *material = tree.getAttribute(nodeId, "data-material");
	const char *blending = tree.getAttribute(nodeId, "data-blending");
	const char *appearance = tree.getAttribute(nodeId, "data-appearance");
	const NSVisualEffectMaterial wantMaterial = vibrancyMaterialFromString(material);
	const NSVisualEffectBlendingMode wantBlending = vibrancyBlendingFromString(blending);
	if (ve.material != wantMaterial) ve.material = wantMaterial;
	if (ve.blendingMode != wantBlending) ve.blendingMode = wantBlending;
	if (appearance && appearance[0]) {
		NSAppearance *want = nil;
		if (std::strcmp(appearance, "dark") == 0) {
			want = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
		} else if (std::strcmp(appearance, "light") == 0) {
			want = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
		}
		if (want && ve.appearance != want) ve.appearance = want;
	}
}

void applyTextAreaProps(NSScrollView *sv, const gea::embedded::ui::Node &node, int nodeId)
{
	using gea::embedded::ui::Tree;
	Tree &tree = Tree::instance();
	GeaTextAreaView *tv = objc_getAssociatedObject(sv, "gea.text_view");
	if (!tv) return;
	sv.contentInsets = NSEdgeInsetsMake(
	    node.style.padding[0] + gea::embedded::ui::computedBorderWidth(node.style, 0),
	    node.style.padding[3] + gea::embedded::ui::computedBorderWidth(node.style, 3),
	    node.style.padding[2] + gea::embedded::ui::computedBorderWidth(node.style, 2),
	    node.style.padding[1] + gea::embedded::ui::computedBorderWidth(node.style, 1));
	tv.nodeId = nodeId;
	objc_setAssociatedObject(tv,"gea.node_binding",objc_getAssociatedObject(sv,"gea.node_binding"),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	tv.editable = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId) && !geaBooleanAttribute(nodeId, "readOnly") && !geaBooleanAttribute(nodeId, "readonly");

	NSFont *font = gea::macos::fontForId(node.style.font_id, node.style.font_size > 0 ? node.style.font_size : 14, node.style.font_weight, node.style.font_stretch);
	NSColor *color = gea::macos::nativeToNSColor(node.style.text_color);
	tv.font = font ?: [NSFont systemFontOfSize:14];
	tv.textColor = color ?: [NSColor labelColor];
	tv.insertionPointColor = tv.textColor;

	// Mirror the store's `value` attribute to the NSTextView — but only when
	// the displayed string actually differs. While typing, `textDidChange:`
	// keeps `value` in sync with every keystroke so `tv.string == desired` and
	// we skip the redundant assignment (which would reset selection/layout).
	// Programmatic changes (new note, note selection) produce a genuine diff
	// and always win — regardless of focus — so the body clears correctly.
	const char *value = tree.getAttribute(nodeId, "value");
	if (value) {
		NSString *desired = [NSString stringWithUTF8String:value] ?: @"";
		if (![tv.string isEqualToString:desired]) {
			tv.suppressChangeNotification = YES;
			[tv setString:desired];
			tv.suppressChangeNotification = NO;
		}
	}

	// Update font/color of already-laid-out text. NSTextView caches these on
	// the typingAttributes for the next inserted run, so users get the same
	// appearance when they keep typing.
	tv.typingAttributes = @{
		NSFontAttributeName: tv.font,
		NSForegroundColorAttributeName: tv.textColor,
	};
}

NSAppearance *buttonAppearanceOverSolidBackground(NSButton *button)
{
	// AppKit's bezel is translucent. Match the native appearance to a
	// solid CSS surface so the system title keeps its contrast when the
	// window theme and the surface differ.
	using namespace gea::embedded::ui;
	const Tree &tree = Tree::instance();
	for (NSView *owner = button.superview; owner; owner = owner.superview) {
		if ([owner isKindOfClass:[NSVisualEffectView class]]) return nil;
		NSNumber *nodeId = objc_getAssociatedObject(owner, "gea.node_id");
		if (!nodeId || nodeId.intValue < 0 || nodeId.intValue >= tree.nodeCount()) continue;
		const auto &style = tree.node(nodeId.intValue).style;
		if (rstyle(style).bg_radial_gradient || style.opacity != 255) return nil;
		if (!style.has_bg || style.bg_alpha == 0) continue;
		if (style.bg_alpha != 255) return nil;
		NSRect buttonRect = [button convertRect:button.bounds toView:owner];
		if (!NSContainsRect(owner.bounds, buttonRect)) return nil;
		NSColor *color = gea::macos::nativeToNSColor(style.bg_color);
		const auto linear = [](CGFloat component) {
			return component <= 0.04045 ? component / 12.92 : std::pow((component + 0.055) / 1.055, 2.4);
		};
		const CGFloat luminance = 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) +
		                          0.0722 * linear(color.blueComponent);
		// Choose the stronger black/white contrast while letting AppKit
		// supply its own bezel, title and accessibility variants.
		const bool light = luminance >= 0.179;
		const bool highContrast = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
		return [NSAppearance appearanceNamed:highContrast
		    ? (light ? NSAppearanceNameAccessibilityHighContrastAqua : NSAppearanceNameAccessibilityHighContrastDarkAqua)
		    : (light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua)];
	}
	return nil;
}

bool buttonHasRichChildren(const gea::embedded::ui::Tree &tree, const gea::embedded::ui::Node &node)
{
	using gea::embedded::ui::NodeType;
	for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling) {
		if (tree.node(child).type != NodeType::Text) return true;
	}
	return false;
}

void applyButtonProps(NSButton *btn, const gea::embedded::ui::Node &node, int nodeId)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	btn.enabled = !gea::embedded::ui::selector::disabled(gea::embedded::ui::Tree::instance(), nodeId);

	const bool richChildren = buttonHasRichChildren(tree, node);
	const bool cssStyled = richChildren || node.style.has_bg || node.style.bg_fill ||
	                       rstyle(node.style).bg_radial_gradient || node.style.border_width > 0;
	if (btn.bordered != static_cast<BOOL>(!cssStyled)) btn.bordered = !cssStyled;
	NSAppearance *appearance = cssStyled ? nil : buttonAppearanceOverSolidBackground(btn);
	if (btn.appearance != appearance) btn.appearance = appearance;

	if (richChildren) {
		if (btn.title.length != 0) btn.title = @"";
		PressBridge *bridge = objc_getAssociatedObject(btn, "gea.press_bridge");
		if (bridge) bridge.nodeId = nodeId;
		return;
	}

	// Native inline content (including a DOM textContent write) lives on
	// the button itself. JSX can instead supply a label as a Text child.
	NSString *title = displayText(node);
	for (int child = node.first_child; title.length == 0 && child >= 0; child = tree.node(child).next_sibling) {
		const Node &cn = tree.node(child);
		if (cn.type == NodeType::Text && !cn.text.empty()) {
			title = displayText(cn);
			break;
		}
	}
	if (cssStyled) {
		NSFont *font = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
		NSColor *color = node.style.text_color != 0 ? gea::macos::nativeToNSColor(node.style.text_color)
		                                            : [NSColor labelColor];
		NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
		paragraph.alignment = NSTextAlignmentCenter;
		NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithDictionary:@{
			NSFontAttributeName: font ?: [NSFont systemFontOfSize:[NSFont systemFontSize]],
			NSForegroundColorAttributeName: color,
			NSParagraphStyleAttributeName: paragraph,
		}];
		if (node.style.letter_spacing != 0) attrs[NSKernAttributeName] = @(gea::macos::letterSpacingKern(node.style.letter_spacing));
		NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:title attributes:attrs];
		if (![btn.attributedTitle isEqualToAttributedString:attributed]) btn.attributedTitle = attributed;
	} else {
		if (![btn.title isEqualToString:title]) btn.title = title;
	}

	PressBridge *bridge = objc_getAssociatedObject(btn, "gea.press_bridge");
	if (bridge) bridge.nodeId = nodeId;
}

void ensureViewClickRecognizer(NSView *view, int nodeId, bool wantsClick)
{
	PressBridge *bridge = objc_getAssociatedObject(view, "gea.press_bridge");
	BOOL hasRecognizer = NO;
	for (NSGestureRecognizer *gr in view.gestureRecognizers) {
		if ([gr isKindOfClass:[NSClickGestureRecognizer class]]) { hasRecognizer = YES; break; }
	}
	if (wantsClick) {
		if (!bridge) {
			bridge = [[PressBridge alloc] init];
			objc_setAssociatedObject(view, "gea.press_bridge", bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
		bridge.nodeId = nodeId;
		if (!hasRecognizer) {
			NSClickGestureRecognizer *gr =
			    [[NSClickGestureRecognizer alloc] initWithTarget:bridge action:@selector(fire:)];
			[view addGestureRecognizer:gr];
		}
	}
	// If wantsClick became false, leave the recognizer in place — toggling
	// it per-frame would churn AppKit state. Real apps rarely toggle
	// pressId at runtime.
}

void applyImageProps(NSImageView *iv, const gea::embedded::ui::Node &node, int nodeId)
{
	// Re-decode when image_id changes; otherwise leave the current NSImage in
	// place to avoid rebuilding the bitmap every frame. We stash the last
	// imageId on the view via associated object.
	NSNumber *currentId = objc_getAssociatedObject(iv, "gea.image_id");
	NSValue *previousBox = objc_getAssociatedObject(iv, "gea.image_box");
 NSNumber *previousFit = objc_getAssociatedObject(iv, "gea.image_fit");
 const NSSize box = NSMakeSize(node.layout.width, node.layout.height);
 auto &imageTree = gea::embedded::ui::Tree::instance();
 NSString *cropKey = [NSString stringWithFormat:@"%s/%s/%s/%s", imageTree.getAttribute(nodeId, "data-source-x"), imageTree.getAttribute(nodeId, "data-source-y"), imageTree.getAttribute(nodeId, "data-source-width"), imageTree.getAttribute(nodeId, "data-source-height")];
 NSString *previousCrop = objc_getAssociatedObject(iv, "gea.image_crop");
 if (!iv.image || ![previousCrop isEqualToString:cropKey] || !currentId || currentId.intValue != node.image_id || !previousFit || previousFit.intValue != node.style.image_fit || (node.style.image_fit == 2 && (!previousBox || !NSEqualSizes(previousBox.sizeValue, box)))) {
		iv.image = gea::macos::imageForNode(nodeId);
 objc_setAssociatedObject(iv, "gea.image_crop", cropKey, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 objc_setAssociatedObject(iv, "gea.image_box", [NSValue valueWithSize:box], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 objc_setAssociatedObject(iv, "gea.image_fit", @(node.style.image_fit), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		objc_setAssociatedObject(iv, "gea.image_id", @(node.image_id),
		                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	switch (node.style.image_fit) {
	case 0: iv.imageScaling = NSImageScaleAxesIndependently; break;
	case 1: iv.imageScaling = NSImageScaleProportionallyUpOrDown; break;
	case 2: iv.imageScaling = NSImageScaleAxesIndependently; break;  // cropped to the destination aspect above
	case 3: iv.imageScaling = NSImageScaleNone; break;
	case 4: iv.imageScaling = NSImageScaleProportionallyDown; break;
	default: iv.imageScaling = NSImageScaleAxesIndependently;
	}
}

void applyScrollContentSize(NSScrollView *sv, const gea::embedded::ui::Node &node)
{
	NSView *content = sv.documentView;
	if (!content) return;
	// The engine reserves no scrollbar gutter: every target lays content out
	// across the container's full width and draws its scroller over it. A
	// legacy (always-shown) NSScroller takes its width out of the clip instead,
	// hiding that strip of the layout and leaving the document sideways play, so
	// the scroller stays in the overlay style.
	if (sv.scrollerStyle != NSScrollerStyleOverlay) sv.scrollerStyle = NSScrollerStyleOverlay;
	const CGFloat w = node.layout.width;
	const CGFloat h = node.layout.scroll_content_height > 0
	                      ? node.layout.scroll_content_height
	                      : node.layout.height;
	// documentView always sized to the full scroll content; NSScrollView's
	// own scrollers handle the visible window. We don't apply the tree's
	// scroll_y here — AppKit owns the scroll position via NSScrollView, and
	// GeaFlippedClipView mirrors it into the tree.
	if (content.frame.size.width != w || content.frame.size.height != h) {
		content.frame = NSMakeRect(0, 0, w, h);
	}
}

void applyCanvasProps(GeaCanvasView *cv, const gea::embedded::ui::Node &node, int nodeId)
{
	cv.nodeId = nodeId;
	// Always redraw for now — the canvas pixel buffer can change every frame
	// (e.g. an animation app). Per-frame setNeedsDisplay forces drawRect: to
	// pick up the latest pixels. A future optimisation would gate this on
	// canvas->dirty() to avoid full redraws when nothing changed.
	(void)node;
	[cv setNeedsDisplay:YES];
}

void applyTypeSpecificProps(NSView *view, const gea::embedded::ui::Node &node, int nodeId)
{
	using gea::embedded::ui::NodeType;
	if (node.type == NodeType::Text) {
		applyTextProps((NSTextField *)view, node, nodeId);
	} else if (node.type == NodeType::Button) {
		applyButtonProps((NSButton *)view, node, nodeId);
	} else if (node.type == NodeType::Image) {
		applyImageProps((NSImageView *)view, node, nodeId);
	} else if (node.type == NodeType::Canvas) {
		applyCanvasProps((GeaCanvasView *)view, node, nodeId);
	} else if ([view isKindOfClass:[GeaSlider class]]) {
		applySliderProps((GeaSlider *)view, node, nodeId);
	} else if ([view isKindOfClass:[GeaSwitch class]]) {
		applySwitchProps((GeaSwitch *)view, node, nodeId);
	} else if ([view isKindOfClass:[GeaChoice class]]) {
		applyChoiceProps((GeaChoice *)view, nodeId);
	} else if ([view isKindOfClass:[GeaPopUp class]]) {
		applyPopUpProps((GeaPopUp *)view, node, nodeId);
	} else if ([view isKindOfClass:[GeaStepper class]]) {
		applyStepperProps((GeaStepper *)view, nodeId);
	} else if ([view isKindOfClass:[NSProgressIndicator class]]) {
		applyProgressProps((NSProgressIndicator *)view, nodeId);
	} else if ([view isKindOfClass:[GeaInputField class]]) {
		applyInputProps((GeaInputField *)view, node, nodeId);
	} else if (objc_getAssociatedObject(view, "gea.is_symbol")) {
		applySymbolProps((NSImageView *)view, node, nodeId);
	} else if ([view isKindOfClass:[NSVisualEffectView class]]) {
		applyVibrancyProps((NSVisualEffectView *)view, node, nodeId);
	} else if (isScrollView(view) && objc_getAssociatedObject(view, "gea.text_view")) {
		// `<textarea>` materializes as NSScrollView whose documentView is a
		// GeaTextAreaView. Apply the editor-style props (font, value) rather
		// than the generic scroll-content size dance, because the textarea's
		// document view manages its own scrollable height.
		applyTextAreaProps((NSScrollView *)view, node, nodeId);
	} else if (isScrollView(view)) {
		// Both NodeType::VirtualList and overflow:scroll Views land here.
		NSScrollView *sv = (NSScrollView *)view;
		if ([sv.contentView isKindOfClass:[GeaFlippedClipView class]]) {
			((GeaFlippedClipView *)sv.contentView).nodeId = nodeId;
			objc_setAssociatedObject(sv.contentView,"gea.node_binding",objc_getAssociatedObject(view,"gea.node_binding"),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		}
		applyScrollContentSize(sv, node);
	}

	// Per-View click recognizers don't fit the framework's event-delegation
	// pattern (listeners are bound on document.body and check event.target).
	// Click handling is centralized in GeaRootClickBridge installed on the
	// root NSView in MacosRenderer::sync — it hit-tests the click and
	// dispatches with the deepest matching nodeId.
	(void)nodeId;
}

bool viewMatchesNode(NSView *view, const gea::embedded::ui::Node &node,
                     const char *tagName, const char *inputType, bool checkboxButton)
{
	using gea::embedded::ui::NodeType;
	if (!view) return false;
	const bool isSymbolView = objc_getAssociatedObject(view, "gea.is_symbol") != nil;
	const bool isTextAreaView = isScrollView(view) && objc_getAssociatedObject(view, "gea.text_view") != nil;
	const bool isPlainScrollView = isScrollView(view) && !isTextAreaView;

	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "input") == 0) {
		if (inputType && std::strcmp(inputType, "range") == 0) return [view isKindOfClass:[GeaSlider class]];
		const bool radio = inputType && std::strcmp(inputType, "radio") == 0;
		if (radio || checkboxButton) return [view isKindOfClass:[GeaChoice class]] && ((GeaChoice *)view).radio == radio;
		if (inputType && std::strcmp(inputType, "checkbox") == 0) return [view isKindOfClass:[GeaSwitch class]];
		return [view isKindOfClass:[GeaInputField class]];
	}
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "select") == 0) return [view isKindOfClass:[GeaPopUp class]];
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "stepper") == 0) return [view isKindOfClass:[GeaStepper class]];
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "progress") == 0) return [view isKindOfClass:[NSProgressIndicator class]];
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "textarea") == 0) {
		return isTextAreaView;
	}
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "vibrancy") == 0) {
		return [view isKindOfClass:[NSVisualEffectView class]];
	}
	if (node.type == NodeType::View && tagName && std::strcmp(tagName, "symbol") == 0) {
		return [view isKindOfClass:[NSImageView class]] && isSymbolView;
	}
	if (node.type == NodeType::VirtualList ||
	    (node.type == NodeType::View && node.style.overflow == 2)) {
		return isPlainScrollView;
	}

	switch (node.type) {
	case NodeType::Text: return [view isKindOfClass:[GeaLabelTextField class]];
	case NodeType::Button: return [view isKindOfClass:[NSButton class]];
	case NodeType::Image: return [view isKindOfClass:[NSImageView class]] && !isSymbolView;
	case NodeType::Canvas: return [view isKindOfClass:[GeaCanvasView class]];
	case NodeType::View:
	default:
		return [view isKindOfClass:[NSView class]] &&
		       ![view isKindOfClass:[NSTextField class]] &&
		       ![view isKindOfClass:[NSButton class]] &&
		       ![view isKindOfClass:[NSImageView class]] &&
		       ![view isKindOfClass:[NSScrollView class]] &&
		       ![view isKindOfClass:[NSVisualEffectView class]] &&
		       ![view isKindOfClass:[GeaCanvasView class]] &&
		       ![view isKindOfClass:[GeaSlider class]] &&
		       ![view isKindOfClass:[GeaSwitch class]] &&
		       ![view isKindOfClass:[GeaStepper class]] &&
		       ![view isKindOfClass:[NSProgressIndicator class]] &&
		       ![view isKindOfClass:[GeaInputField class]];
	}
}

NSView *ensureViewForNode(int nodeId, const gea::embedded::ui::Node &node)
{
	NSNumber *key = @(nodeId);
	NSView *view = nodeIdToView()[key];
	const char *tagName = gea::embedded::ui::Tree::instance().tagName(nodeId);
	const char *inputType = gea::embedded::ui::Tree::instance().getAttribute(nodeId, "type");
	const char *control = gea::embedded::ui::Tree::instance().getAttribute(nodeId, "data-control");
	const bool checkboxButton = inputType && std::strcmp(inputType, "checkbox") == 0 && control && std::strcmp(control, "checkbox") == 0;
	if (view && (!geaViewBindingCurrent(view,nodeId) || !viewMatchesNode(view, node, tagName, inputType, checkboxButton))) {
		geaRetireNativeView(view);
		[view removeFromSuperview];
		[nodeIdToView() removeObjectForKey:key];
		view = nil;
	}
	if (view) return view;
	view = makeViewForType(node.type, tagName, node.style, inputType, checkboxButton);
	// Stamp the nodeId on the view so the root-level click handler can map
	// hit-tested NSViews back to tree nodes. Used by GeaRootClickBridge to
	// dispatch with the deepest matching node's id (event delegation —
	// the framework binds listeners on document.body and checks event.target).
	objc_setAssociatedObject(view, "gea.node_id", key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	objc_setAssociatedObject(view,"gea.node_binding",[[GeaNativeBinding alloc] initWithNode:nodeId],OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	nodeIdToView()[key] = view;
	return view;
}


// Returns true if `nodeId` is a paragraph-style inline-flow container — a
// <p> or heading whose children should AppKit-render as a single attributed
// string with real inline flow. The framework's flex layout otherwise treats
// each child as its own flex item, squeezing inline spans into 22-px slots
// that vertically chop "div" into "di" / "v".
//
// We key off tag_name rather than tree shape because the framework collapses
// `<span>text</span>` into a bare Text node — so a `<div>` containing
// `<span class="title">A</span><p>body</p>` looks structurally identical to
// a `<p>raw text <span class="x">x</span> more</p>` after lowering. tag_name
// is the only signal that survives: <p> / <h1>-<h6> mean inline flow, <div>
// means block container.
bool nodeIsInlineComposable(int nodeId)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	if (nodeId < 0 || nodeId >= tree.nodeCount()) return false;
	const Node &node = tree.node(nodeId);
	if (node.first_child < 0) return false;
	const char *tag = tree.tagName(nodeId);
	if (!tag) return false;
	const bool inlineTag = (std::strcmp(tag, "p") == 0)  ||
	                       (std::strcmp(tag, "h1") == 0) ||
	                       (std::strcmp(tag, "h2") == 0) ||
	                       (std::strcmp(tag, "h3") == 0) ||
	                       (std::strcmp(tag, "h4") == 0) ||
	                       (std::strcmp(tag, "h5") == 0) ||
	                       (std::strcmp(tag, "h6") == 0);
	if (!inlineTag) return false;
	// Still require >1 child — a paragraph with a single text run renders
	// fine via the normal Text-node path, no composition gymnastics needed.
	int count = 0;
	for (int c = node.first_child; c >= 0; c = tree.node(c).next_sibling) {
		const Node &cn = tree.node(c);
		// Anything beyond inline-style content (Text, or a View whose own
		// descendants are all Text) means this isn't a pure inline run.
		if (cn.type == NodeType::Text) { ++count; continue; }
		if (cn.type != NodeType::View) return false;
		if (cn.first_child < 0) return false;
		for (int gc = cn.first_child; gc >= 0; gc = tree.node(gc).next_sibling) {
			if (tree.node(gc).type != NodeType::Text) return false;
		}
		++count;
	}
	return count >= 2;
}

// Walk `nodeId`'s inline subtree and append run-attributed text. `inheritColor`
// supplies the foreground color when the child doesn't set its own. Text
// decoration stays per run so AppKit can place underline/strike natively.
void appendInlineRuns(NSMutableAttributedString *out, int nodeId,
                      NSFont *parentFont, NSColor *parentColor, NSColor *parentBackground = nil, int lineHeight = 0)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);
	if (node.type == NodeType::Text) {
		if (node.text.empty()) return;
		NSString *str = displayText(node);
		NSColor *col = parentColor;
		NSFont *font = parentFont;
		// Text node style is already resolved by the framework's CSS cascade
		// (color/font_id/font_size on a text child come from its <span>
		// ancestor's class). When the framework has filled them in we use
		// them; otherwise we keep the parent's value as the inherited default.
		if (node.style.text_color != 0) {
			col = gea::macos::nativeToNSColor(node.style.text_color);
		}
		NSFont *resolved = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
		if (resolved) font = resolved;
		NSMutableDictionary *attrs = textAttributes(font, col, node.style.text_decoration);
		if (node.style.letter_spacing != 0) attrs[NSKernAttributeName] = @(gea::macos::letterSpacingKern(node.style.letter_spacing));
		if (parentBackground) attrs[NSBackgroundColorAttributeName] = parentBackground;
		// A <span> holding only text compiles to a styled Text node, so its own
		// background (a transcript's word being played) is on the run itself.
		NSColor *own = nil;
		if (node.style.has_bg && node.style.bg_alpha > 0) {
			CGColorRef bg = createStyleCGColor(node.style.bg_color, node.style.bg_alpha);
			own = [NSColor colorWithCGColor:bg];
			CGColorRelease(bg);
		}
		const NSUInteger start = out.length;
		[out appendAttributedString:[[NSAttributedString alloc] initWithString:str attributes:attrs]];
		if (own) {
			// The fill hugs the glyphs: a word's trailing space stays unpainted.
			NSUInteger length = str.length;
			while (length > 0 && [str characterAtIndex:length - 1] == ' ') length--;
			if (length > 0) [out addAttribute:NSBackgroundColorAttributeName value:own range:NSMakeRange(start, length)];
		}
		return;
	}
	// Inline View (span). Resolve its own color/font once and recurse into
	// children with those as the new inherited values.
	NSColor *col = parentColor;
	NSFont *font = parentFont;
	if (node.style.text_color != 0) {
		col = gea::macos::nativeToNSColor(node.style.text_color);
	}
	NSFont *resolved = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
	if (resolved) font = resolved;
	NSColor *background = parentBackground;
	if (node.style.has_bg && node.style.bg_alpha > 0) {
		CGColorRef bg = createStyleCGColor(node.style.bg_color, node.style.bg_alpha);
		background = [NSColor colorWithCGColor:bg];
		CGColorRelease(bg);
	}
	for (int c = node.first_child; c >= 0; c = tree.node(c).next_sibling) {
		appendInlineRuns(out, c, font, col, background, lineHeight);
	}
}

// Make the parent node render as a single NSTextField holding the composite
// attributed string built from all its inline descendants. Hides any per-child
// NSViews so they don't double-render on top. Returns the field for sizing.
// The attributed string an inline paragraph draws as: every child's runs in
// order, word wrapped at the paragraph's line height. `runs` (when given)
// collects [start, length, child] for each child that drew characters.
NSMutableAttributedString *inlineCompositeString(int nodeId, NSMutableArray<NSArray<NSNumber *> *> *runs)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);
	NSFont *parentFont = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
	NSColor *parentColor = gea::macos::nativeToNSColor(node.style.text_color);
	NSMutableAttributedString *composite = [[NSMutableAttributedString alloc] init];
	for (int c = node.first_child; c >= 0; c = tree.node(c).next_sibling) {
		const NSUInteger start = composite.length;
		appendInlineRuns(composite, c, parentFont, parentColor, nil, node.style.line_height);
		if (runs && composite.length > start) [runs addObject:@[@(start), @(composite.length - start), @(c)]];
	}
	NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
	ps.lineBreakMode = NSLineBreakByWordWrapping;
	if (node.style.line_height > 0) {
		ps.minimumLineHeight = node.style.line_height;
		ps.maximumLineHeight = node.style.line_height;
	}
	ps.alignment = node.style.text_align == 1 ? NSTextAlignmentCenter : node.style.text_align == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
	[composite addAttribute:NSParagraphStyleAttributeName value:ps range:NSMakeRange(0, composite.length)];
	return composite;
}

NSTextField *renderInlineComposition(int nodeId, NSView *parentNSView,
                                     int parentAbsX, int parentAbsY, int parentHeight,
                                     NSMutableSet<NSNumber *> *unseen)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);

	// Reuse a single NSTextField stashed on the parent's NSView so re-renders
	// don't pile up subviews. Tagged with the parent nodeId so unseen-cleanup
	// doesn't sweep it.
	GeaLabelTextField *field = objc_getAssociatedObject(parentNSView, "gea.inline_field");
	if (!field) {
		field = [[GeaLabelTextField alloc] initWithFrame:NSZeroRect];
		field.bezeled = NO;
		field.bordered = NO;
		field.drawsBackground = NO;
		field.editable = NO;
		field.selectable = NO;
		field.usesSingleLineMode = NO;
		field.lineBreakMode = NSLineBreakByWordWrapping;
		field.cell.wraps = YES;
		field.cell.truncatesLastVisibleLine = NO;
		[field setWantsLayer:YES];
		[parentNSView addSubview:field];
		objc_setAssociatedObject(parentNSView, "gea.inline_field", field, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}

	// Which characters each child drew, so a press on the field reaches the
	// child under it (inlineRunNodeAt): a word of a transcript, each its own
	// span with its own click handler, drawn as one wrapping paragraph.
	NSMutableArray<NSArray<NSNumber *> *> *runs = [NSMutableArray array];
	NSMutableAttributedString *composite = inlineCompositeString(nodeId, runs);
	objc_setAssociatedObject(field, "gea.inline_runs", runs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	// CSS half-leading, as applyTextProps centres a lone field's lines.
	CGFloat raise = 0;
	if (node.style.line_height > 0) {
		NSFont *font = gea::macos::fontForId(node.style.font_id, node.style.font_size, node.style.font_weight, node.style.font_stretch);
		if (font) raise = std::max<CGFloat>(0, (node.style.line_height - (font.ascender - font.descender + font.leading)) / 2);
	}
	((GeaTextCell *)field.cell).baselineRaise = raise;
	((GeaTextCell *)field.cell).contentInsets = NSEdgeInsetsMake(
	    node.style.padding[0] + computedBorderWidth(node.style, 0),
	    node.style.padding[3] + computedBorderWidth(node.style, 3),
	    node.style.padding[2] + computedBorderWidth(node.style, 2),
	    node.style.padding[1] + computedBorderWidth(node.style, 1));

	field.attributedStringValue = composite;
	// Fill the parent's content box. The framework already laid the parent
	// out wide enough for its children to flow, so AppKit's wrap point will
	// match that available width.
	field.frame = NSMakeRect(0, 0, parentNSView.bounds.size.width, parentNSView.bounds.size.height);
	field.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

	// Mark every per-child view stale so the unseen-sweep removes them this
	// frame — composition replaces per-child rendering entirely.
	for (int c = node.first_child; c >= 0; c = tree.node(c).next_sibling) {
		(void)parentAbsX; (void)parentAbsY; (void)parentHeight;  // unused here
		[unseen addObject:@(c)];
	}
	return field;
}

// Where a child paints among its siblings, as CSS stacks them: negative
// z-index, then the flow, then positioned boxes (and flex/grid items with a
// z-index of 0), then positive z-index, each layer in document order -- the
// engine's own ChildZSorter key (render.cpp).
long long childStackRank(const gea::embedded::ui::Node &parent, const gea::embedded::ui::Node &child, int order)
{
	using namespace gea::embedded::ui;
	const auto &s = child.computedStyle();
	const bool positioned = s.position != 0;
	const auto &ps = parent.computedStyle();
	const bool item = !isOutOfFlowPosition(s.position) && (ps.display == kDisplayFlex || isDisplayGrid(ps));
	const int level = !s.z_index_auto && (positioned || item) ? s.z_index : 0;
	const int phase = level < 0 ? 0 : level > 0 ? 3 : (positioned || (item && !s.z_index_auto)) ? 2 : 1;
	return ((long long)phase << 48) + ((long long)(level + 32768) << 24) + order;
}

NSComparisonResult compareStackRank(NSView *a, NSView *b, void *context)
{
	const auto &ranks = *static_cast<const std::vector<std::pair<NSView *, long long>> *>(context);
	long long ra = 0, rb = 0;
	for (const auto &entry : ranks) {
		if (entry.first == a) ra = entry.second;
		if (entry.first == b) rb = entry.second;
	}
	return ra < rb ? NSOrderedAscending : ra > rb ? NSOrderedDescending : NSOrderedSame;
}

// AppKit draws sibling views in subview order, and a view is appended on top
// when it is created, wherever its node sits. Without this a later sibling
// covered a raised one (a dropdown menu opened under a button sank beneath
// the content after the button), and a node inserted before a sibling drew
// over it. Views that are not a child node's (an inline text field, a scroll
// view's own parts) stay below them, in the order they had.
void stackChildViews(NSView *container, int nodeId)
{
	using namespace gea::embedded::ui;
	NSArray<NSView *> *subviews = container.subviews;
	if (subviews.count < 2) return;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);
	std::vector<std::pair<int, int>> orders;  // child node, document order
	int order = 0;
	for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling) orders.push_back({child, order++});
	std::vector<std::pair<NSView *, long long>> ranks;
	ranks.reserve(subviews.count);
	bool sorted = true;
	long long previous = std::numeric_limits<long long>::min();
	for (NSUInteger i = 0; i < subviews.count; ++i) {
		NSView *view = subviews[i];
		NSNumber *bound = objc_getAssociatedObject(view, "gea.node_id");
		long long rank = (long long)i - (long long)subviews.count;  // below every child, in place
		if (bound) {
			for (const auto &entry : orders) {
				if (entry.first != bound.intValue) continue;
				rank = childStackRank(node, tree.node(entry.first), entry.second);
				break;
			}
		}
		if (rank < previous) sorted = false;
		previous = rank;
		ranks.push_back({view, rank});
	}
	if (sorted) return;
	[container sortSubviewsUsingFunction:compareStackRank context:&ranks];
}

// A scoped `<window>` sync (MacosRenderer::syncWindowChanges) walks re-laid
// boxes with this set: a node marked in it changed and has its whole subtree
// applied; any other node whose view is bound, in place and at the same frame
// only moved nothing and is passed over to its children. Re-applying every
// style of every node (layer colours, fonts, attributed strings) is what made
// a window with a long list cost a frame per change.
const std::vector<char> *g_syncChangedOnly = nullptr;

void syncRecursive(int nodeId, NSView *parent, int parentAbsX, int parentAbsY, int parentHeight,
                   NSMutableSet<NSNumber *> *unseen)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	if (nodeId < 0 || nodeId >= tree.nodeCount()) return;
	const Node &node = tree.node(nodeId);
	if (isStructuralNodeType(node.type)) return;
	// A `<window>` subtree renders into its own NSWindow (macos_windows.mm),
	// never inline; left unvisited, any view it had here is swept.
	if (isDetachedRoot(node)) return;

	NSNumber *key = @(nodeId);
	[unseen removeObject:key];

	struct ChangedOnlyScope {
		const std::vector<char> *saved = g_syncChangedOnly;
		~ChangedOnlyScope() { g_syncChangedOnly = saved; }
	} changedOnlyScope;
	NSView *view = nil;
	if (const std::vector<char> *changed = g_syncChangedOnly) {
		if (nodeId < static_cast<int>(changed->size()) && (*changed)[nodeId]) {
			g_syncChangedOnly = nullptr;
		} else {
			NSView *existing = nodeIdToView()[key];
			if (existing && existing.superview == parent && geaViewBindingCurrent(existing, nodeId) &&
			    NSEqualRects(existing.frame, frameForNode(node, parentAbsX, parentAbsY, parentHeight)))
				view = existing;
		}
	}
	const bool unchanged = view != nil;
	if (!unchanged) {
		view = ensureViewForNode(nodeId, node);
		if (view.superview != parent) {
			[view removeFromSuperview];
			[parent addSubview:view];
		}
		applyViewStyle(view, node, parentAbsX, parentAbsY, parentHeight);
		applyTypeSpecificProps(view, node, nodeId);
	} else if (isScrollView(view) && !objc_getAssociatedObject(view, "gea.text_view")) {
		// Its content may have grown with the boxes inside it.
		applyScrollContentSize((NSScrollView *)view, node);
	}

	// Plain text NSButtons render their own title from the Text child we read
	// in applyButtonProps; materializing that Text child as an NSTextField on
	// top would be a redundant overlay. Rich buttons (containing <svg>, <span>,
	// toggle tracks, icons, etc.) descend normally so their subviews render.
	if (node.type == NodeType::Button && !buttonHasRichChildren(tree, node)) return;
#if GEA_UI_SVG
	if (gea::embedded::ui::svg::isRoot(node)) return;
#endif
	if ([view isKindOfClass:[GeaPopUp class]]) return;

	// `<textarea>` owns its NSTextView as its only descendant — JSX children
	// (if any were authored) would otherwise be pushed inside NSTextView and
	// confuse text layout. The node's text content flows through the `value`
	// attribute, not via DOM children.
	if (isScrollView(view) && objc_getAssociatedObject(view, "gea.text_view")) return;

	// Inline composition path: parents like <p>{text}<span>...</span>{text}
	// render correctly only when AppKit gets the whole run as a single
	// attributed string. Detect that shape and short-circuit per-child
	// recursion in favour of one composite NSTextField on this view.
	if (node.type == NodeType::View && nodeIsInlineComposable(nodeId)) {
		if (!unchanged) {
			renderInlineComposition(nodeId, view, parentAbsX, parentAbsY, parentHeight, unseen);
		} else {
			// Its runs keep their views: keep them out of the stale sweep.
			for (int id = node.first_child; id >= 0;) {
				[unseen removeObject:@(id)];
				if (tree.node(id).first_child >= 0) {
					id = tree.node(id).first_child;
					continue;
				}
				while (id != nodeId && tree.node(id).next_sibling < 0) id = tree.node(id).parent;
				if (id == nodeId) break;
				id = tree.node(id).next_sibling;
			}
		}
		return;
	}

	// Scrollable containers (VirtualList OR View with overflow:scroll) attach
	// children to the NSScrollView's documentView. parentHeight for those
	// children is the document's scrollable height so y-flip happens against
	// the full scroll content, not just the visible window. The children's
	// absolute coords use the node's own (layout.x, layout.y) because the
	// scroll document logically starts where the node starts.
	NSView *parentForChildren = view;
	int parentHeightForChildren = node.layout.height;
	int parentAbsXForChildren = node.layout.x;
	int parentAbsYForChildren = node.layout.y;
	if (isScrollView(view)) {
		NSScrollView *sv = (NSScrollView *)view;
		parentForChildren = sv.documentView ?: view;
		parentHeightForChildren = node.layout.scroll_content_height > 0
		                              ? node.layout.scroll_content_height
		                              : node.layout.height;
		// The engine lays children out at their scrolled position; the document
		// view is already scrolled by AppKit, so place them in document space.
		parentAbsYForChildren = node.layout.y - tree.scrollTop(nodeId);
	}

	for (int child = node.first_child; child >= 0; child = tree.node(child).next_sibling) {
		syncRecursive(child, parentForChildren, parentAbsXForChildren, parentAbsYForChildren,
		              parentHeightForChildren, unseen);
	}
	// An insert or a removal marks the parent changed, so an unchanged node
	// still has its children in order.
	if (!unchanged) stackChildViews(parentForChildren, nodeId);
}

// Where `nodeId`'s children are placed, as syncRecursive places them: the
// container view and the absolute origin and height their frames are taken
// against. False when the node has no bound view that holds child views.
bool childPlacement(int nodeId, NSView *__strong *container, int *absX, int *absY, int *height)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);
	NSView *view = nodeIdToView()[@(nodeId)];
	if (!view || !geaViewBindingCurrent(view, nodeId)) return false;
	*container = view;
	*absX = node.layout.x;
	*absY = node.layout.y;
	*height = node.layout.height;
	if (isScrollView(view)) {
		if (objc_getAssociatedObject(view, "gea.text_view")) return false;
		*container = ((NSScrollView *)view).documentView ?: view;
		*height = node.layout.scroll_content_height > 0 ? node.layout.scroll_content_height : node.layout.height;
		*absY = node.layout.y - tree.scrollTop(nodeId);
	}
	return true;
}

void collectBoundViews(NSView *view, NSMutableSet<NSNumber *> *into)
{
	if (NSNumber *bound = objc_getAssociatedObject(view, "gea.node_id")) [into addObject:bound];
	for (NSView *child in view.subviews) collectBoundViews(child, into);
}

}  // namespace

bool MacosRenderer::syncWindowChanges(const SyncRoot *roots, unsigned long count, const std::vector<int> &changed,
                                      const std::vector<int> &relaid)
{
	const GeaSyncDepthScope syncScope;
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const int nodeCount = tree.nodeCount();
	if (changed.empty() && relaid.empty()) return true;
	// Each change is synced from the nearest node that renders its subtree as
	// one: a button draws its label, a select its options, a textarea its text
	// and an inline paragraph its runs. Nodes in no `<window>` of `roots`, or
	// under a node that renders nothing, are left out.
	std::vector<char> marked(static_cast<size_t>(nodeCount), 0);
	std::vector<char> start(static_cast<size_t>(nodeCount), 0);
	std::vector<int> starts;
	auto anchorOf = [&](int node) -> int {
		if (node < 0 || node >= nodeCount) return -1;
		int anchor = node;
		for (int id = node, left = nodeCount; left > 0 && id >= 0 && id < nodeCount; --left, id = tree.node(id).parent) {
			const Node &n = tree.node(id);
			if (isDetachedRoot(n)) return id == node ? -1 : anchor;
			if (isStructuralNodeType(n.type)) return -1;
			const char *tag = tree.tagName(id);
			if (n.type == NodeType::Button || (tag && (std::strcmp(tag, "select") == 0 || std::strcmp(tag, "textarea") == 0)) ||
			    (id != node && n.type == NodeType::View && nodeIsInlineComposable(id)))
				anchor = id;
		}
		return -1;
	};
	for (const int node : changed) {
		const int anchor = anchorOf(node);
		if (anchor < 0) continue;
		marked[anchor] = 1;
		if (!start[anchor]) { start[anchor] = 1; starts.push_back(anchor); }
	}
	for (const int node : relaid) {
		const int anchor = anchorOf(node);
		if (anchor < 0 || start[anchor]) continue;
		start[anchor] = 1;
		starts.push_back(anchor);
	}

	NSMutableSet<NSNumber *> *unseen = [NSMutableSet set];
	struct Walk { int node; NSView *container; int x, y, height; };
	std::vector<Walk> walks;
	for (const int node : starts) {
		bool covered = false;
		for (int id = tree.node(node).parent, left = nodeCount; !covered && left > 0 && id >= 0 && id < nodeCount; --left, id = tree.node(id).parent)
			covered = start[id];
		if (covered) continue;
		const int parent = tree.node(node).parent;
		Walk walk{node, nil, 0, 0, 0};
		if (isDetachedRoot(tree.node(parent))) {
			for (unsigned long i = 0; i < count && !walk.container; i++)
				if (roots[i].focusRoot == parent && roots[i].node == node) {
					walk.container = roots[i].view;
					walk.x = roots[i].originX;
					walk.y = roots[i].originY;
					walk.height = static_cast<int>(roots[i].view.bounds.size.height);
				}
			if (!walk.container) return false;
		} else {
			NSView *container = nil;
			if (!childPlacement(parent, &container, &walk.x, &walk.y, &walk.height)) return false;
			walk.container = container;
		}
		if (NSView *existing = nodeIdToView()[@(node)]) collectBoundViews(existing, unseen);
		walks.push_back(walk);
	}
	for (const Walk &walk : walks) {
		g_syncChangedOnly = &marked;
		syncRecursive(walk.node, walk.container, walk.x, walk.y, walk.height, unseen);
		g_syncChangedOnly = nullptr;
	}
	for (NSNumber *gone in unseen) {
		NSView *v = nodeIdToView()[gone];
		geaRetireNativeView(v);
		[v removeFromSuperview];
		[nodeIdToView() removeObjectForKey:gone];
	}
	return true;
}

MacosRenderer &MacosRenderer::instance()
{
	static MacosRenderer r;
	return r;
}

namespace {
const char *wheelPhaseName(NSEventPhase phase)
{
	if (phase & NSEventPhaseMayBegin) return "mayBegin";
	if (phase & NSEventPhaseBegan) return "began";
	if (phase & (NSEventPhaseChanged | NSEventPhaseStationary)) return "changed";
	if (phase & NSEventPhaseEnded) return "ended";
	if (phase & NSEventPhaseCancelled) return "cancelled";
	return "";
}
// The node a trackpad gesture began over. Like browsers' wheel-transaction
// latching, every later event of that gesture (and its momentum tail) targets
// it even after the content scrolled a different row under the pointer.
gea::framework::events::EventTarget g_wheelLatch;
// The gesture began over the view of a host extension: all of it goes there,
// also once an element is under the pointer.
bool g_wheelLeftToExtension = false;
}  // namespace

bool dispatchWheelEvent(NSEvent *event, NSWindow *window, CGPoint locationInWindow)
{
	using gea::framework::events::PointerEvent;
	using gea::framework::events::PointerEventType;
	auto &tree = gea::embedded::ui::Tree::instance();
	// No `wheel` listener anywhere: AppKit's own scrolling, untouched.
	if (!event || event.type != NSEventTypeScrollWheel || !tree.hasListenersForType("wheel")) return false;
	const NSEventPhase phase = event.phase;
	const NSEventPhase momentum = event.momentumPhase;
	const bool begins = (phase & (NSEventPhaseMayBegin | NSEventPhaseBegan)) != 0;
	const bool inGesture = phase != NSEventPhaseNone || momentum != NSEventPhaseNone;
	if (begins || !inGesture) g_wheelLeftToExtension = false;
	else if (g_wheelLeftToExtension) return false;
	NSView *content = window.contentView;
	if (!content) return false;
	NSView *frame = content.superview;
	NSView *hit = [content hitTest:frame ? [frame convertPoint:locationInWindow fromView:nil] : NSPoint(locationInWindow)];
	// Tree coordinates come from the Gea root that owns the hit view, exactly
	// as GeaRootClickBridge computes them for presses.
	NSView *root = nil;
	GeaRootClickBridge *bridge = nil;
	for (NSView *v = hit; v; v = v.superview) {
		if ((bridge = objc_getAssociatedObject(v, "gea.root_click_bridge"))) { root = v; break; }
	}
	if (!root) return false;
	if (isExtensionHit(root, hit)) {
		// Of a gesture that began in the interface, the rest stays there.
		if (begins || !inGesture || !g_wheelLatch.valid()) {
			g_wheelLeftToExtension = inGesture;
			g_wheelLatch = gea::framework::events::EventTarget(-1);
			return false;
		}
	}
	const NSPoint inRoot = [root convertPoint:locationInWindow fromView:nil];
	const int x = static_cast<int>(std::lround(inRoot.x)) + bridge.originX;
	const int y = static_cast<int>(std::lround(root.bounds.size.height - inRoot.y)) + bridge.originY;

	int target = nodeIdForView(hit);
	if (begins) {
		g_wheelLatch = gea::framework::events::EventTarget(target);
	} else if (inGesture && g_wheelLatch.valid()) {
		target = g_wheelLatch.id();
	}
	if (target < 0 || target >= tree.nodeCount()) return false;

	PointerEvent ev{};
	ev.type = PointerEventType::Wheel;
	ev.targetId = target;
	ev.x = ev.clientX = ev.pageX = ev.screenX = x;
	ev.y = ev.clientY = ev.pageY = ev.screenY = y;
	// AppKit reports how the CONTENT moves (positive scrollingDeltaY = content
	// moves down); the web reports where the VIEWPORT goes (positive deltaY =
	// scroll toward what is below). Invert, as Safari and Chrome do. A notched
	// mouse wheel reports lines; NSScrollView's default line is 10pt.
	const double scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0;
	ev.deltaX = -event.scrollingDeltaX * scale;
	ev.deltaY = -event.scrollingDeltaY * scale;
	ev.deltaMode = 0;
	ev.wheelPhase = wheelPhaseName(phase);
	ev.momentumPhase = wheelPhaseName(momentum);
	const NSEventModifierFlags flags = event.modifierFlags;
	ev.altKey = (flags & NSEventModifierFlagOption) != 0;
	ev.ctrlKey = (flags & NSEventModifierFlagControl) != 0;
	ev.metaKey = (flags & NSEventModifierFlagCommand) != 0;
	ev.shiftKey = (flags & NSEventModifierFlagShift) != 0;
	ev.bubbles = true;
	ev.cancelable = true;
	tree.dispatchEvent(ev);
	return static_cast<bool>(ev.defaultPrevented);
}

namespace {
// Install the centralized press/click handler on a root container once.
// Idempotent via an associated object so repeated sync passes don't stack
// recognizers. The tree origin is refreshed on every pass: a pane's layout
// origin moves when its split is resized.
void ensureRootClickBridge(NSView *parentForRoot, int originX, int originY)
{
	GeaRootClickBridge *bridge = objc_getAssociatedObject(parentForRoot, "gea.root_click_bridge");
	if (!bridge) {
		bridge = [[GeaRootClickBridge alloc] init];
		bridge.rootView = parentForRoot;
		objc_setAssociatedObject(parentForRoot, "gea.root_click_bridge", bridge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		// NSPressGestureRecognizer (not NSClickGestureRecognizer) — we need the
		// began/changed/ended state transitions so press-and-hold and drag
		// semantics work. minimumPressDuration=0 fires began immediately on
		// mouseDown.
		NSPressGestureRecognizer *gr =
		    [[NSPressGestureRecognizer alloc] initWithTarget:bridge action:@selector(fire:)];
		gr.minimumPressDuration = 0;
		gr.allowableMovement = 10000;  // don't cancel on drag — keep the press
		// The delegate declines clicks on editable text controls so they focus and
		// edit natively instead of being swallowed by this recognizer.
		gr.delegate = bridge;
		[parentForRoot addGestureRecognizer:gr];
		// The same for the secondary (right) button: its own pointer events.
		bridge.secondaryNodeId = -1;
		NSPressGestureRecognizer *secondary =
		    [[NSPressGestureRecognizer alloc] initWithTarget:bridge action:@selector(fireSecondary:)];
		secondary.buttonMask = 0x2;
		secondary.minimumPressDuration = 0;
		secondary.allowableMovement = 10000;
		secondary.delegate = bridge;
		[parentForRoot addGestureRecognizer:secondary];
	}
	// One app-wide scroll monitor delivers `wheel` before AppKit routes the
	// event to the view under the pointer (and up to its NSScrollView). A
	// listener's preventDefault() drops the event; otherwise it continues
	// unchanged, so native scrolling and momentum are untouched.
	//
	// A trackpad gesture's `began` event is held back until the gesture's first
	// moving event, as browsers decide a wheel transaction on its first event:
	// AppKit latches the whole gesture to the scroll view that sees `began`, so
	// a listener that calls preventDefault() as soon as it can tell the swipe is
	// its own (a row sliding sideways) would otherwise still have the list
	// scrolling under it. When that first moving event is not prevented, the
	// held `began` is delivered first and scrolling proceeds untouched.
	static NSEvent *heldBegan = nil;
	static id wheelMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
	                                                              handler:^NSEvent *(NSEvent *event) {
		const bool prevented = dispatchWheelEvent(event, event.window, event.locationInWindow);
		const NSEventPhase phase = event.phase;
		static const bool trace = std::getenv("GEA_MACOS_SCROLL_TRACE") != nullptr;
		if (trace)
			std::fprintf(stderr, "[gea.scroll] wheel t=%.1f phase=%s momentum=%s dy=%.1f precise=%d prevented=%d held=%d\n",
			             event.timestamp * 1000.0, wheelPhaseName(phase), wheelPhaseName(event.momentumPhase),
			             event.scrollingDeltaY, event.hasPreciseScrollingDeltas, prevented, heldBegan != nil);
		if (phase & NSEventPhaseBegan) {
			heldBegan = nil;
			if (prevented) return nil;
			// Nothing here can prevent it: no listener, or it is an extension's.
			if (g_wheelLeftToExtension || !gea::embedded::ui::Tree::instance().hasListenersForType("wheel")) return event;
			heldBegan = event;
			return nil;
		}
		NSEvent *held = heldBegan;
		heldBegan = nil;
		if (prevented) return nil;
		// Local monitors run as events are dequeued; sending the held event to
		// its window directly does not come back through this monitor.
		if (held && phase != NSEventPhaseNone) [held.window sendEvent:held];
		return event;
	}];
	(void)wheelMonitor;
	bridge.originX = originX;
	bridge.originY = originY;
}
}  // namespace

void MacosRenderer::syncChanged(NSView *parentForRoot, int rootNodeId, const std::vector<int> &changed)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const int nodeCount = tree.nodeCount();
	// Each change restyles the nearest node that renders its subtree as one
	// (syncWindowChanges' rule): a button draws its label, a select its
	// options, a textarea its text and an inline paragraph its runs.
	std::vector<char> marked(static_cast<size_t>(nodeCount), 0);
	for (const int node : changed) {
		if (node < 0 || node >= nodeCount) continue;
		int anchor = node;
		for (int id = node, left = nodeCount; left > 0 && id >= 0 && id < nodeCount; --left, id = tree.node(id).parent) {
			const Node &n = tree.node(id);
			if (isDetachedRoot(n) || isStructuralNodeType(n.type)) { anchor = -1; break; }
			const char *tag = tree.tagName(id);
			if (n.type == NodeType::Button || (tag && (std::strcmp(tag, "select") == 0 || std::strcmp(tag, "textarea") == 0)) ||
			    (id != node && n.type == NodeType::View && nodeIsInlineComposable(id)))
				anchor = id;
		}
		if (anchor >= 0) marked[static_cast<size_t>(anchor)] = 1;
	}
	g_syncChangedOnly = &marked;
	sync(parentForRoot, rootNodeId);
	g_syncChangedOnly = nullptr;
}

static gea::embedded::ui::NativeFocusResult requestFocusNode(gea::embedded::ui::NodeHandle node,bool focus);

// An input that mounted with `autoFocus` takes focus once its view exists, as
// one does on the web; so does a focus() that came before the view did.
static void applyDeferredFocus(NSSet<NSNumber *> *before)
{
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	for (NSNumber *key in nodeIdToView()) {
		if ([before containsObject:key]) continue;
		const int id = key.intValue;
		if (id < 0 || id >= tree.nodeCount()) continue;
		const char *autofocus = tree.getAttribute(id, "autofocus");
		if (autofocus && *autofocus && std::strcmp(autofocus, "false") != 0) geaDeferredFocus = NodeHandle(id);
	}
	if (!geaDeferredFocus.valid()) return;
	const NodeHandle node = geaDeferredFocus;
	if (!node.isConnected()) { geaDeferredFocus = {}; return; }
	if (!nodeIdToView()[@(node.id())]) return;
	geaDeferredFocus = {};
	if (requestFocusNode(node, true) == NativeFocusResult::accepted) Tree::instance().setActiveInput(node.id());
}

void MacosRenderer::sync(NSView *parentForRoot, int rootNodeId)
{
	const GeaSyncDepthScope syncScope;
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	if (rootNodeId < 0 || rootNodeId >= tree.nodeCount()) return;

	GeaNativeBinding*rootBinding=objc_getAssociatedObject(parentForRoot,"gea.focus_root_binding");
	if(!rootBinding||!gea::framework::identity::current(rootNodeId,rootBinding->owner)||rootBinding->nodeId!=rootNodeId){geaClearFocusedView(parentForRoot);objc_setAssociatedObject(parentForRoot,"gea.focus_root_binding",[[GeaNativeBinding alloc]initWithNode:rootNodeId],OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
	ensureRootClickBridge(parentForRoot, 0, 0);

	// Mark every existing entry stale; syncRecursive removes the keys it
	// touches. Anything still in the set after the walk corresponds to a
	// node that was removed from the tree (or moved out of the subtree
	// rooted at rootNodeId) — drop the NSView for it.
	NSMutableSet<NSNumber *> *unseen =
	    [NSMutableSet setWithArray:[nodeIdToView() allKeys]];

	const int parentHeight = static_cast<int>(parentForRoot.bounds.size.height);
	// Root's parent is the AppKit contentView. The root's own layout.x/y act
	// as document origin (0,0 for typical apps that fill the window), so we
	// pass (0, 0) as the parent-absolute-origin baseline.
	NSSet<NSNumber *> *before = [NSSet setWithArray:[nodeIdToView() allKeys]];
	syncRecursive(rootNodeId, parentForRoot, 0, 0, parentHeight, unseen);

	for (NSNumber *gone in unseen) {
		NSView *v = nodeIdToView()[gone];
		geaRetireNativeView(v);
		[v removeFromSuperview];
		[nodeIdToView() removeObjectForKey:gone];
	}
	applyDeferredFocus(before);
}

bool MacosRenderer::redrawCanvases(const std::vector<int> &canvasNodeIds)
{
	for (int id : canvasNodeIds) {
		NSView *view = nodeIdToView()[@(id)];
		if (![view isKindOfClass:[GeaCanvasView class]]) return false;
		[view setNeedsDisplay:YES];
	}
	return true;
}

void MacosRenderer::syncPanes(NSArray *paneViews, const int *rootNodeIds)
{
	const GeaSyncDepthScope syncScope;
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	const NSUInteger paneCount = paneViews.count;

	// One combined unseen set across ALL panes. If we instead called sync()
	// per pane, each call would sweep every map entry it didn't visit —
	// evicting the other panes' views. Build the stale set once, un-mark
	// across every pane walk, then sweep what's left.
	NSMutableSet<NSNumber *> *unseen =
	    [NSMutableSet setWithArray:[nodeIdToView() allKeys]];

	for (NSUInteger i = 0; i < paneCount; i++) {
		NSView *paneView = paneViews[i];
		const int rootNodeId = rootNodeIds[i];
		if (rootNodeId < 0 || rootNodeId >= tree.nodeCount()) continue;
		const int parentHeight = static_cast<int>(paneView.bounds.size.height);
		// Each pane node's own layout.x/y act as its document origin, so the
		// pane's children land relative to the pane container's top-left.
		const Node &paneNode = tree.node(rootNodeId);
		ensureRootClickBridge(paneView, paneNode.layout.x, paneNode.layout.y);
		syncRecursive(rootNodeId, paneView, paneNode.layout.x, paneNode.layout.y, parentHeight, unseen);
	}

	for (NSNumber *gone in unseen) {
		NSView *v = nodeIdToView()[gone];
		geaRetireNativeView(v);
		[v removeFromSuperview];
		[nodeIdToView() removeObjectForKey:gone];
	}
}

void MacosRenderer::syncRoots(const SyncRoot *roots, unsigned long count)
{
	const GeaSyncDepthScope syncScope;
	using namespace gea::embedded::ui;
	Tree &tree = Tree::instance();
	NSMutableSet<NSNumber *> *unseen = [NSMutableSet setWithArray:[nodeIdToView() allKeys]];
	std::vector<int> kept;
	for (unsigned long i = 0; i < count; i++) {
		const SyncRoot &root = roots[i];
		NSView *view = root.view;
		if (!view || root.node < 0 || root.node >= tree.nodeCount()) continue;
		if (root.keep) {
			kept.push_back(root.node);
			continue;
		}
		if (root.focusRoot >= 0) {
			GeaNativeBinding *binding = objc_getAssociatedObject(view, "gea.focus_root_binding");
			if (!binding || !gea::framework::identity::current(root.focusRoot, binding->owner) || binding->nodeId != root.focusRoot) {
				geaClearFocusedView(view);
				objc_setAssociatedObject(view, "gea.focus_root_binding", [[GeaNativeBinding alloc] initWithNode:root.focusRoot],
				                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			}
		}
		ensureRootClickBridge(view, root.originX, root.originY);
		syncRecursive(root.node, view, root.originX, root.originY, static_cast<int>(view.bounds.size.height), unseen);
	}
	// A kept root's views were not visited; they are not gone.
	if (!kept.empty()) {
		NSMutableArray<NSNumber *> *stillThere = [NSMutableArray array];
		for (NSNumber *key in unseen) {
			const int nodeId = key.intValue;
			for (int id = nodeId, left = tree.nodeCount(); left > 0 && id >= 0 && id < tree.nodeCount(); --left, id = tree.node(id).parent) {
				if (std::find(kept.begin(), kept.end(), id) != kept.end()) {
					[stillThere addObject:key];
					break;
				}
			}
		}
		for (NSNumber *key in stillThere) [unseen removeObject:key];
	}
	for (NSNumber *gone in unseen) {
		NSView *v = nodeIdToView()[gone];
		geaRetireNativeView(v);
		[v removeFromSuperview];
		[nodeIdToView() removeObjectForKey:gone];
	}
}

int nodeAtWindowPoint(NSWindow *window, CGPoint locationInWindow, int *treeX, int *treeY)
{
	NSView *content = window.contentView;
	if (!content) return -1;
	NSView *frame = content.superview;
	NSView *hit = [content hitTest:frame ? [frame convertPoint:locationInWindow fromView:nil] : NSPoint(locationInWindow)];
	for (NSView *v = hit; v; v = v.superview) {
		GeaRootClickBridge *bridge = objc_getAssociatedObject(v, "gea.root_click_bridge");
		if (!bridge) continue;
		const NSPoint inRoot = [v convertPoint:locationInWindow fromView:nil];
		if (treeX) *treeX = static_cast<int>(std::lround(inRoot.x)) + bridge.originX;
		if (treeY) *treeY = static_cast<int>(std::lround(v.bounds.size.height - inRoot.y)) + bridge.originY;
		return nodeIdForView(hit);
	}
	return -1;
}

void MacosRenderer::teardown()
{
	for (NSView *v in [nodeIdToView() allValues]) {
		geaRetireNativeView(v);
		[v removeFromSuperview];
	}
	[nodeIdToView() removeAllObjects];
}

// macos_windows.mm defines the real one; renderer-only builds (the native
// harness tests) have no hosted windows to focus.
extern "C" __attribute__((weak)) bool gea_macos_focus_hosted_window(int) { return false; }

void nativeRootFocusChanged(NSView*view,bool focused,int node){
 if(!focused){geaNativeFocusEnded(view);return;}
 GeaNativeBinding*root=objc_getAssociatedObject(view,"gea.focus_root_binding");
 if(!root||!root->active||!gea::framework::identity::current(root->nodeId,root->owner))return;
 auto&t=gea::embedded::ui::Tree::instance();
 auto owner=geaPendingFocus.valid()?geaPendingFocus:gea::embedded::ui::NodeHandle(node);
 if(!owner.valid()||!owner.isConnected()||!t.containsNode(root->nodeId,owner.id())||gea::embedded::ui::selector::disabled(t,owner.id()))return;
 geaFocused.view=view;geaFocused.node=owner;t.setActiveInput(owner.id());
}
static gea::embedded::ui::NativeFocusResult requestFocusNode(gea::embedded::ui::NodeHandle node,bool focus){
 if(focus&&geaDeferredFocus.valid()&&geaDeferredFocus.identity()==node.identity()&&nodeIdToView()[@(node.id())])geaDeferredFocus={};
 using namespace gea::embedded::ui;
 if(![NSThread isMainThread]||!node.valid()||!node.isConnected())return NativeFocusResult::refused;
 // `el.focus()` on a `<window>` brings its window to the front, as
 // window.focus() does in a browser. It never becomes the active input.
 if(Tree::instance().isDetachedRoot(node.id())){if(focus)gea_macos_focus_hosted_window(node.id());return NativeFocusResult::refused;}
 if(!focus){if(!geaFocused.node.valid()||geaFocused.node.identity()!=node.identity())return NativeFocusResult::accepted;NSView*view=geaFocused.view;if(!geaOwnsResponder(view)){geaNativeFocusEnded(view);return NativeFocusResult::accepted;}const BOOL accepted=[view.window makeFirstResponder:nil];if(accepted)geaNativeFocusEnded(view);return accepted?NativeFocusResult::accepted:NativeFocusResult::refused;}
 NSView*view=nodeIdToView()[@(node.id())];
 // Not drawn yet: the sync that creates its view gives it the focus.
 if(!view){geaDeferredFocus=node;return NativeFocusResult::unhandled;}
 if(!geaViewBindingCurrent(view,node.id())||!geaControlAdmitted(view,node.id()))return NativeFocusResult::refused;
 NSView*responder=view;
 if(isScrollView(view)&&objc_getAssociatedObject(view,"gea.text_view"))responder=objc_getAssociatedObject(view,"gea.text_view");
 if(![responder acceptsFirstResponder]){responder=view.superview;while(responder&&!objc_getAssociatedObject(responder,"gea.focus_root_binding"))responder=responder.superview;}
 if(!responder||!responder.window||![responder acceptsFirstResponder])return NativeFocusResult::refused;
 geaPendingFocus=node;const BOOL accepted=[responder.window makeFirstResponder:responder];geaPendingFocus={};
 if(!accepted||!node.valid()||!geaOwnsResponder(responder)||!geaViewBindingCurrent(view,node.id()))return NativeFocusResult::refused;
 GeaNativeBinding*root=objc_getAssociatedObject(responder,"gea.focus_root_binding");
 if(root)nativeRootFocusChanged(responder,true,node.id());else geaNativeFocusBegan(responder,node.id());
 return geaFocused.node.valid()&&geaFocused.node.identity()==node.identity()?NativeFocusResult::accepted:NativeFocusResult::refused;
}
}  // namespace gea::macos

namespace gea::embedded::ui {
void retirePlatformInputForSubtrees(const InputRetirementRoots &removed,const InputRetirementRoots &retained) {
 if(![NSThread isMainThread])throw std::runtime_error("native input retirement requires UI owner thread");
 struct ViewLease {__strong NSView *view;__strong GeaNativeBinding *binding;__strong PressBridge *press;};
 struct RootLease {__strong GeaRootClickBridge *bridge;__strong GeaNativeBinding *binding;NodeHandle owner;int x,y;bool emit=false;};
 std::vector<ViewLease> views;std::vector<RootLease> roots;
 // Snapshot actual associations and all root recognizers before user code.
 NSArray<NSView *> *mapped=[gea::macos::nodeIdToView() allValues];
 for(NSView *view in mapped){
  GeaNativeBinding *binding=objc_getAssociatedObject(view,"gea.node_binding");
  if(binding && binding->active && gea::framework::identity::current(binding->nodeId,binding->owner) && inputOwnerLeaving(NodeHandle(binding->nodeId),removed,retained))
   views.push_back({view,binding,objc_getAssociatedObject(view,"gea.press_bridge")});
  for(NSView *ancestor=view;ancestor;ancestor=ancestor.superview){
   GeaRootClickBridge *bridge=objc_getAssociatedObject(ancestor,"gea.root_click_bridge");
   if(!bridge || !bridge.pressedBinding)continue;
   GeaNativeBinding *lease=bridge.pressedBinding;
   if(!lease->active || !gea::framework::identity::current(lease->nodeId,lease->owner) || !inputOwnerLeaving(NodeHandle(lease->nodeId),removed,retained))continue;
   bool found=false;for(const auto &entry:roots)if(entry.bridge==bridge){found=true;break;}
   if(!found)roots.push_back({bridge,lease,NodeHandle(lease->nodeId),bridge.lastX,bridge.lastY,false});
  }
 }
 // Input-only retirement: retained descendant responder leases are untouched.
 std::vector<__strong GeaRetiredPress *> presses;presses.reserve(views.size());
 for(const auto &entry:views)entry.binding->active=NO;
 for(const auto &entry:views)if(entry.press)presses.push_back([entry.press closeInputBinding]);
 for(auto &entry:roots)entry.emit=[entry.bridge closeInputBinding:entry.binding];
 std::exception_ptr failure;
 for(GeaRetiredPress *press:presses)try{[press emitCancellation];}catch(...){if(!failure)failure=std::current_exception();}
 for(const auto &entry:roots)try{if(entry.emit)geaEmitRootCancellation(entry.owner,entry.x,entry.y);}catch(...){if(!failure)failure=std::current_exception();}
 if(failure)std::rethrow_exception(failure);
 // A cancellation handler can render/rebind; never commit across a revived association.
 for(NSView *view in [gea::macos::nodeIdToView() allValues]){
  GeaNativeBinding *binding=objc_getAssociatedObject(view,"gea.node_binding");
  if(binding && binding->active && gea::framework::identity::current(binding->nodeId,binding->owner) && inputOwnerLeaving(NodeHandle(binding->nodeId),removed,retained))
   throw std::runtime_error("native binding revived during input retirement");
  for(NSView *ancestor=view;ancestor;ancestor=ancestor.superview){
   GeaRootClickBridge *bridge=objc_getAssociatedObject(ancestor,"gea.root_click_bridge");
   GeaNativeBinding *lease=bridge.pressedBinding;
   if(lease && lease->active && gea::framework::identity::current(lease->nodeId,lease->owner) && inputOwnerLeaving(NodeHandle(lease->nodeId),removed,retained))
    throw std::runtime_error("native root gesture revived during input retirement");
  }
 }
}

NativeFocusResult requestNativeFocus(NodeHandle node,bool focus){return gea::macos::requestFocusNode(node,focus);}
NativeFocusQuery queryNativeFocus(){auto node=geaFocused.node;return {true, node.valid()&&node.isConnected()&&geaOwnsResponder(geaFocused.view)?node:NodeHandle()};}
}

// The engine lays an inline paragraph's spans out word by word with its own
// glyph advances, but this renderer draws the paragraph as ONE text field
// (renderInlineComposition) that AppKit wraps. The two disagree on where lines
// break, and a box a line taller or shorter than the field draws leaves a gap
// or clips the last line. So the paragraph's height is what AppKit draws: the
// same attributed string, measured the way GeaTextCell draws it.
extern "C" bool gea_host_measure_inline_paragraph(int nodeId, int contentWidth, int *outWidth, int *outHeight)
{
	using namespace gea::embedded::ui;
	if (gea::macos::usesSoftwareTextMeasurement() || contentWidth <= 0 || !outWidth || !outHeight) return false;
	if (!gea::macos::nodeIsInlineComposable(nodeId)) return false;
	Tree &tree = Tree::instance();
	const Node &node = tree.node(nodeId);
	// Keyed by everything the string is built from, so the attributed string is
	// only built again when a run's text or style, or the width, changes.
	std::string key;
	key.append(std::to_string(contentWidth)).push_back('\x1f');
	key.append(std::to_string(node.style.font_id)).push_back(',');
	key.append(std::to_string(node.style.font_size)).push_back(',');
	key.append(std::to_string(node.style.font_weight)).push_back(',');
	key.append(std::to_string(node.style.line_height)).push_back(',');
	key.append(std::to_string(node.style.text_align)).push_back('\x1f');
	for (int c = node.first_child; c >= 0; c = tree.node(c).next_sibling) {
		const Node &cn = tree.node(c);
		const Node *text = cn.type == NodeType::Text ? &cn : (cn.first_child >= 0 ? &tree.node(cn.first_child) : nullptr);
		if (!text) continue;
		key.append(std::to_string(text->style.font_id)).push_back(',');
		key.append(std::to_string(text->style.font_size)).push_back(',');
		key.append(std::to_string(text->style.font_weight)).push_back(',');
		key.append(std::to_string(text->style.letter_spacing)).push_back(',');
		key.append(std::to_string(text->style.text_transform)).push_back(':');
		for (int t = cn.type == NodeType::Text ? c : cn.first_child; t >= 0; t = tree.node(t).next_sibling) {
			key.append(tree.node(t).text);
			if (cn.type == NodeType::Text) break;
		}
		key.push_back('\x1e');
	}
	static std::unordered_map<std::string, std::pair<int, int>> cache;
	auto it = cache.find(key);
	if (it == cache.end()) {
		NSMutableAttributedString *composite = gea::macos::inlineCompositeString(nodeId, nil);
		const NSRect used = [composite boundingRectWithSize:NSMakeSize(contentWidth, CGFLOAT_MAX)
		                                            options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];
		if (cache.size() > 4096) cache.clear();
		it = cache.emplace(std::move(key), std::make_pair(static_cast<int>(std::ceil(used.size.width)),
		                                                  static_cast<int>(std::ceil(used.size.height)))).first;
	}
	*outWidth = it->second.first;
	*outHeight = it->second.second;
	return true;
}
