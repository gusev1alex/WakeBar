<div align="center">
  <img src="assets/icon.png" width="104" alt="WakeBar icon"/>
  <h1>WakeBar</h1>
  <p>Keep your Mac awake on your terms.</p>
  <p>Native macOS menu bar utility · Go backend · SwiftUI / AppKit frontend</p>
  <a href="https://github.com/gusev1alex/WakeBar/releases/tag/v1.1.6"><img alt="Download v1.1.6" src="https://img.shields.io/badge/download-v1.1.6-1877F2?style=flat-square"/></a>
  <img alt="macOS 26+" src="https://img.shields.io/badge/macOS-26%2B-20242D?style=flat-square"/>
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-20242D?style=flat-square"/>
  <img alt="Go backend" src="https://img.shields.io/badge/Go-backend-00ADD8?style=flat-square&logo=go&logoColor=white"/>
  <p><a href="#install">Install</a> · <a href="#features">Features</a> · <a href="#cli">CLI</a> · <a href="#build">Build</a> · <a href="docs/USER-GUIDE.ru.md">Русская инструкция</a></p>
</div>

## About

WakeBar puts power management in the macOS status bar, without a full-size app window or a network service. It is designed for long-running local tasks and scheduled wake-ups.

<p align="center"><img src="assets/architecture.svg" alt="WakeBar architecture: menu bar and CLI communicate via an owner-only Unix socket with a Go launchd helper" width="700"/></p>

## Features

| Control | Behavior |
| --- | --- |
| Lid close | Request that macOS remain awake when the lid is closed. Separate AC/battery preferences. |
| Idle sleep | Keep both the system and display awake while idle, on the selected power source. |
| Wake Up | Schedule a one-off wake at an exact minute, or select a 15-minute interval with the slider. |
| Scheduled events | List existing events, cancel only events created by WakeBar. |
| Native UI | Compact centered popover, system appearance, battery percentage, 80–120% scaling. |
| Login | Optional launch at login; helper is managed by launchd. |
| CLI | Scriptable access to the same settings, without opening the menu. |

## Install

1. Download `WakeBar-1.1.6-macOS-arm64.zip` from [Releases](https://github.com/gusev1alex/WakeBar/releases/tag/v1.1.6).
2. Extract `WakeBar.app` and move it to Applications.
3. Launch it, click the moon in the macOS menu bar and choose **Install helper** (in Russian UI: «Установить помощник»). Read the Terminal prompt and authorize with your own administrator password. The helper is needed for system power-management operations.
4. When updating from an older version, use **Settings → Update helper** («Обновить помощник») to install the new power-management backend and preserve existing preferences.
5. Choose AC or battery, then choose the desired sleep control. Open the gear to change scale or launch-at-login.

The distributed build is Apple Silicon, macOS 26+, ad-hoc signed locally, **not notarized** or distributed through the App Store. macOS may decline to open it. Review the source and build locally if desired; do not disable Gatekeeper globally.

## CLI

Use the full path, or create a shell alias pointing at the installed app:

```sh
alias wakebar='/Applications/WakeBar.app/Contents/MacOS/wakebarctl'
wakebar --help
wakebar status
wakebar list
wakebar lid on ac
wakebar lid off battery
wakebar idle on both
wakebar idle off both
wakebar wake 03:07
wakebar wake "2027-01-02 03:07"       # explicit local date and time
wakebar cancel "2027-01-02 03:07"     # own wake events only
```

`wakebar status`, `set`, `schedule` and timestamp-based `cancel` expose JSON for automation. A past time without a date rolls to tomorrow; invalid dates/times and ambiguous explicit DST times are rejected.

## Architecture

- **backend/** — Go standard-library CLI, privileged launchd helper, validated request protocol, state and unit tests.
- **frontend/** — SwiftUI view, native AppKit popover, IOKit battery readout, time validation and tests.
- **packaging/** — application metadata, icons, helper install/uninstall scripts and macOS build script.
- **docs/** — Russian user guide and technical notes.

The helper accepts a constrained set of commands through a local owner-only Unix socket. It does not expose a network listener or accept arbitrary shell commands. It stores its policy separately in root-owned system state. Actual per-source preferences are not included in this repository.

## Build

Requirements: Apple Silicon Mac, macOS 26+ SDK / Xcode command line tools, Go 1.24+.

```sh
(cd backend && go test ./... && go build -trimpath -o wakebarctl .)
bash packaging/build-release.sh "$PWD/build/release"
```

The script generates a locally ad-hoc signed app and ZIP. It does not install a helper or change power settings. For a fresh build use a new release directory.

Time validation tests:

```sh
xcrun swiftc frontend/WakeTime.swift frontend/TimeSelectionTests.swift -o /tmp/wakebar-time-tests
/tmp/wakebar-time-tests
```

## Important limitations

- `pmset disablesleep` is global; the helper applies the selected preference for the active power source. Lid-close suppression may also prevent idle sleep.
- Wake events are requests to macOS, not a guarantee of waking from shutdown or with a closed lid. Verify them on your hardware under safe conditions.
- Idle mode prevents automatic display sleep and its resulting lock; manual locking, separate managed screen-saver/security policies and FileVault remain in effect. WakeBar does not unlock a Mac or bypass authentication.
- Do not leave an awake Mac in a bag: restricted ventilation and battery discharge are real risks.
- Uninstall the helper from Settings before removing the app. It restores managed baseline settings and removes only WakeBar-owned wake schedules.

See [technical notes](docs/ARCHITECTURE.md) and [changelog](CHANGELOG.md). The idle-mode assertions have been tested on Apple Silicon; hardware lid-close and scheduled wake behavior still require testing.
