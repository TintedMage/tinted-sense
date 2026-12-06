# Tinted Sense

Tinted Sense is a Noctalia Shell plugin for controlling Linuwu Sense features on supported Acer Predator and Nitro laptops. It provides a control-center shortcut, a panel for power and keyboard controls, and a background service for syncing keyboard lighting with Noctalia's wallpaper-derived theme.

<p align="center">
  <img src="assets/1.png" width="49%" alt="Tinted Sense Power and display panel">
  <img src="assets/2.png" width="49%" alt="Tinted Sense Keyboard panel">
</p>

## Plugin details

| Field | Value |
| --- | --- |
| Author | [TintedMage](https://github.com/TintedMage) |
| Plugin ID | `tintedmage/tinted-sense` |
| Plugin API | `43` |
| Entries | Panel: `panel`; shortcut: `open-panel`; service: `theme-sync` |
| License | GPL-3.0 |

## Requirements

- Noctalia Shell with support for plugin API 43.
- The [Linuwu Sense kernel module](https://github.com/0x7375646F/Linuwu-Sense) installed and loaded.
- An Acer Predator or Nitro model that exposes the relevant driver controls. Hardware support varies by model.
- The Noctalia user has permission to read and write the corresponding sysfs attributes.
- `prime-run`, or a compatible command configured in plugin settings, to launch applications on the GPU.

Tinted Sense does not install the kernel module, elevate privileges, or change system permissions. Install and configure Linuwu Sense separately.

## Installation

For a local installation, place this plugin directory under `~/.local/share/noctalia/plugins/` and enable **Tinted Sense** in **Settings → Plugins**. Noctalia also supports adding local plugin directories or Git repositories as plugin sources; see the [Noctalia plugin guide](https://docs.noctalia.dev/noctalia/plugins/).

Enable the plugin from the command line:

```sh
noctalia msg plugins enable tintedmage/tinted-sense
```

Add the **Tinted Sense** shortcut from **Settings → Control Center → Shortcuts** to open the panel. You can also toggle it from a terminal:

```sh
noctalia msg panel-toggle tintedmage/tinted-sense:panel
```

Controls are detected from the running driver's sysfs files. Controls not exposed by the laptop or module are omitted.

## Features

### Power & display

- Select an available system platform profile.
- Adjust CPU and GPU fan speeds when supported (`0` selects automatic control).
- Toggle the battery charge limiter, boot animation sound, and LCD override when supported.
- View GPU runtime status and launch an application with the configured Prime-run command.
- Optionally show advanced controls for battery calibration, USB charging, and turbo/OSD status.

Keep the laptop connected to AC power throughout battery calibration. Turbo and OSD controls only appear on models that expose the corresponding interface.

### Keyboard

- Set keyboard lighting to a static color or an available animated effect.
- In static mode, use one color for all zones or configure four zones independently.
- Tune brightness and, for animated effects, the available speed and direction settings. Preferences are retained per effect mode, and the selected mode and settings are restored by the background service at startup.
- Toggle the keyboard backlight timeout.
- Sync keyboard lighting with Noctalia's `primary` palette color. While sync is enabled, the color picker is disabled to prevent conflicting manual edits.

### Sync lighting with wallpaper colors

Enable **Theme color sync** on the Keyboard tab. To update the keyboard when Noctalia regenerates its palette after a wallpaper change, add this hook to a TOML file under `~/.config/noctalia/`:

```toml
[hooks]
colors_changed = "noctalia msg plugin tintedmage/tinted-sense:theme-sync all sync"
```

The service reads the current `primary` color and updates keyboard lighting in the background, including while the panel is closed. **Theme lightness** controls the HSL lightness from 0% to 100%; 50% is the pure hue. Neutral grays, black, and white are left unchanged. If you already have a `colors_changed` hook, preserve its existing command and add this plugin command using the hook format supported by your Noctalia version.

The sync preference, lightness, and keyboard profiles are persisted in Noctalia's plugin data directory.

## Plugin settings

Open **Settings → Plugins** and select the gear beside **Tinted Sense**.

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| GPU status command override | `string` | *(empty)* | Optional one-shot command that prints the GPU runtime status. When empty, the panel reads `power/runtime_status` for the configured PCIe address. Do not use a command that keeps running, such as `watch`. |
| GPU PCIe address | `string` | `0000:01:00.0` | PCI address used to read runtime power status and look up the GPU name with `udevadm`. |
| Prime-run command | `string` | `prime-run` | Command and optional arguments prepended to the application command. |
| Show all power settings | `bool` | `false` | Show additional power controls, including battery calibration, USB charging, and turbo/OSD status when available. |

Commands are parsed as arguments without shell expansion. Quote arguments containing spaces.

## Troubleshooting

- **Controls are missing:** confirm the Linuwu Sense module is loaded and that your model exposes the relevant sysfs attributes.
- **A control update fails:** check the error displayed by the panel and verify the Noctalia user has the permissions configured for Linuwu Sense.
- **GPU status or launch behavior is incorrect:** verify the GPU PCIe address, optional status command, and Prime-run command in plugin settings.
- **Theme sync does not follow wallpaper changes:** confirm the `colors_changed` hook is configured and that the `theme-sync` service is enabled with the plugin.

Do not run Noctalia as root to work around sysfs permissions.

## Development

- `plugin.toml` declares the plugin, entries, and user settings.
- `panel.luau` implements the control panel.
- `shortcut.luau` provides the Control Center shortcut.
- `theme-sync.luau` handles theme-color synchronization and persisted keyboard settings.
- `noctalia.d.luau` contains Noctalia API type definitions for development.
- `translations/en.json` provides plugin-setting labels and descriptions.
- `assets/` contains the panel screenshots used above.

For Noctalia's manifest and setting conventions, see [Manifest & Settings](https://docs.noctalia.dev/noctalia/v5.0.1/plugins/development/manifest/) and the [official example plugin README](https://github.com/noctalia-dev/official-plugins/blob/main/example/README.md).
