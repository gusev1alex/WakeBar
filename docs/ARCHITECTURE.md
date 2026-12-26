# Architecture and operational notes

The macOS UI has no network dependencies. The status-item popover and the CLI call the same Go control plane. The privileged helper is installed only with an explicit administrator authorization and registered as a launchd daemon.

The helper owns policy state under /Library/Application Support/WakeBar. Its local socket is /var/run/com.wakebar.helper/control.sock, restricted to the designated user. Requests are bounded, decoded and validated against a small set of commands. System operations use fixed binary paths for pmset and caffeinate; user text is never interpreted as a shell command. This is a local design description, not a claim of a completed independent security audit.

Power preferences are maintained separately for AC and battery. macOS has a global SleepDisabled value, so the daemon reconciles the active policy when power changes. Idle inhibition is managed through a single caffeinate -i -d -w helper-PID process. Both idle system sleep and idle display sleep assertions are released when the policy no longer applies or the helper exits. No input simulation or permanent lock-screen setting changes. On uninstall, managed baseline settings are restored; only WakeBar-owned scheduled events are removed.

The frontend uses a persistent NSPopover anchored under the status item, native material, IOKit battery percentage, a strict HH:mm parser and a 15-minute quick slider. The 80–120% scale is a user preference. The app and CLI version is 1.1.6; the wire protocol is unchanged.

The source is shared without machine-specific state or credentials. The app does not collect telemetry. No Apple Developer ID notarization has been performed.
