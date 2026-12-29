# Agent prompt: moving geofence in Flutter

Fill in the inputs, then give this whole file to your agent.

## Inputs
- Radius: `500 m`
- Upload URL / API endpoint: `<URL>` and auth method: `<none for test | describe>`
- Target: `<new spike | existing project>`
- Alert text for the notification: `<text>`

## Goal
Keep the backend's copy of the user's location roughly current, including when the app is closed, without paid SDKs or custom geofencing code.

Register one EXIT geofence around the user. On exit: get a position, register a new circle there, save the location, notify, upload.

This is not live tracking. The server decides who is "nearby" for an alert and sends a push (FCM). Push is out of scope unless asked.

## How to work
1. Read the project first: structure, state management, DI, routing, storage, networking, flavors and localisation. Follow those patterns. No new layers or unnecessary files.
2. Read the official README and changelog of every package at the version you install. READMEs win over this file.
3. Before writing code, show me the plan (files, packages, platform changes) and wait for approval.
4. Deliver complete files. Add localisation keys without `@description` metadata.
5. Say what you could not run or verify. Never call something fixed without seeing it work.

## Packages
Add with `flutter pub add`. Use current stable versions, but skip releases under 14 days old.

| Package                       | Job                                                                   | Seen on 2026-12-29                                                        |
|-------------------------------|-----------------------------------------------------------------------|---------------------------------------------------------------------------|
| `native_geofence`             | OS geofences and background callback                                  | 1.6.1 (then only days old); needs Flutter 3.44+, iOS 14+, Android API 24+ |
| `geolocator`                  | Current position                                                      | 14.2.0                                                                    |
| `permission_handler`          | "Always" location and other permissions                               | 13.x                                                                      |
| `flutter_local_notifications` | Local notification                                                    | 23.2.0; needs `compileSdk 37` and desugaring                              |
| `shared_preferences`          | State and pending payload (`SharedPreferencesAsync`)                  | latest                                                                    |
| `http`                        | Upload (use the project's client if it works in a background isolate) | latest                                                                    |

Do not use `flutter_background_geolocation` (paid licence on Android).

## Android setup (`src/main/AndroidManifest.xml`)
Permissions: `INTERNET`, `POST_NOTIFICATIONS`, `ACCESS_COARSE_LOCATION`, `ACCESS_FINE_LOCATION`, `ACCESS_BACKGROUND_LOCATION`, `RECEIVE_BOOT_COMPLETED`, `WAKE_LOCK`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_LOCATION`.

Inside `<application>`:
```xml
<receiver android:name="com.chunkytofustudios.native_geofence.receivers.NativeGeofenceBroadcastReceiver"
    android:exported="false"/>
<receiver android:name="com.chunkytofustudios.native_geofence.receivers.NativeGeofenceRebootBroadcastReceiver"
    android:exported="false">
    <intent-filter>
        <action android:name="android.intent.action.BOOT_COMPLETED"/>
        <action android:name="android.intent.action.MY_PACKAGE_REPLACED"/>
    </intent-filter>
</receiver>
<service android:name="com.chunkytofustudios.native_geofence.NativeGeofenceForegroundService"
    android:foregroundServiceType="location"
    android:permission="android.permission.BIND_JOB_SERVICE"
    android:exported="true"/>
```
Also: `minSdk` 24+, `compileSdk` and core library desugaring as `flutter_local_notifications` requires, and a monochrome drawable for the notification icon (not `launch_background`).

## iOS setup
`Info.plist`: `NSLocationWhenInUseUsageDescription` and `NSLocationAlwaysAndWhenInUseUsageDescription`, with clear text. Deployment target 14.0+.

`AppDelegate.swift`: without this the app crashes at launch.
```swift
import native_geofence

// Inside didFinishLaunchingWithOptions, NOT didInitializeImplicitFlutterEngine
NativeGeofencePlugin.setPluginRegistrantCallback { registry in
  GeneratedPluginRegistrant.register(with: registry)
}
UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
```
Keep existing AppDelegate code.

`permission_handler`: without extra setup iOS shows no prompt, or reports `denied` when Settings says Always.
- Swift Package Manager: permissions are detected from `Info.plist`. Check the README for notifications, then reset Xcode package caches.
- CocoaPods: add `PERMISSION_LOCATION=1` and `PERMISSION_NOTIFICATIONS=1` in the Podfile `post_install`, then `pod install`.

Check whether `geolocator` needs `UIBackgroundModes: location` or `AppleSettings` to read a position after a region wake. Test it; don't assume.

## Permissions flow
1. Location services on.
2. Location "while in use" (`geolocator` on iOS).
3. Explain why background location is needed, then ask for "Always" / "Allow all the time".
4. Notifications (denial must not block tracking).
- On iOS, trust `Geolocator.checkPermission() == LocationPermission.always`.
- Warn if precise location is off. On iOS, warn if Background App Refresh is off, because region events are not delivered.
- Permanently denied: offer to open Settings.

## Implementation rules
- One geofence, fixed ID, EXIT only, no initial trigger.
- Callback: top-level, `@pragma('vm:entry-point')`. It runs without UI in its own isolate, so it initialises everything it needs.
- Callback order: log entry, get position, register new circle, save payload, notify, upload once.
- Short timeouts (location 5 s, upload 4 s). iOS may give about 10 s.
- If the position fails, fall back to the event's triggering location, then a last known position outside the old circle. Never finish silently with tracking stuck.
- Wrap each step in its own try/catch.
- On app open/resume: re-register only if `getRegisteredGeofences()` doesn't contain the ID. Re-centring an existing circle loses pending exits.
- Keep only the latest unsent payload. Retry on the next exit and on app open.
- Ignore duplicate events (Android may run a callback twice).
- Provide Stop: remove the geofence and clear the flag and pending payload (also on logout).
- Payload: `lat`, `lng`, `accuracy`, `capturedAt` (UTC ISO 8601), `platform`, `source` (`start` | `exit`). The server ignores older `capturedAt`.
- Auth token must be readable in the background while the phone is locked.

## Required: Stop action
- A Stop button (and logout) that removes the geofence by ID, clears the tracking flag and deletes the pending payload.
- After Stop, app open/resume and an already running callback must not register the geofence or upload again: check the tracking flag first.

## Required: iOS Background App Refresh warning
- On iOS, read `Permission.backgroundRefresh.status` (check the installed `permission_handler` README) on Start and on resume.
- If it is not granted, show a warning that closed-app updates will not arrive, with a button to open Settings.
- Android is unchanged.

## Debug aids (debug builds only)
A panel with permissions, accuracy, registered geofences, circle centre and distance from it, plus a persisted step-by-step log. No location data or secrets in release logs.

## Testing
Run `flutter analyze`. Then:

| Case                                     | Expected                                                                                     |
|------------------------------------------|----------------------------------------------------------------------------------------------|
| Android emulator                         | Keep Google Maps open; move 1 km+                                                            |
| iOS Simulator                            | `xcrun simctl location booted set <lat,lng>`, Start, then `... start --speed=10 <from> <to>` |
| Background                               | Exit event arrives                                                                           |
| Swiped away (real device, release build) | Exit event arrives                                                                           |
| Second and third circle without opening  | Still arrives                                                                                |
| Reboot, unlock, don't open               | Arrives                                                                                      |
| Offline, then online                     | Saved payload arrives                                                                        |
| Android Force stop                       | Nothing until reopened (expected)                                                            |
| Tap Stop, move 1 km+, reopen             | No geofence, no upload                                                                       |
| iOS Background App Refresh off           | Warning is shown                                                                             |

Real phones are required for closed-app results. Include one Xiaomi, Oppo, Vivo or Samsung. Record delay and distance.

## Known limits (state these, don't hide them)
- Delivery is not guaranteed and can be minutes late.
- iOS region monitoring can relaunch a swiped-away app, with "Always" and Background App Refresh on. Verify on a device.
- Android battery savers can block wake-ups.
- Stores review background location strictly. Google Play needs a declaration and an in-app disclosure.

## Final report
Changed files, installed versions, deviations from this file and why, test results per case, and what is still unverified.