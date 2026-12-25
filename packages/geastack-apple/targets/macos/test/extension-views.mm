extern "C" void gea_macos_note_jsx_listener(int node, const char *type);

// A view of an extension that takes the mouse, as a map does.
@interface TestMap : NSView
@property(nonatomic, assign) int downs, drags, ups, rights;
@end
@implementation TestMap
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)mouseDown:(NSEvent *)event { ++_downs; }
- (void)mouseDragged:(NSEvent *)event { ++_drags; }
- (void)mouseUp:(NSEvent *)event { ++_ups; }
- (void)rightMouseDown:(NSEvent *)event { ++_rights; }
@end

// One that only draws, as the WebGL surface does.
@interface TestSurface : NSView
@end
@implementation TestSurface
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

static void require(bool condition, const char *message)
{
	if (!condition) { std::fprintf(stderr, "FAIL: %s\n", message); std::exit(1); }
}

static const gea_appkit_host_extension kExtension = {GEA_APPKIT_HOST_EXTENSION_VERSION, "test", nullptr, nullptr};

int main(int argc, char **argv)
{
	@autoreleasepool {
		const std::string test = argc > 1 ? argv[1] : "map";
		[NSApplication sharedApplication];
		using namespace gea::embedded::ui;
		using gea::framework::graphics::pixel::packNative8;
		if (test != "none") gea_appkit_register_host_extension(&kExtension);

		GeaMainWindow *window = [[GeaMainWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 400)
			styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
		window.releasedWhenClosed = NO;
		GeaContentView *view = [[GeaContentView alloc] initWithFrame:NSMakeRect(0, 0, 400, 400)];
		view.wantsLayer = YES;
		window.contentView = view;
		TestMap *map = [[TestMap alloc] initWithFrame:view.bounds];
		TestSurface *surface = [[TestSurface alloc] initWithFrame:view.bounds];
		[view addSubview:test == "surface" ? surface : map];

		auto &tree = Tree::instance();
		const int body = tree.createView(), app = tree.createView();
		tree.setParent(app, body);
		for (int id : {body, app}) {
			tree.setStyle(id, Property::Width, 400);
			tree.setStyle(id, Property::Height, 400);
		}
		auto box = [&](int left, int top) {
			const int id = tree.createView();
			tree.setParent(id, app);
			tree.setStyle(id, Property::Position, 1);
			tree.setStyle(id, Property::Left, left);
			tree.setStyle(id, Property::Top, top);
			tree.setStyle(id, Property::Width, 80);
			tree.setStyle(id, Property::Height, 40);
			return id;
		};
		auto paint = [&](int id) {
			tree.setStyle(id, Property::HasBackground, 1);
			tree.setStyle(id, Property::BackgroundColor, packNative8(20, 20, 20));
		};
		const int button = box(10, 10);
		paint(button);
		const int panel = box(10, 60);
		paint(panel);
		box(10, 60);  // a clear layer over the panel
		const int mover = box(110, 10);
		gea_macos_note_jsx_listener(mover, "touchmove");
		const int keys = box(110, 60);
		gea_macos_note_jsx_listener(keys, "keydown");
		const int wheel = box(210, 10);
		tree.setEventListener(wheel, "wheel", [](auto &) {});
		const int drag = box(210, 60);
		tree.setAttribute(drag, "data-window-drag", "true");
		const int input = box(10, 110);
		NodeHandle(input).setTagName("input");
		tree.mount(body, 400, 400);
		// What a JSX app always has: every handler is delegated to the body.
		int clicks = 0, buttonClicks = 0;
		tree.setEventListener(body, "click", [&](auto &event) { ++clicks; if (event.targetId == button) ++buttonClicks; });
		gea::macos::MacosRenderer::instance().sync(view, body);
		require(tree.node(button).layout.x == 10 && tree.node(mover).layout.x == 110, "the test layout");
		require(!tree.handlesPointerEvents(mover), "a handler for moves alone must not stop a window drag");

		auto at = [&](int x, int y) {
			return [view hitTest:[view convertPoint:NSMakePoint(x, 400 - y) toView:view.superview]];
		};
		NSView *interface = view.subviews.lastObject;
		require(interface != map && interface != surface, "the interface must be the topmost view");
		auto isInterface = [&](int x, int y) { NSView *hit = at(x, y); return hit && [hit isDescendantOf:interface]; };

		if (test != "map") {
			// No extension, or one that only draws: AppKit's own answer everywhere.
			for (int x : {50, 150, 250, 350})
				for (int y : {30, 80, 130, 300}) require(isInterface(x, y), "every press must stay the program's");
		} else {
			require(isInterface(50, 30), "a painted element takes its presses");
			require(isInterface(50, 80), "a panel under a clear layer takes its presses");
			require(isInterface(150, 30), "an element with a JSX handler for moves takes its presses");
			require(at(150, 80) == map, "an element that listens for keys leaves its presses to the map");
			require(isInterface(250, 30), "an element that listens for the wheel takes it");
			require(isInterface(250, 80), "an element that drags the window takes its presses");
			require(isInterface(50, 130), "a text field takes its presses");
			require(at(350, 300) == map, "an empty part of the interface leaves its presses to the map");
			paint(app);
			gea::macos::MacosRenderer::instance().sync(view, body);
			require(isInterface(350, 300), "a full-window background takes every press");
			tree.setStyle(app, Property::Display, 1);
			gea::macos::MacosRenderer::instance().sync(view, body);
			require(at(50, 30) == map, "a hidden interface takes no press");
			tree.setStyle(app, Property::Display, 0);
			tree.setStyle(app, Property::BackgroundAlpha, 0);
			gea::macos::MacosRenderer::instance().sync(view, body);
			require(at(350, 300) == map, "a clear interface leaves its presses to the map again");
		}

		// Views added while the app runs.
		TestSurface *late = [[TestSurface alloc] initWithFrame:view.bounds];
		TestSurface *later = [[TestSurface alloc] initWithFrame:view.bounds];
		[view addSubview:late];
		[view addSubview:later positioned:NSWindowAbove relativeTo:nil];
		if (test == "none") {
			require(view.subviews.lastObject == later, "without an extension a view goes where it is put");
		} else {
			require(view.subviews.lastObject == interface, "the interface must stay above a view added later");
			require([view.subviews indexOfObject:later] == [view.subviews indexOfObject:late] + 1, "the added views keep their order");
			TestSurface *bottom = [[TestSurface alloc] initWithFrame:view.bounds];
			[view addSubview:bottom positioned:NSWindowBelow relativeTo:nil];
			require(view.subviews.firstObject == bottom, "a view added at the bottom goes there");
			TestSurface *above = [[TestSurface alloc] initWithFrame:view.bounds];
			[view addSubview:above positioned:NSWindowAbove relativeTo:bottom];
			require([view.subviews indexOfObject:above] == 1, "a view added above another one goes there");
		}

		// Real mouse events through the window, behind all others. The test never
		// becomes the active app, so its views have to take a first click.
		class_addMethod(interface.class, @selector(acceptsFirstMouse:), imp_implementationWithBlock(^BOOL(id, NSEvent *) { return YES; }), "B@:@");
		[NSApp finishLaunching];
		[window orderBack:nil];
		[window makeKeyWindow];
		int number = 0;
		auto send = [&](NSEventType type, int x, int y) {
			[window sendEvent:[NSEvent mouseEventWithType:type location:[view convertPoint:NSMakePoint(x, 400 - y) toView:nil]
				modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
				context:nil eventNumber:++number clickCount:1 pressure:1]];
			[[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
		};
		auto click = [&](int x, int y) {
			send(NSEventTypeLeftMouseDown, x, y);
			send(NSEventTypeLeftMouseDragged, x + 4, y);
			send(NSEventTypeLeftMouseUp, x + 4, y);
		};
		click(50, 30);
		require(buttonClicks == 1 && clicks == 1 && map.downs == 0, "a click on a button must reach the program alone");
		NSTextField *field = nil;
		for (NSView *child in interface.subviews.firstObject.subviews)
			if ([child isKindOfClass:NSTextField.class] && static_cast<NSTextField *>(child).editable) field = static_cast<NSTextField *>(child);
		require(field && [window makeFirstResponder:field] && [window.firstResponder isKindOfClass:NSTextView.class], "the text field takes the keyboard");
		click(350, 300);
		require(![window.firstResponder isKindOfClass:NSTextView.class], "a press elsewhere must end the editing");
		if (test == "map") {
			require(map.downs == 1 && map.drags == 1 && map.ups == 1, "the map must get the press, the drag and the release");
			require(clicks == 1, "the program must not see a press that the map got");
			send(NSEventTypeRightMouseDown, 350, 300);
			send(NSEventTypeRightMouseUp, 350, 300);
			require(map.rights == 1, "the map must get the right button");
			// A field of the extension's own keeps the keyboard.
			NSTextField *own = [[NSTextField alloc] initWithFrame:NSMakeRect(300, 10, 80, 24)];
			[map addSubview:own];
			require([window makeFirstResponder:own], "a field in the map takes the keyboard");
			click(350, 300);
			require([window.firstResponder isKindOfClass:NSTextView.class], "a press on the map must leave the map's own field alone");
		} else {
			require(clicks == 2 && map.downs == 0, "the program must get every press");
		}
		[window orderOut:nil];
		std::printf("extension views passed: %s\n", test.c_str());
	}
}
