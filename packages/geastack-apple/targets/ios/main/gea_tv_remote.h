// SPDX-License-Identifier: Apache-2.0
// The Siri Remote (or a game controller) on tvOS, for an app that draws for
// itself -- a WebGL game through a host extension -- and so mounts no gea root
// for the remote's key events to reach. The tvOS host reads every connected
// controller through GameController (in the simulator, where the remote is not
// a GCController, through UIKit presses) and keeps the state below; an app
// polls it once a frame.
//
// The functions take and return doubles so that an app's own compiler plugin
// can expose them to TypeScript as they are, through its hostFunctions and
// hostPreambles (see README.md, "tvOS: reading the Siri Remote").
//
// Every function is for the main thread, which is where the app's frames run.
// Apps that mount a gea root keep receiving the remote as key events as well.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Buttons, for gea_tv_remote_pressed and gea_tv_remote_presses.
#define GEA_TV_REMOTE_LEFT 0
#define GEA_TV_REMOTE_RIGHT 1
#define GEA_TV_REMOTE_UP 2
#define GEA_TV_REMOTE_DOWN 3
// The clickpad's center (the touch surface on the first remote), or button A.
#define GEA_TV_REMOTE_SELECT 4
#define GEA_TV_REMOTE_PLAY_PAUSE 5
// Back (Menu on the first remote). Reported only while the app takes it: see
// gea_tv_remote_take_back.
#define GEA_TV_REMOTE_BACK 6
#define GEA_TV_REMOTE_BUTTON_COUNT 7

// Axes, for gea_tv_remote_axis.
// Where the thumb rests on the touch surface, -1 (left, bottom) to 1 (right,
// top); 0 when it is not touching. A controller's left stick reports here too.
#define GEA_TV_REMOTE_AXIS_X 0
#define GEA_TV_REMOTE_AXIS_Y 1

// 1 while the button is held, else 0.
double gea_tv_remote_pressed(double button);
// How many times the button went down since the last call for that button,
// which this call resets. Back and Play/Pause report their press and release
// in the same instant, so a held state alone would miss them.
double gea_tv_remote_presses(double button);
double gea_tv_remote_axis(double axis);
// 1 when a remote or controller is connected (in the simulator: once a press
// has arrived), else 0.
double gea_tv_remote_connected(void);
// Nonzero: Back reaches the app, as GEA_TV_REMOTE_BACK and as the Escape key
// for a mounted root. Zero: tvOS handles Back, which leaves the app for the
// Home screen as Apple asks of an app's first screen. The app takes Back by
// default; hand it to the system on the title screen and take it in play.
void gea_tv_remote_take_back(double take);

#ifdef __cplusplus
}
#endif
