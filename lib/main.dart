import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:native_geofence/native_geofence.dart';
import 'package:permission_handler/permission_handler.dart';

import 'geofence_callback.dart';
import 'services/local_notification_service.dart';

final LocalNotificationService _notificationService =
    LocalNotificationService();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await NativeGeofenceManager.instance.initialize();
  await _notificationService.init();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Geofence Spike',
      theme: ThemeData(colorScheme: .fromSeed(seedColor: Colors.blue)),
      home: const GeofencePage(),
    );
  }
}

class GeofencePage extends StatefulWidget {
  const GeofencePage({super.key});

  @override
  State<GeofencePage> createState() => _GeofencePageState();
}

class _GeofencePageState extends State<GeofencePage>
    with WidgetsBindingObserver {
  bool _isStarting = false;
  bool _canOpenAppSettings = false;
  String? _message;
  List<String> _logs = const [];
  List<String> _permissionStatuses = const [];
  Future<void>? _pendingWebhookRetry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_retryPendingWebhook());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_retryPendingWebhook());
    }
  }

  Future<void> _loadLogs() async {
    final logs = await loadGeofenceLogs();
    if (mounted) setState(() => _logs = logs);
  }

  Future<void> _retryPendingWebhook() {
    return _pendingWebhookRetry ??= _performPendingWebhookRetry().whenComplete(
      () => _pendingWebhookRetry = null,
    );
  }

  Future<void> _performPendingWebhookRetry() async {
    await retryPendingWebhookUpload();
    await _loadLogs();
  }

  Future<void> _startGeofence() async {
    if (_isStarting) return;
    setState(() {
      _isStarting = true;
      _canOpenAppSettings = false;
      _message = null;
      _permissionStatuses = const [];
    });

    try {
      await _retryPendingWebhook();
      if (Platform.isIOS) {
        final servicesEnabled = await Geolocator.isLocationServiceEnabled();
        _recordPermissionStatus(
          'location services',
          servicesEnabled.toString(),
        );
        if (!servicesEnabled) {
          const message = 'Turn on Location Services to start the geofence.';
          await saveGeofenceLog(error: message);
          await _loadLogs();
          _setMessage(message);
          return;
        }
      }

      final LocationPermission whileInUse;
      if (Platform.isIOS) {
        final current = await Geolocator.checkPermission();
        _recordPermissionStatus(
          'foreground location before request',
          current.name,
        );
        whileInUse = current == LocationPermission.denied
            ? await Geolocator.requestPermission()
            : current;
        _recordPermissionStatus(
          'foreground location after request',
          whileInUse.name,
        );
      } else {
        final status = await Permission.locationWhenInUse.status;
        _logPermissionStatus('locationWhenInUse before request', status);
        final requested = await Permission.locationWhenInUse.request();
        _logPermissionStatus('locationWhenInUse after request', requested);
        whileInUse = requested.isGranted
            ? LocationPermission.whileInUse
            : LocationPermission.denied;
      }

      if (whileInUse != LocationPermission.whileInUse &&
          whileInUse != LocationPermission.always) {
        if (whileInUse == LocationPermission.deniedForever && mounted) {
          setState(() => _canOpenAppSettings = true);
        }
        const message =
            'Location while in use is required to start the geofence.';
        await saveGeofenceLog(error: message);
        await _loadLogs();
        _setMessage(message);
        return;
      }

      final alwaysBefore = await Permission.locationAlways.status;
      _logPermissionStatus('locationAlways before request', alwaysBefore);
      final always = await Permission.locationAlways.request();
      _logPermissionStatus('locationAlways after request', always);
      if (!always.isGranted) {
        const message =
            'Always allow location access to receive geofence alerts in the background.';
        await saveGeofenceLog(error: message);
        await _loadLogs();
        _setMessage(message);
        return;
      }

      bool notificationGranted;
      if (Platform.isIOS) {
        final iosNotifications = _notificationService.iosNotifications;
        final before = await iosNotifications?.checkPermissions();
        _recordPermissionStatus(
          'notifications before request',
          before?.isEnabled.toString() ?? 'unknown',
        );
        if (!(before?.isEnabled ?? false)) {
          await iosNotifications?.requestPermissions(
            alert: true,
            badge: true,
            sound: true,
          );
        }
        final after = await iosNotifications?.checkPermissions();
        _recordPermissionStatus(
          'notifications after request',
          after?.isEnabled.toString() ?? 'unknown',
        );
        notificationGranted = after?.isEnabled ?? false;
      } else {
        final before = await Permission.notification.status;
        _logPermissionStatus('notification before request', before);
        final status = await Permission.notification.request();
        _logPermissionStatus('notification after request', status);
        notificationGranted = status.isGranted || status.isProvisional;
      }
      if (!notificationGranted) {
        _setMessage(
          'Notification permission was not granted. The geofence will still start, but alerts may not be shown.',
        );
      }

      final position = await getCurrentGeofencePosition();
      final payload = createLocationWebhookPayload(position, source: 'start');
      await savePendingWebhookPayload(payload);
      await registerMovingGeofence(position);
      await retryPendingWebhookUpload();
      await _loadLogs();
      if (notificationGranted) {
        _setMessage('Geofence started. Leave the 500 m area to move it.');
      }
    } catch (error) {
      await saveGeofenceLog(error: error.toString());
      await _loadLogs();
      _setMessage('Could not start the geofence: $error');
    } finally {
      if (mounted) setState(() => _isStarting = false);
    }
  }

  void _setMessage(String message) {
    if (mounted) setState(() => _message = message);
  }

  void _logPermissionStatus(String permission, PermissionStatus status) {
    _recordPermissionStatus(permission, status.toString());
    if (status.isPermanentlyDenied && mounted) {
      setState(() => _canOpenAppSettings = true);
    }
  }

  void _recordPermissionStatus(String permission, String status) {
    final entry = '$permission: $status';
    debugPrint('Permission $entry');
    if (mounted) {
      setState(() => _permissionStatuses = [..._permissionStatuses, entry]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = _logs
        .map((log) => jsonDecode(log) as Map<String, dynamic>)
        .toList();

    return Scaffold(
      appBar: AppBar(title: const Text('Moving Geofence')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FilledButton(
              onPressed: _isStarting ? null : _startGeofence,
              child: Text(_isStarting ? 'Starting…' : 'Start geofence'),
            ),
            if (_message != null) ...[
              const SizedBox(height: 12),
              Text(_message!),
            ],
            if (_permissionStatuses.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final status in _permissionStatuses)
                Text(status, style: Theme.of(context).textTheme.bodySmall),
            ],
            if (_canOpenAppSettings) ...[
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: openAppSettings,
                child: const Text('Open app settings'),
              ),
            ],
            const SizedBox(height: 20),
            Text(
              'Activity log',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: _logs.isEmpty
                  ? const Center(child: Text('No geofence activity yet.'))
                  : ListView.builder(
                      itemCount: entries.length,
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        final time = DateTime.parse(entry['time'] as String)
                            .toLocal();
                        final error = entry['error'] as String?;
                        final age = _formatAge(DateTime.now().difference(time));
                        final locationDetails = error == null
                            ? _locationDetails(entry, entries, index)
                            : 'Error: $error';
                        final source = entry['source'] as String?;
                        final webhookResult = entry['webhookResult'] as String?;
                        final details = [
                          if (source != null) 'Source: $source',
                          locationDetails,
                          if (webhookResult != null) 'Webhook: $webhookResult',
                        ].join('\n');
                        return ListTile(
                          title: Text('${_formatTime(time)} · $age'),
                          subtitle: Text(details),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  String _locationDetails(
    Map<String, dynamic> entry,
    List<Map<String, dynamic>> entries,
    int index,
  ) {
    final latitude = (entry['latitude'] as num).toDouble();
    final longitude = (entry['longitude'] as num).toDouble();
    final accuracy = (entry['accuracy'] as num).round();
    final previous = _previousSuccessfulEntry(entries, index);
    final distance = previous == null
        ? 'First location'
        : 'Moved ${_formatDistance(_distanceBetween(entry, previous))} since previous location';

    return 'Latitude: ${latitude.toStringAsFixed(6)}\n'
        'Longitude: ${longitude.toStringAsFixed(6)}\n'
        'Accuracy: ±$accuracy m\n'
        '$distance';
  }

  Map<String, dynamic>? _previousSuccessfulEntry(
    List<Map<String, dynamic>> entries,
    int index,
  ) {
    for (
      var olderIndex = index + 1;
      olderIndex < entries.length;
      olderIndex++
    ) {
      final olderEntry = entries[olderIndex];
      if (olderEntry['error'] == null && olderEntry['latitude'] is num) {
        return olderEntry;
      }
    }
    return null;
  }

  double _distanceBetween(
    Map<String, dynamic> first,
    Map<String, dynamic> second,
  ) {
    return Geolocator.distanceBetween(
      (first['latitude'] as num).toDouble(),
      (first['longitude'] as num).toDouble(),
      (second['latitude'] as num).toDouble(),
      (second['longitude'] as num).toDouble(),
    );
  }

  String _formatDistance(double meters) => meters >= 1000
      ? '${(meters / 1000).toStringAsFixed(2)} km'
      : '${meters.round()} m';

  String _formatTime(DateTime time) {
    String twoDigits(int value) => value.toString().padLeft(2, '0');

    return '${time.year}-${twoDigits(time.month)}-${twoDigits(time.day)} '
        '${twoDigits(time.hour)}:${twoDigits(time.minute)}:${twoDigits(time.second)}';
  }

  String _formatAge(Duration age) {
    if (age.isNegative || age.inSeconds < 60) return 'just now';
    if (age.inMinutes < 60) return '${age.inMinutes} min ago';
    if (age.inHours < 24) return '${age.inHours} hr ago';
    if (age.inDays < 30) return '${age.inDays} days ago';
    final months = age.inDays ~/ 30;
    if (months < 12) return '$months mo ago';
    final years = age.inDays ~/ 365;
    return '$years yr ago';
  }
}
