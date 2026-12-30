import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:geolocator/geolocator.dart';
import 'package:material_ui/material_ui.dart';
import 'package:native_geofence/native_geofence.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'geofence_callback.dart';
import 'services/local_notification_service.dart';

final LocalNotificationService _notificationService =
    LocalNotificationService();
const String _startupNotificationPermissionAttemptedKey =
    'startup_notification_permission_attempted';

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
  String? _locationAccuracyWarning;
  List<String> _logs = const [];
  List<String> _permissionStatuses = const [];
  Future<void>? _pendingWebhookRetry;
  Future<void>? _geofenceRestore;
  StreamSubscription<Position>? _distanceSubscription;
  bool _isAppResumed = true;
  bool _locationServicesEnabled = false;
  String _locationServicesStatus = 'Checking…';
  String _foregroundLocationStatus = 'Checking…';
  String _backgroundLocationStatus = 'Checking…';
  String _accuracyStatus = 'Checking…';
  List<ActiveGeofence> _registeredGeofences = const [];
  String? _registeredGeofencesError;
  Position? _distancePosition;
  String? _distanceStreamError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_retryPendingWebhook());
    unawaited(_refreshDiagnosticsAfterRestore());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_requestStartupNotificationPermission());
    });
  }

  Future<void> _requestStartupNotificationPermission() async {
    try {
      final preferences = SharedPreferencesAsync();
      if (await preferences.getBool(
            _startupNotificationPermissionAttemptedKey,
          ) ??
          false) {
        return;
      }

      final current = await _notificationService.checkPermission();
      if (current.isGranted || current.isProvisional || current.isRestricted) {
        await preferences.setBool(
          _startupNotificationPermissionAttemptedKey,
          true,
        );
        return;
      }

      // Persist before displaying the system UI so dismissal, denial, or an app
      // interruption cannot trigger another automatic prompt on the next launch.
      await preferences.setBool(
        _startupNotificationPermissionAttemptedKey,
        true,
      );
      final status = await _notificationService.requestPermission();
      if (status.isPermanentlyDenied && mounted) {
        setState(() => _canOpenAppSettings = true);
      }
    } catch (error, stackTrace) {
      debugPrint('Could not request startup notification permission: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_distanceSubscription?.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isAppResumed = true;
      unawaited(_retryPendingWebhook());
      unawaited(_refreshDiagnosticsAfterRestore());
    } else if (state == AppLifecycleState.paused) {
      _isAppResumed = false;
      unawaited(_stopDistanceTracking());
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

  Future<void> _restoreGeofenceIfNeeded() {
    return _geofenceRestore ??= _performGeofenceRestore().whenComplete(
      () => _geofenceRestore = null,
    );
  }

  Future<void> _performGeofenceRestore() async {
    try {
      if (!await wasGeofenceTrackingStarted()) return;

      final geofences = await NativeGeofenceManager.instance
          .getRegisteredGeofences();
      if (geofences.any((geofence) => geofence.id == movingGeofenceId)) {
        await saveGeofenceLog(
          error: 'Geofence restore skipped: moving geofence is already registered.',
        );
        return;
      }

      final locationPermission = await Geolocator.checkPermission();
      final hasForegroundPermission =
          locationPermission == LocationPermission.whileInUse ||
          locationPermission == LocationPermission.always;
      final hasBackgroundPermission = Platform.isIOS
          ? locationPermission == LocationPermission.always
          : (await Permission.locationAlways.status).isGranted;
      if (!hasForegroundPermission || !hasBackgroundPermission) return;

      if (!await Geolocator.isLocationServiceEnabled()) {
        throw StateError('Location Services are turned off.');
      }
      final position = await getCurrentGeofencePosition();
      await registerMovingGeofence(position);
      await saveGeofenceLog(position: position);
    } catch (error) {
      await saveGeofenceLog(error: 'Could not restore geofence: $error');
    }
    await _loadLogs();
  }

  Future<void> _refreshDiagnosticsAfterRestore() async {
    await _refreshDiagnosticStatus();
    await _restoreGeofenceIfNeeded();
    await _refreshDiagnosticStatus();
  }

  Future<void> _refreshDiagnosticStatus() async {
    try {
      if (Platform.isIOS) {
        final permission = await Geolocator.checkPermission();
        if (mounted) {
          setState(() {
            _foregroundLocationStatus = permission.name;
            _backgroundLocationStatus = permission == LocationPermission.always
                ? 'granted (always)'
                : permission.name;
          });
        }
      } else {
        final foreground = await Permission.locationWhenInUse.status;
        final background = await Permission.locationAlways.status;
        if (mounted) {
          setState(() {
            _foregroundLocationStatus = foreground.toString();
            _backgroundLocationStatus = background.toString();
          });
        }
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _foregroundLocationStatus = 'Unavailable: $error';
          _backgroundLocationStatus = 'Unavailable: $error';
        });
      }
    }

    try {
      final enabled = await Geolocator.isLocationServiceEnabled();
      if (mounted) {
        setState(() {
          _locationServicesEnabled = enabled;
          _locationServicesStatus = enabled ? 'On' : 'Off';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _locationServicesEnabled = false;
          _locationServicesStatus = 'Unavailable: $error';
        });
      }
      _distanceStreamError = 'Could not check location services: $error';
    }

    try {
      final accuracy = await Geolocator.getLocationAccuracy();
      if (mounted) {
        setState(() {
          _accuracyStatus = switch (accuracy) {
            LocationAccuracyStatus.precise => 'Precise',
            LocationAccuracyStatus.reduced => 'Approximate',
            LocationAccuracyStatus.unknown => 'Unknown',
          };
        });
      }
    } catch (error) {
      if (mounted) setState(() => _accuracyStatus = 'Unavailable: $error');
    }

    try {
      final geofences = await NativeGeofenceManager.instance
          .getRegisteredGeofences();
      await logGeofenceDiagnostic(
        'getRegisteredGeofences returned ${geofences.length} active: $geofences',
      );
      if (mounted) {
        setState(() {
          _registeredGeofences = geofences;
          _registeredGeofencesError = null;
        });
      }
    } catch (error) {
      await logGeofenceDiagnostic(
        'getRegisteredGeofences failed',
        error: error.toString(),
      );
      if (mounted) {
        setState(() {
          _registeredGeofences = const [];
          _registeredGeofencesError = error.toString();
        });
      }
    }
    _syncDistanceTracking();
  }

  ActiveGeofence? get _movingGeofence {
    for (final geofence in _registeredGeofences) {
      if (geofence.id == movingGeofenceId) return geofence;
    }
    return null;
  }

  double? get _distanceFromCircleCenter {
    final geofence = _movingGeofence;
    final position = _distancePosition;
    if (geofence == null || position == null) return null;
    return Geolocator.distanceBetween(
      position.latitude,
      position.longitude,
      geofence.location.latitude,
      geofence.location.longitude,
    );
  }

  void _syncDistanceTracking() {
    final foregroundGranted =
        _foregroundLocationStatus == PermissionStatus.granted.toString() ||
        _foregroundLocationStatus == PermissionStatus.limited.toString();
    final shouldTrack =
        _isAppResumed &&
        foregroundGranted &&
        _locationServicesEnabled &&
        _movingGeofence != null;
    if (!shouldTrack) {
      unawaited(_stopDistanceTracking());
      return;
    }
    if (_distanceSubscription != null) return;

    _distanceSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 25,
          ),
        ).listen(
          (position) {
            if (!mounted) return;
            setState(() {
              _distancePosition = position;
              _distanceStreamError = null;
            });
          },
          onError: (Object error, StackTrace stackTrace) {
            if (mounted) {
              setState(() => _distanceStreamError = error.toString());
            }
          },
        );
  }

  Future<void> _stopDistanceTracking() async {
    final subscription = _distanceSubscription;
    _distanceSubscription = null;
    if (subscription != null) await subscription.cancel();
  }

  Future<void> _startGeofence() async {
    if (_isStarting) return;
    setState(() {
      _isStarting = true;
      _canOpenAppSettings = false;
      _message = null;
      _locationAccuracyWarning = null;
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

      final accuracy = await Geolocator.getLocationAccuracy();
      if (accuracy != LocationAccuracyStatus.precise && mounted) {
        setState(() {
          _locationAccuracyWarning =
              'Precise location is off. Geofence alerts may be less accurate.';
        });
      }

      bool hasAlwaysPermission;
      if (Platform.isIOS) {
        final permission = await Geolocator.checkPermission();
        _recordPermissionStatus(
          'locationAlways before request',
          permission.name,
        );
        hasAlwaysPermission = permission == LocationPermission.always;
      } else {
        final permission = await Permission.locationAlways.status;
        _logPermissionStatus('locationAlways before request', permission);
        hasAlwaysPermission = permission.isGranted;
      }
      if (!hasAlwaysPermission) {
        if (!mounted) return;
        final shouldRequestAlways = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Allow background location?'),
            content: const Text(
              'Location is used to send nearby High alerts even when the app is closed.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Not now'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Continue'),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (shouldRequestAlways != true) {
          const message =
              'Background location is needed for alerts when the app is closed.';
          await saveGeofenceLog(error: message);
          await _loadLogs();
          _setMessage(message);
          return;
        }
        if (Platform.isIOS) {
          final requested = await Permission.locationAlways.request();
          _logPermissionStatus('locationAlways request result', requested);
          final permission = await Geolocator.checkPermission();
          _recordPermissionStatus(
            'locationAlways after request',
            permission.name,
          );
          hasAlwaysPermission = permission == LocationPermission.always;
        } else {
          final requested = await Permission.locationAlways.request();
          _logPermissionStatus('locationAlways after request', requested);
          hasAlwaysPermission = requested.isGranted;
        }
      }
      if (!hasAlwaysPermission) {
        const message =
            'Always allow location access to receive geofence alerts in the background.';
        await saveGeofenceLog(error: message);
        await _loadLogs();
        _setMessage(message);
        return;
      }

      bool notificationGranted;
      final before = await _notificationService.checkPermission();
      _logPermissionStatus('notification before request', before);
      final status = before.isDenied
          ? await _notificationService.requestPermission()
          : before;
      _logPermissionStatus('notification after request', status);
      notificationGranted = status.isGranted || status.isProvisional;
      if (!notificationGranted) {
        _setMessage(
          'Notification permission was not granted. The geofence will still start, but alerts may not be shown.',
        );
      }

      final position = await getCurrentGeofencePosition();
      final payload = createLocationWebhookPayload(position, source: 'start');
      await savePendingWebhookPayload(payload);
      await registerMovingGeofence(position);
      await saveGeofenceTrackingStarted(true);
      await retryPendingWebhookUpload();
      await _loadLogs();
      await _refreshDiagnosticStatus();
      if (notificationGranted) {
        _setMessage('Geofence started. Leave the 500 m area to move it.');
      }
    } catch (error) {
      await saveGeofenceLog(error: error.toString());
      await _loadLogs();
      await _refreshDiagnosticStatus();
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
            if (_locationAccuracyWarning != null) ...[
              const SizedBox(height: 8),
              Text(
                _locationAccuracyWarning!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            if (_permissionStatuses.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final status in _permissionStatuses)
                Text(status, style: Theme.of(context).textTheme.bodySmall),
            ],
            _buildLocationStatusPanel(),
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
                        final diagnostic = entry['diagnostic'] as String?;
                        final eventType = entry['eventType'] as String?;
                        final age = _formatAge(DateTime.now().difference(time));
                        final locationDetails = error != null
                            ? 'Error: $error'
                            : diagnostic ??
                                  (entry['latitude'] is num
                                      ? _locationDetails(entry, entries, index)
                                      : 'Activity recorded');
                        final source = entry['source'] as String?;
                        final webhookResult = entry['webhookResult'] as String?;
                        final details = [
                          if (eventType != null) 'Event: $eventType',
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

  Widget _buildLocationStatusPanel() {
    final movingGeofence = _movingGeofence;
    final distance = _distanceFromCircleCenter;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Location diagnostics',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Text('Location permission: $_foregroundLocationStatus'),
            Text('Always permission: $_backgroundLocationStatus'),
            Text('Accuracy: $_accuracyStatus'),
            Text('Location Services: $_locationServicesStatus'),
            Text(
              'getRegisteredGeofences(): ${_registeredGeofencesError ?? _registeredGeofences}',
            ),
            if (_registeredGeofences.isEmpty &&
                _registeredGeofencesError == null)
              const Text('Circle: not registered'),
            for (final geofence in _registeredGeofences)
              Text(
                '${geofence.id}: center ${geofence.location.latitude.toStringAsFixed(6)}, ${geofence.location.longitude.toStringAsFixed(6)}; radius ${geofence.radiusMeters.toStringAsFixed(0)} m',
              ),
            if (movingGeofence != null)
              Text(
                'Circle center: ${movingGeofence.location.latitude.toStringAsFixed(6)}, ${movingGeofence.location.longitude.toStringAsFixed(6)}',
              ),
            if (movingGeofence != null)
              Text(
                'Circle radius: ${movingGeofence.radiusMeters.toStringAsFixed(0)} m',
              ),
            if (movingGeofence != null)
              Text(
                'Distance from circle center: ${distance == null ? 'Waiting for location…' : _formatDistance(distance)}',
              ),
            if (_distanceStreamError != null)
              Text('Distance update error: $_distanceStreamError'),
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
