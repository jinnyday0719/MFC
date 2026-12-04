# MFC

MFC shows fan speed and GPU temperature in the macOS menu bar. Open the menu to switch between automatic fan control, maximum speed, and your own RPM presets.

<img width="513" height="221" alt="image" src="https://github.com/user-attachments/assets/de5a35aa-0f12-4a5b-89ce-338b61bac2fc" />

## Install

1. Check that your Mac has Apple Silicon, a built-in fan, and macOS 27 or later. Sensor and fan support varies by model.
2. Download the DMG from the [latest release](https://github.com/jinnyday0719/MFC/releases/latest), open it, and drag **MFC.app** to **Applications**.
3. Open MFC. macOS asks for administrator approval to install the fan-control helper. The menu bar app reads sensors as the logged-in user.

### Coming from MenuBar FanControl 0.4.0

With automatic update checks enabled (the default), 0.4.0 checks GitHub the next time it launches. A newer release opens an alert with a link to GitHub. This check compares version numbers, so the alert can also appear on Macs running an older macOS.

On a compatible Mac, quit the old app and install MFC from the DMG once. Set up your presets again in MFC. Subsequent releases can be installed from **MFC Settings… → About → Check for Updates**. Sparkle also checks daily when automatic checks are enabled and verifies the signed download before installation.

## Use

- **Automatic** returns fan control to macOS. **Maximum Speed** and custom presets set a manual target. The checkmark shows the selected preset. The RPM in the menu bar is the measured speed.
- Choose **Create Preset…** to save an RPM target. Open Settings to manage presets, customize the menu bar readout, or enable launch at login.
- MFC temporarily returns control to macOS during system sleep and on normal quit. After waking, it reapplies the selected preset.

## How fan control works

MFC reads sensors and runs the fan policy in the menu bar process. A signed helper performs AppleSMC writes for one client session at a time. Its XPC listener verifies the MFC app identifier and developer team on every message. The app and helper identifiers are `in.anseoj.MFC` and `in.anseoj.MFC.Helper`.

The fan-control implementation draws on behavior observed in Macs Fan Control 1.5.22 on Apple Silicon. AppleSMC interfaces are undocumented. If a target behaves unexpectedly on your Mac, select **Automatic**.

## Build from source

Use a macOS 27 SDK and Swift toolchain. From the repository root, run:

```sh
swift test
scripts/package-menubar-app.sh
```

The script creates `.build/MFC.app` and generates its icon from `Resources/AppIcon.png`. The unsigned development bundle supports UI and sensor testing. Installing the privileged helper requires a signed app and helper with matching signing requirements.

### Prepare a release

The maintainer build uses a Developer ID Application certificate, a `notarytool` Keychain profile, and the Sparkle signing key stored under `in.anseoj.MFC`. Use a new version and a higher build number for each release.

```sh
scripts/package-release.sh --version VERSION --build BUILD_NUMBER --notary-profile PROFILE_NAME
```

The script signs and notarizes the app and DMG, checks them with Gatekeeper, and generates the signed update entry in `dist/appcast.xml`. Upload the DMG to the matching GitHub Release tag (`vVERSION`), then publish that feed as `docs/appcast.xml` on `main`. GitHub Pages serves the [Sparkle feed](https://jinnyday0719.github.io/MFC/appcast.xml).

## License

[MIT](LICENSE)
