#ifndef DOCKSWIPE_H
#define DOCKSWIPE_H

#include <stdbool.h>

typedef enum {
    DSDirectionLeft = 0,  /* towards the space with the lower index */
    DSDirectionRight = 1, /* towards the space with the higher index */
} DSDirection;

/** Installs the session event tap. Needs Accessibility permission. Safe to call again. */
bool ds_tap_install(void);

/** False when the tap was never made or the system invalidated it. Reinstall with `ds_tap_install`. */
bool ds_tap_is_alive(void);

/** Removes the tap and ends its thread. `ds_tap_install` makes a new one. */
void ds_tap_remove(void);

/** When true, real trackpad horizontal Dock swipes are swallowed so the system animation never starts. */
void ds_tap_set_suppress(bool suppress);

/** Posts a synthetic Dock swipe that makes the Dock switch one space with no visible animation. */
bool ds_post_switch(DSDirection direction);

/**
 * Called for a press of the shortcut for the space to the left or to the right.
 * It runs on the thread of the keyboard tap, not on the main thread, and must return at once.
 */
typedef void (*DSKeyHandler)(DSDirection direction);

/**
 * Installs the keyboard tap, on a thread of its own. Needs Accessibility permission. Safe to call again.
 * The tap does nothing until `ds_keys_configure` turns it on.
 */
bool ds_keys_install(DSKeyHandler handler);

/** False when the keyboard tap was never made or the system invalidated it. */
bool ds_keys_is_alive(void);

/** Removes the keyboard tap and ends its thread. */
void ds_keys_remove(void);

/**
 * Sets the two shortcuts: a virtual key code and the modifier flags (shift, control, option, command only).
 * A key code below 0 turns that direction off. With `enabled` false every key passes through.
 * A press that matches is swallowed, so macOS does not start its own transition, and the handler is called.
 */
void ds_keys_configure(bool enabled, int leftKeyCode, unsigned long long leftFlags,
                       int rightKeyCode, unsigned long long rightFlags);

/** True on macOS 27+, where synthetic swipes must carry the raw IOHID payload. */
bool ds_requires_event_augmentation(void);

#endif
