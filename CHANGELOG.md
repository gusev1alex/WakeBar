# Changelog

## 1.1.6

- Idle mode now holds both system and display sleep assertions for the active power source.
- Normal display-sleep locking is avoided while idle mode applies; manual lock and security policies remain effective.
- Settings can update the existing helper without resetting preferences.
- The build script always rebuilds the Go backend instead of packaging a stale executable.

## 1.1.5

- Native translucent popover material without a heavy custom scrim.
- Dynamic sizing for both main and settings views, including 80–120% scale.
- Coalesced geometry updates and viewport limits for constrained screens.
- Centered status-bar anchoring; compact controls and accessible time input.
- Preserved Go CLI and helper protocol from 1.1.

## 1.1.4

- Improved contrast, continuous wake slider, keyboard/accessibility behavior.

## 1.1.3

- Native status-item popover, smoother state refresh, battery percentage and persistent scale.

## 1.1.1–1.1.2

- Compact layout, exact minute entry and corrected indicator layering.

## 1.1

- CLI with AC/battery selection, one-shot wake scheduling, validation and cancellation.

## 1.0

- Initial Go helper and macOS menu-bar app.
