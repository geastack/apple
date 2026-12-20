#pragma once
// Pointer events carry the modifier keys held at the moment they fire, as the
// web's MouseEvent does (Cmd-drag, Shift-click, Option-click in app handlers).
#import <AppKit/AppKit.h>
#include "events.h"

namespace gea::macos {
inline void applyPointerModifiers(gea::framework::events::PointerEvent &ev, NSEventModifierFlags flags) {
	ev.altKey = (flags & NSEventModifierFlagOption) != 0;
	ev.ctrlKey = (flags & NSEventModifierFlagControl) != 0;
	ev.metaKey = (flags & NSEventModifierFlagCommand) != 0;
	ev.shiftKey = (flags & NSEventModifierFlagShift) != 0;
}
inline void applyPointerModifiers(gea::framework::events::PointerEvent &ev) {
	// The event being handled carries the keys held when it happened; outside
	// event handling, fall back to the keyboard's current state.
	NSEvent *current = NSApp.currentEvent;
	const NSEventModifierFlags flags = current ? current.modifierFlags : [NSEvent modifierFlags];
	ev.altKey = (flags & NSEventModifierFlagOption) != 0;
	ev.ctrlKey = (flags & NSEventModifierFlagControl) != 0;
	ev.metaKey = (flags & NSEventModifierFlagCommand) != 0;
	ev.shiftKey = (flags & NSEventModifierFlagShift) != 0;
}
}
