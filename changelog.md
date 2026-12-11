# Changelog

All notable changes to this project are documented in this file.

## [0.3.1] - 2026-12-11

### Fixed

- Synthetic key combinations now emit matching modifier `flagsChanged` press and release events even when triggered from a `Caps Lock` layer (such as `Caps Lock + I` → `Ctrl+Opt+[`) or while another layer modifier is physically held, unwinding cleanly back to the currently held physical modifiers instead of leaving extra modifiers stuck or clearing held keys.

## [0.3.0] - 2026-12-11

### Added

- Extended and media target keys: added four new groups to the target key picker—extended function keys (`F13`–`F19`), navigation/editing keys (`Forward Delete ⌦`, `Home`, `End`, `Page Up`, `Page Down`, `Help`), media and system controls (Play/Pause, Previous, Next, Mute, Volume -/+, Brightness -/+, rendered with monochrome SVG icons and posted via native `NX_SYSDEFINED` events), and the full numpad (`KP0`–`KP9`, operators, and keypad Enter).
- Universal key remarks: every key and single/double-tap slot (Default, App, Key, or Block) can now carry a remark. Remarks take display priority on keycaps, survive action changes or resets, and can be used standalone in Default mode to annotate shortcuts owned by other apps.
- Custom themed tooltips: replaced native browser `title` popups across the entire UI with custom light/dark-aware floating tooltips.

### Changed

- Cleaner `Caps Lock` boundaries:
  - Moved the internal HID proxy for physical `Caps Lock` from `F18` to `F20`, freeing `F13`–`F19` for user bindings.
  - Restricted `Caps Lock` to layer creation only, removing it from the main board and target key picker, and dropped the implicit input-source switching emulation on `Caps Lock` output.
  - Empty or remark-only `Caps Lock` layers no longer remap physical `Caps Lock`; selecting `Caps Lock` when creating a layer now shows an inline notice with explicit "Discard / Continue" confirmation.
- Refactored inspector and UI copy:
  - Reorganized action tabs into `Default | App | Key | Block` with a clear "Current behavior" summary card and one-click reset back to Default (preserving remarks).
  - Polished UI copy across the app, removing technical jargon and distinguishing single-modifier vs. multi-modifier tap descriptions.
  - Replaced the double-tap slider's center tick mark with a fixed-slot `↺` reset button (fades in when away from the default `350 ms` without layout shift) and double-click-to-reset on the value label.

### Fixed

- Synthetic `F1`–`F19` and navigation keys now include macOS's implicit `maskSecondaryFn` flag, and numpad keys include `maskNumericPad`, allowing mapped function keys like `F19` to trigger macOS System Shortcuts natively without system alert beeps.
- Synthetic key combinations emitted on release gestures now wrap `keyDown`/`keyUp` with matching modifier `flagsChanged` press and release events, preventing macOS's input switcher HUD from getting stuck open.
- Punctuation, arrow, and special keys now render as concise glyphs (`[`, `]`, `←`, `Esc`, `↵`, etc.) on keycaps and in the inspector instead of truncating long internal key names like `LEFTBRACKET`.

## [0.2.0] - 2026-12-11

### Added

- Caps Lock as a layer modifier: create a standalone Caps Lock layer or combine Caps Lock with left/right Control, Option, Shift, and Command, with full single-tap and double-tap gesture support.
- Caps Lock as a bindable key and key-action target: assign actions to Caps Lock on other layers, or map any key or gesture (such as tapping Left Command) to trigger a native Caps Lock tap (switching input sources when macOS's Caps Lock language switch is enabled, or toggling Caps Lock otherwise).
- Graceful helper shutdown on quit so temporary HID Caps Lock remapping is restored automatically.

### Changed

- The installed-app picker now rescans disk on demand (with prewarming when selecting a key) and revalidates cached app icons by bundle modification time, so newly installed or reinstalled apps update without restarting MyCast.
- The key-action mini keyboard in the inspector now preserves physical key spacing and gaps for omitted modifier keys instead of stretching rows into a solid rectangle.

### Fixed

- Function keys and arrow keys no longer trigger a false `fn` modifier state from macOS's implicit `maskSecondaryFn` flag.

## [0.1.1] - 2026-12-01

### Fixed

- Hiding the front app now hands the keyboard to the app whose window is on top. The app underneath used to take over the menu bar without its window becoming the key window, so the first click there was spent activating the window instead of reaching the control.

## [0.1.0] - 2026-11-21

First release.

### Added

- Layer-based keyboard mapping: hold a combination of modifier keys to activate a layer, then assign an action to any key in that layer. Left and right Control, Option, Shift and Command are tracked separately.
- Four key actions:
  - App: launch an application, bring it forward, hide it when it is already in front, and reopen it when it has no window.
  - Note: label a key without changing what the key does.
  - Block: consume the key so the frontmost application never receives it.
  - Key: send a chosen key or modifier combination to the frontmost application.
- Key mapping supports bare keys such as F, uppercase letters as Shift plus the letter key, shortcuts such as Command+V, and side-specific modifiers such as left Control versus right Control.
- Gestures on a layer's own modifiers: a single tap and a double tap can each carry an action. The double-tap window is adjustable from 10 ms to 800 ms.
- Installed-app picker with search and on-demand app icons.
- Layer management: create layers from modifier combinations, add dividers, reorder rows by dragging, and delete layers or dividers from the context menu.
- Three-pane window with a layer list, a keyboard view, and an action inspector. Light and dark appearances are both supported.
- `bindings.json` as the single source of truth. Edits made in the window save immediately, and external edits are picked up through a reload.
- A native macOS helper with an event tap. Unbound keys pass through untouched, and bound keys are consumed only at the final key of a combination.
- Helper lifecycle handling: a single instance lock, automatic helper restart, and a visible connection status.
- Accessibility permission is requested on startup so keyboard interception and synthetic key posting work.
