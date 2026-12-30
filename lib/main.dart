import 'package:firebase_core/firebase_core.dart';
import 'package:geofence_spike/core/app_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:native_geofence/native_geofence.dart';

import 'firebase_options.dart';
import 'pages/geofence_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  await NativeGeofenceManager.instance.initialize();
  await notificationService.init();

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Geofence Spike',
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      home: const GeofencePage(),
    );
  }
}
