# geofence_spike

Flutter test of a moving 500 m geofence on Android and iOS, using `native_geofence` and `geolocator`.

**[Live explanation](https://sushantebp.github.io/geofence_spike/)**

Set your webhook URL in `lib/core/app_constant.dart`, then `flutter run`.

Terminated-state behaviour is not yet verified on real devices.

## Reuse in your project

1. Open [GEOFENCING.md](GEOFENCING.md) and copy it (copy button, top right on GitHub) into your project's root.
2. Tell your agent:

```text
Read GEOFENCING.md. Radius: 500 m. Upload URL: <URL>.
Show me your plan before writing any code.
```