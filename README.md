# MFC

<img src="thum.jpeg" alt="MFC menu bar display" width="720">

MFC is a macOS menu bar fan control utility for Apple Silicon
Macs with built-in fans. The temperature shown in the menu bar is based on GPU
temperature.

## Requirements

- Apple Silicon Mac with built-in fans
- macOS 27 or later
- Administrator authorization is required to install the privileged fan control
  helper

Fanless models such as MacBook Air cannot use fan control. Intel Macs are not
supported. Because the SMC fan interface is undocumented, a built-in fan alone
does not guarantee that every control mode is available on every model or macOS
release.

## Features

- Show fan RPM and GPU temperature in the menu bar
- Read Apple Silicon fan speed and temperature sensors
- Switch fan mode between Automatic and Maximum Speed
- Create custom fan presets
- Customize the menu bar display format
- Optional launch at login
- Daily Sparkle update checks, enabled by default
- View the app version, check for updates, and open GitHub or report an issue
  from Settings > About

## Installation

Download the latest DMG from the Releases page, open it, and drag
`MFC.app` to Applications.

The application bundle identifier is `in.anseoj.MFC`. The privileged helper's
executable, signing identifier, launch daemon and Mach service all use
`in.anseoj.MFC.Helper`.

MFC uses its own preferences domain and starts with fresh settings. It does not
import preferences or include cleanup components for older applications.

On first launch, MFC installs its signed helper using
`AuthorizationCreate` and `SMJobBless`. The helper runs as root from
`/Library/PrivilegedHelperTools`; the menu bar app and sensor readers run as the
logged-in user. Sensor reading does
not require administrator authorization.

With automatic checks enabled, Sparkle checks the MFC update feed daily.
Available updates appear in the menu bar menu. Settings → About also checks
on demand. Sparkle verifies the signed download and installs it with user approval.

## Fan modes and safety

MFC uses undocumented Apple SMC interfaces. Sensor availability
and fan behavior may vary by Mac model and macOS version.

The control path reproduces the behavior observed in Macs Fan Control
1.5.22 (89), helper 1.0.4, on the tested Apple Silicon Mac. The app reads sensors
and runs the fan policy. The root helper accepts raw XPC `open`, `write` and
`close` commands and performs AppleSMC writes. It owns one session, identified
by connection or PID plus process start time. It has no fan policy or lease.

The XPC listener requires every client message to come from an Apple-trusted
signature with the MFC app identifier and developer team. If the helper cannot
set this requirement, it exits before accepting connections. Helper installation
also verifies the app and helper signing identities.

Selecting a manual preset stores the active profile and immediately updates the
checkmark. It writes the complete fan-mode set followed by `Ftst=1`. Separate
sensor and control workers each wait 1.5 seconds after their work. The control
worker writes target RPM when cached integer actual RPM differs by more than
30 RPM, or when the active-profile force flag is set. Maintenance mode/Ftst
reapplication is limited to once every 3.001 seconds. A mode-write error stops
the mode batch but still attempts Ftst. The root writer returns the IOKit call
status without treating the SMC firmware result byte as a separate failure.
There is no post-write readback completion gate or timed rollback.

The last selected profile is restored at launch. On this supported Apple
Silicon path, sleep temporarily applies Automatic and wake reapplies the active
profile. Normal termination applies Automatic before closing the session.
Disconnect or crash closes the helper's SMC connection without an explicit
Automatic/Ftst write; no helper lease is armed. The checkmark represents the
selected policy and does not certify physical fan speed or firmware acceptance.

Use fan control carefully. If something behaves unexpectedly, switch back to
Automatic mode or restart your Mac.

## Development packaging

Run `scripts/package-menubar-app.sh` to build an unsigned development app at
`.build/MFC.app`. This artifact can test the UI and read-only
sensors. Privileged installation requires reciprocal Developer ID signatures.
It must not be distributed as a release. Packaging generates
`AppIcon.icns` from the tracked `Resources/AppIcon.png`, so a clean clone does
not require a pre-generated icon file.

## Release packaging

The release script requires a Developer ID Application certificate and a
`notarytool` Keychain profile. Create the profile without putting an
app-specific password in shell history:

```sh
xcrun notarytool store-credentials PROFILE_NAME --apple-id APPLE_ID --team-id TEAM_ID
```

`notarytool` securely prompts for the password. Then create the release:

```sh
scripts/package-release.sh --version 1.0.0 --build 1 --notary-profile PROFILE_NAME
```

The command fails unless the arm64 app and helper have matching architectures,
the bundle versions and helper plist identities are correct, both executables
have matching Developer ID teams and hardened-runtime signatures, and both the
app and final DMG pass notarization, stapling, signature validation, and
Gatekeeper assessment. The DMG and app resources both include the MIT license.
Unstripped debug symbols are emitted separately under
`dist/MFC-VERSION-BUILD.dSYMs`; the signed app contains stripped
executables.

For each release, increment the build number. Keep the Sparkle signing key
under the Keychain account `in.anseoj.MFC`. The release script generates
`dist/appcast.xml` from the existing feed and the final stapled DMG.
Upload the DMG to the matching GitHub Release tag `vVERSION`, then publish
the generated feed as `docs/appcast.xml` through GitHub Pages (main, /docs).
Users of versions predating Sparkle install the first Sparkle release manually.

## License

MIT
