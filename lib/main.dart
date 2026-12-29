import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'services/local_notification_service.dart';

final LocalNotificationService _notificationService =
    LocalNotificationService();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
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
      home: const NotificationTestPage(),
    );
  }
}

class NotificationTestPage extends StatefulWidget {
  const NotificationTestPage({super.key});

  @override
  State<NotificationTestPage> createState() => _NotificationTestPageState();
}

class _NotificationTestPageState extends State<NotificationTestPage> {
  bool _isRequestingPermission = false;

  Future<void> _requestPermissionAndShowNotification() async {
    if (_isRequestingPermission) return;

    setState(() => _isRequestingPermission = true);
    try {
      final status = await Permission.notification.request();
      if (status.isGranted || status.isProvisional) {
        await _notificationService.show(
          id: 1,
          title: 'Notification test',
          body: 'Local notifications are working.',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isRequestingPermission = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Geofence Spike')),
      body: Center(
        child: FilledButton(
          onPressed: _isRequestingPermission
              ? null
              : _requestPermissionAndShowNotification,
          child: Text(
            _isRequestingPermission
                ? 'Waiting for permission…'
                : 'Request permission and show notification',
          ),
        ),
      ),
    );
  }
}
