# HA Dashboard

[![Download on the App Store](https://tools.applemediaservices.com/api/badges/download-on-the-app-store/black/en-us?size=250x83)](https://apps.apple.com/gb/app/ha-dash/id6759347912)

A native iOS app that renders your [Home Assistant](https://www.home-assistant.io/) dashboards natively, achieving usable framerates on the oldest iOS devices.

The universal developer and Ad Hoc build runs on armv7 and arm64 devices from
iOS 9.3.3 through current iOS 27 devices, with a Mac Catalyst developer build.
Starting with 1.2.6, Apple's distribution requirements mean the App Store uses
a separate arm64 build targeting iOS 15 or later; iOS 9–14 devices remain on
the last compatible App Store version or can use the universal developer build
(see [Older devices](#older-devices-ios-933--14x)).
The optional Local Camera Stream requires iOS 10.3.3 or later.

## Features

- **Native rendering** of Home Assistant dashboards — sections, masonry, panel, and sidebar layouts (entities, lights, climate, sensors, cameras, graphs, gauges, badges, and more)
- **Real-time updates** via WebSocket — entity states update live
- **Broad Home Assistant dashboard support** — covers controls, inputs, composite cards, and entity detail views
- **Themes** — Auto, Dark, Light, and Gradient modes with 5 gradient presets plus custom hex colors
- **Kiosk mode** — hides navigation, prevents sleep, triple-tap to escape
- **Dashboard switcher** — switch between multiple HA dashboards
- **Local remote controls** — use Home Assistant's WebSocket notification
  channel to wake/dim an open kiosk, set brightness, navigate, change
  appearance/kiosk state, reload, or show an in-app banner
- **mDNS discovery** — finds Home Assistant servers on your local network
- **Triple auth** — trusted network support, long-lived access token, or full OAuth login flow with token refresh
- **Universal developer build** — armv7 + arm64 in one build, with an iOS 9.0 minimum encoded in both slices
- **Demo mode** — Built-in dashboards with simulated entities and history
- **Optional local camera streams** — Foreground-only, per-device password-protected H.264/AAC RTSP with front/rear selection, simultaneous MultiCam where supported, concurrent consumers, live capability-based quality/orientation, and Home Assistant Generic Camera registration (iOS 10.3.3+)

Local Camera Stream requires RTSP Digest authentication with the fixed username
`hadashboard` and a strong password generated separately on each device. Capture
starts only for an authenticated viewer. RTSP media is still plaintext and is
not encrypted on the LAN, so use it only on a trusted local network and do not
forward ports 8554 or 8555. See the
[streaming contract](docs/live-camera-streaming-v1.md).

Remote commands work only while HA Dashboard is open and connected; they cannot
unlock the device, launch a backgrounded app, or remotely enable camera capture.
See the [support guide](https://ha-dashboard.github.io/ios-app/support.html) for
the supported commands and payloads.

## Screenshots

See the [landing page](https://ha-dashboard.github.io/ios-app/) for screenshots.

## Requirements

- **Xcode 26 or 27** (modern compiler, devices, simulators, and Catalyst)
- **Xcode 13.2.1 iPhoneOS SDK stubs** (full app or extracted SDK via `XCODE13_SDK_PATH`) for universal iOS 9 device linking
- **XcodeGen** (`brew install xcodegen`)
- A Home Assistant server with pre-configured dashboards

## Getting Started

### Easy path (iOS 15 and later)

Install from the [App Store](https://apps.apple.com/gb/app/ha-dash/id6759347912).
Since 1.2.6, Apple no longer accepts App Store builds that support iOS versions
this old, so the App Store version requires iOS 15 or later.

### Older devices (iOS 9.3.3 – 14.x)

These devices **cannot get new App Store updates**. The App Store offers them
the last compatible version, 1.2.5. Later fixes and features are only available
from the universal IPA attached to each
[GitHub release](https://github.com/ha-dashboard/ios-app/releases). Direct link
to the latest one, which also works in older Safari:
[HADashboard-universal.ipa](https://github.com/ha-dashboard/ios-app/releases/latest/download/HADashboard-universal.ipa)

1. **Not jailbroken:** install 1.2.5 from the App Store and accept the offer of
   the last compatible version. It does not have later fixes or features. If the
   App Store does not offer it, get HA Dash on a newer device with the same
   Apple ID first, then look in your purchased apps on the older device.
2. **Jailbroken:** install the universal IPA with AppSync Unified. AppSync must
   be active: if installs fail after you re-run the jailbreak, reinstall AppSync
   and try again. [ios.cfw.guide](https://ios.cfw.guide/) covers jailbreaks,
   including Carbon and Phoenix for 32-bit devices on iOS 9. Jailbreaking is at
   your own risk.
3. **Sideloading with a free Apple ID** (Sideloadly and similar tools):
   - **iOS 9:** this does not work at the moment. The app installs, but
     **Verify App** then fails and says an internet connection is required, so
     the app will not open. Other apps have the same problem. The cause is in
     Apple's developer check on iOS 9, not in HA Dash, and we know of no
     workaround.
   - **iOS 10–14:** you can try a tool such as
     [Sideloadly](https://sideloadly.io). We have not tested this. The app must
     be re-signed every 7 days.

When you report a bug, include your device, iOS version and app version
(Settings → version).

### For contributors or developers

1. **Clone the repo**
   ```bash
   git clone https://github.com/ha-dashboard/ios-app.git
   cd ios-app
   ```

2. **Set up environment**
   ```bash
   cp .env.example .env
   # Edit .env with your Apple Team ID, Bundle ID, and HA credentials
   ```

3. **Generate the Xcode project**
   ```bash
   scripts/regen.sh
   ```

4. **Build and run in the simulator**
   ```bash
   scripts/deploy.sh sim
   ```

## Deploy to Devices

You should customise this to your needs.

```bash
scripts/deploy.sh sim              # iPad simulator
scripts/deploy.sh iphone           # Paired iPhone
scripts/deploy.sh mini5            # iPad Mini 5 (CoreDevice or MobileDevice Wi-Fi)
scripts/deploy.sh mini4            # iPad Mini 4 (MobileDevice Wi-Fi)
scripts/deploy.sh ipad4            # Jailbroken iPad 4 over SSH
scripts/deploy.sh mac              # Local Mac Catalyst build
scripts/deploy.sh all --kiosk      # All targets in kiosk mode
```

See `.env.example` for the device UDIDs and credentials needed for each target.

## Architecture

- Pure **Objective-C**
- Programmatic application UI and Auto Layout (`NSLayoutConstraint` anchors, iOS 9+); `LaunchScreen.storyboard` is the sole storyboard
- **SocketRocket** for WebSocket, **NSURLSession** for REST
- Custom 12-column `UICollectionViewLayout` for iPad multi-column dashboards
- Performance optimizations for older devices: deferred loading, coalesced reloads, cell rasterization, lightweight graph mode

## Testing

```bash
# Run snapshot regression tests
scripts/test-snapshots.sh

# Visual parity screenshots (uses demo.ha-dash.app)
cd scripts && npm install   # One-time: install deps
npm run capture             # Capture HA web screenshots for comparison
```

## FAQs

- I've switched to Kiosk mode, how do I get back to the settings? Triple tap the top of the screen, the menu bar will reappear for a few seconds.

## Links

- [App Store](https://apps.apple.com/gb/app/ha-dash/id6759347912)
- [Landing Page](https://ha-dashboard.github.io/ios-app/)
- [Support](https://ha-dashboard.github.io/ios-app/support.html)
- [Privacy Policy](https://ha-dashboard.github.io/ios-app/privacy.html)

## Privacy

HA Dashboard sends no personal data to the developer. Optional device diagnostics go only to the Home Assistant infrastructure you configure; camera/microphone media goes directly to authenticated RTSP clients while the app is foregrounded and never through a developer relay. See [PRIVACY.md](PRIVACY.md), the [live-streaming contract](docs/live-camera-streaming-v1.md), and the [1.2.6 release dossier](docs/releases/v1.2.6.md).

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
