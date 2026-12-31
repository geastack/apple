// Included before every source of a macOS app (-include, build-macos.sh).
//
// Every JSX handler is a listener on the body; the runtime names the element it
// was written on through this hook. The macOS host has its own, since it asks
// which elements take a press (macos_extension_views.mm) and the engine's
// leaves out the handlers for moves.
#pragma once

#ifdef __cplusplus
extern "C" void gea_macos_note_jsx_listener(int node, const char *type);
#ifndef GEA_JSX_NODE_LISTENER_HOOK
#define GEA_JSX_NODE_LISTENER_HOOK(node, type) gea_macos_note_jsx_listener((node), (type))
#endif
#endif
