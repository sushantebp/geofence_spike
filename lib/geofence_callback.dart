import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:native_geofence/native_geofence.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/app_constant.dart';
import 'services/local_notification_service.dart';

const String movingGeofenceId = 'moving-exit-geofence';
const String _geofenceLogsKey = 'geofence_activity_logs';
const String _pendingWebhookPayloadKey = 'geofence_pending_webhook_payload';
const String _geofenceTrackingStartedKey = 'geofence_tracking_started';
const Duration _locationTimeout = Duration(seconds: 5);
const Duration _webhookTimeout = Duration(seconds: 4);

final LocalNotificationService _notificationService =
    LocalNotificationService();

Future<Position> getCurrentGeofencePosition() {
  return Geolocator.getCurrentPosition(
    locationSettings: Platform.isIOS
        ? AppleSettings(
            timeLimit: _locationTimeout,
            allowBackgroundLocationUpdates: true,
          )
        : const LocationSettings(timeLimit: _locationTimeout),
  );
}

Position _positionFromTriggerLocation(Location location, DateTime? timestamp) =>
    Position(
      latitude: location.latitude,
      longitude: location.longitude,
      timestamp: timestamp ?? DateTime.now(),
      accuracy: 0,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

bool _isOutsideTriggeredGeofence(
  Position position,
  GeofenceCallbackParams params,
) {
  final oldGeofence = params.geofences
      .where((geofence) => geofence.id == movingGeofenceId)
      .firstOrNull;
  if (oldGeofence == null) return false;
  final distance = Geolocator.distanceBetween(
    oldGeofence.location.latitude,
    oldGeofence.location.longitude,
    position.latitude,
    position.longitude,
  );
  return distance > oldGeofence.radiusMeters;
}

Future<void> registerMovingGeofence(Position position) async {
  final Geofence geofence = Geofence(
    id: movingGeofenceId,
    location: Location(
      latitude: position.latitude,
      longitude: position.longitude,
    ),
    radiusMeters: 500,
    triggers: {GeofenceEvent.exit},
    iosSettings: const IosGeofenceSettings(initialTrigger: false),
    androidSettings: const AndroidGeofenceSettings(initialTriggers: {}),
  );

  await NativeGeofenceManager.instance.createGeofence(
    geofence,
    geofenceCallback,
  );
}

Future<void> saveGeofenceLog({Position? position, String? error}) async {
  final entry = <String, Object?>{
    'time': DateTime.now().toUtc().toIso8601String(),
    ...?_positionLogFields(position),
    ...?_errorLogField(error),
  };
  final SharedPreferencesAsync preferences = SharedPreferencesAsync();
  final List<String> logs =
      await preferences.getStringList(_geofenceLogsKey) ?? <String>[];
  logs.insert(0, jsonEncode(entry));
  await preferences.setStringList(_geofenceLogsKey, logs);
}

Map<String, Object?> createLocationWebhookPayload(
  Position position, {
  required String source,
}) => {
  'lat': position.latitude,
  'lng': position.longitude,
  'accuracy': position.accuracy,
  'capturedAt': position.timestamp.toUtc().toIso8601String(),
  'platform': Platform.isAndroid ? 'android' : 'ios',
  'source': source,
};

Future<void> savePendingWebhookPayload(Map<String, Object?> payload) async {
  await SharedPreferencesAsync().setString(
    _pendingWebhookPayloadKey,
    jsonEncode(payload),
  );
}

Future<String> retryPendingWebhookUpload() async {
  Map<String, dynamic>? payload;
  try {
    final SharedPreferencesAsync preferences = SharedPreferencesAsync();
    final encodedPayload = await preferences.getString(
      _pendingWebhookPayloadKey,
    );
    if (encodedPayload == null) return 'no pending payload';

    payload = jsonDecode(encodedPayload) as Map<String, dynamic>;
    final response = await http
        .post(
          Uri.parse(AppConstant.webhookUrl),
          headers: const {'Content-Type': 'application/json'},
          body: encodedPayload,
        )
        .timeout(_webhookTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('Webhook returned HTTP ${response.statusCode}.');
    }

    if (await preferences.getString(_pendingWebhookPayloadKey) ==
        encodedPayload) {
      await preferences.remove(_pendingWebhookPayloadKey);
    }
    await _trySaveWebhookResult(payload, result: 'sent');
    return 'sent';
  } catch (error) {
    await _trySaveWebhookResult(
      payload,
      result: 'error',
      error: 'Webhook upload failed: $error',
    );
    return 'error: $error';
  }
}

Future<void> _trySaveWebhookResult(
  Map<String, dynamic>? payload, {
  required String result,
  String? error,
}) async {
  try {
    await _saveWebhookResult(payload, result: result, error: error);
  } catch (logError) {
    debugPrint('Could not save webhook result to activity log: $logError');
  }
}

Future<void> _saveWebhookResult(
  Map<String, dynamic>? payload, {
  required String result,
  String? error,
}) async {
  final entry = <String, Object?>{
    'time': DateTime.now().toUtc().toIso8601String(),
    ...?_payloadLogFields(payload),
    ...?_payloadSourceField(payload),
    'webhookResult': result,
    ...?_errorLogField(error),
  };
  final preferences = SharedPreferencesAsync();
  final logs = await preferences.getStringList(_geofenceLogsKey) ?? <String>[];
  logs.insert(0, jsonEncode(entry));
  await preferences.setStringList(_geofenceLogsKey, logs);
}

Map<String, Object?>? _payloadLogFields(Map<String, dynamic>? payload) =>
    payload == null
    ? null
    : {
        'latitude': payload['lat'],
        'longitude': payload['lng'],
        'accuracy': payload['accuracy'],
      };

Map<String, Object?>? _payloadSourceField(Map<String, dynamic>? payload) {
  final source = payload?['source'];
  return source is String ? {'source': source} : null;
}

Map<String, Object?>? _positionLogFields(Position? position) => position == null
    ? null
    : {
        'latitude': position.latitude,
        'longitude': position.longitude,
        'accuracy': position.accuracy,
      };

Map<String, Object?>? _errorLogField(String? error) =>
    error == null ? null : {'error': error};

Future<List<String>> loadGeofenceLogs() async {
  return await SharedPreferencesAsync().getStringList(_geofenceLogsKey) ??
      <String>[];
}

Future<bool> wasGeofenceTrackingStarted() async {
  return await SharedPreferencesAsync().getBool(_geofenceTrackingStartedKey) ??
      false;
}

Future<void> saveGeofenceTrackingStarted(bool started) async {
  await SharedPreferencesAsync().setBool(_geofenceTrackingStartedKey, started);
}

Future<void> logGeofenceDiagnostic(
  String message, {
  String? eventType,
  String? error,
  Position? position,
}) async {
  final locationDetails = position == null
      ? ''
      : ' lat=${position.latitude} lng=${position.longitude} accuracy=${position.accuracy}';
  debugPrint(
    '[Geofence diagnostic] $message$locationDetails${error == null ? '' : ': $error'}',
  );
  final entry = <String, Object?>{
    'time': DateTime.now().toUtc().toIso8601String(),
    'diagnostic': message,
    ...?_eventTypeLogField(eventType),
    ...?_positionLogFields(position),
    ...?_errorLogField(error),
  };
  try {
    final preferences = SharedPreferencesAsync();
    final logs =
        await preferences.getStringList(_geofenceLogsKey) ?? <String>[];
    logs.insert(0, jsonEncode(entry));
    await preferences.setStringList(_geofenceLogsKey, logs);
  } catch (logError) {
    debugPrint('[Geofence diagnostic] Could not persist log: $logError');
  }
}

Map<String, Object?>? _eventTypeLogField(String? eventType) =>
    eventType == null ? null : {'eventType': eventType};

@pragma('vm:entry-point')
Future<void> geofenceCallback(GeofenceCallbackParams params) async {
  await logGeofenceDiagnostic('Callback entered', eventType: params.event.name);
  await logGeofenceDiagnostic('Event type: ${params.event.name}');
  if (params.event != GeofenceEvent.exit) {
    await logGeofenceDiagnostic('Callback skipped: event is not exit');
    return;
  }

  Position? position;
  try {
    await logGeofenceDiagnostic('Location lookup started');
    position = await getCurrentGeofencePosition();
    await logGeofenceDiagnostic('Location obtained', position: position);
  } catch (error) {
    await logGeofenceDiagnostic(
      'Location lookup failed',
      error: error.toString(),
    );
    final triggerLocation = params.location;
    if (triggerLocation != null) {
      position = _positionFromTriggerLocation(
        triggerLocation,
        params.triggeredAt,
      );
      await logGeofenceDiagnostic(
        'Using triggering location fallback',
        position: position,
      );
    } else {
      try {
        await logGeofenceDiagnostic('Last known location lookup started');
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null &&
            _isOutsideTriggeredGeofence(lastKnown, params)) {
          position = lastKnown;
          await logGeofenceDiagnostic(
            'Using last known location outside old geofence',
            position: position,
          );
        } else {
          await logGeofenceDiagnostic(
            'Last known location unavailable or inside old geofence; skipped',
            position: lastKnown,
          );
        }
      } catch (fallbackError) {
        await logGeofenceDiagnostic(
          'Last known location lookup failed',
          error: fallbackError.toString(),
        );
      }
    }
  }

  if (position != null) {
    try {
      await logGeofenceDiagnostic(
        'Geofence registration started',
        position: position,
      );
      await NativeGeofenceManager.instance.initialize();
      await registerMovingGeofence(position);
      await logGeofenceDiagnostic(
        'Geofence registration succeeded',
        position: position,
      );
    } catch (error) {
      await logGeofenceDiagnostic(
        'Geofence registration failed',
        error: error.toString(),
        position: position,
      );
    }

    try {
      await logGeofenceDiagnostic(
        'Pending payload save started',
        position: position,
      );
      final payload = createLocationWebhookPayload(position, source: 'exit');
      await savePendingWebhookPayload(payload);
      await logGeofenceDiagnostic('Pending payload saved', position: position);
    } catch (error) {
      await logGeofenceDiagnostic(
        'Pending payload save failed',
        error: error.toString(),
        position: position,
      );
    }
  } else {
    await logGeofenceDiagnostic('Pending payload save skipped: no location');
    await logGeofenceDiagnostic('Geofence registration skipped: no location');
  }

  try {
    await logGeofenceDiagnostic('Notification service initialization started');
    await _notificationService.init();
    await logGeofenceDiagnostic('Notification service initialized');
    await logGeofenceDiagnostic('Notification send started');
    await _notificationService.show(
      id: DateTime.now().millisecondsSinceEpoch.remainder(2147483647),
      title: 'Geofence exit detected',
      body: 'The device exited the 500 m geofence.',
    );
    await logGeofenceDiagnostic('Notification sent');
  } catch (error) {
    await logGeofenceDiagnostic(
      'Notification send failed',
      error: error.toString(),
    );
  }

  try {
    await logGeofenceDiagnostic('Webhook upload started');
    final result = await retryPendingWebhookUpload();
    await logGeofenceDiagnostic('Webhook upload result: $result');
  } catch (error) {
    await logGeofenceDiagnostic(
      'Webhook upload failed',
      error: error.toString(),
    );
  }
}
