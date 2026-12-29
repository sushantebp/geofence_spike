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
const Duration _locationTimeout = Duration(seconds: 5);
const Duration _webhookTimeout = Duration(seconds: 4);

final LocalNotificationService _notificationService =
    LocalNotificationService();

Future<Position> getCurrentGeofencePosition() {
  return Geolocator.getCurrentPosition(
    locationSettings: const LocationSettings(timeLimit: _locationTimeout),
  );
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
  final preferences = SharedPreferencesAsync();
  final logs = await preferences.getStringList(_geofenceLogsKey) ?? <String>[];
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

Future<void> retryPendingWebhookUpload() async {
  Map<String, dynamic>? payload;
  try {
    final preferences = SharedPreferencesAsync();
    final encodedPayload = await preferences.getString(
      _pendingWebhookPayloadKey,
    );
    if (encodedPayload == null) return;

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
  } catch (error) {
    await _trySaveWebhookResult(
      payload,
      result: 'error',
      error: 'Webhook upload failed: $error',
    );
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

@pragma('vm:entry-point')
Future<void> geofenceCallback(GeofenceCallbackParams params) async {
  if (params.event != GeofenceEvent.exit) return;

  try {
    await NativeGeofenceManager.instance.initialize();
    await _notificationService.init();

    await retryPendingWebhookUpload();
    final position = await getCurrentGeofencePosition();
    final payload = createLocationWebhookPayload(position, source: 'exit');
    await savePendingWebhookPayload(payload);
    await registerMovingGeofence(position);
    await retryPendingWebhookUpload();
    await _notificationService.show(
      id: DateTime.now().millisecondsSinceEpoch.remainder(2147483647),
      title: 'Geofence moved',
      body: 'A new 500 m exit geofence was set around your current location.',
    );
  } catch (error) {
    await saveGeofenceLog(error: error.toString());
  }
}
