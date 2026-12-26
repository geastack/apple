#pragma once
#import <AppKit/AppKit.h>

// The interface of the mounted root over the views of host extensions
// (gea_appkit_host.h): which view is on top, and which one a press goes to.
// Without an extension registered, all of these leave AppKit's answer as it is.
namespace gea::macos {

// The interface's view, if `added` is an extension's and belongs below it;
// else nil. For the root view's addSubview:.
NSView *interfaceViewOver(NSView *root, NSView *added);

// The view a mouse event at `point` (in the root's superview) goes to, given
// the one AppKit's hit test found: an extension's, where it takes the mouse and
// the interface above it neither paints nor listens.
NSView *hitPastInterface(NSView *root, NSPoint point, NSView *hit);

// Whether a hit view is an extension's.
bool isExtensionHit(NSView *root, NSView *hit);

// A press on an extension's view ends the editing of a text field, as one
// elsewhere in the interface does (GeaRootClickBridge).
void endEditingForExtensionPress(NSView *root, NSEvent *event);

}  // namespace gea::macos
