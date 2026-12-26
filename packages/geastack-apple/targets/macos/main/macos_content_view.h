#pragma once
#import <Cocoa/Cocoa.h>
#import <GameController/GameController.h>
#include "macos_extension_views.h"

// The flat content view a Gea root renders into: the main window's (implemented
// in macos_main.mm) and the content view of every `<window>` (macos_windows.mm).
// It is the keyboard root for its subtree -- key events it receives dispatch to
// the focused element inside that subtree, else to the subtree's own element.
@interface GeaContentView : NSView <NSTextInputClient>
@property(nonatomic,copy) NSAttributedString *geaMarkedText;
@property(nonatomic) BOOL geaInterpretingDispatchedKey;
@property(nonatomic,strong) GCController *geaActiveController;
@property(nonatomic) unsigned int geaGamepadButtons;
@property(nonatomic) NSTimeInterval geaGamepadRepeat;
@property(nonatomic,strong) id geaCursorMonitor;
@property(nonatomic,strong) NSTrackingArea *geaPointerTracking;
// The `<window>` node this view hosts, or -1 for the main window's view.
@property(nonatomic) int geaHostedRoot;
// Set while an extension's view is put below the interface: NSView's two
// addSubview methods call each other.
@property(nonatomic) BOOL geaPlacingView;
- (void)geaPollGamepad;
@end
