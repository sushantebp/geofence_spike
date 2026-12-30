import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

class GeofenceView extends StatelessWidget {
  const GeofenceView({
    super.key,
    required this.isStarting,
    required this.isTracking,
    required this.checks,
    required this.entries,
    required this.technical,
    required this.onStart,
    this.message,
    this.onOpenSettings,
    this.distance,
    this.bearing,
    this.radius = 500,
  });

  final bool isStarting;
  final bool isTracking;
  final Map<String, bool> checks;
  final List<Map<String, dynamic>> entries;
  final List<String> technical;
  final VoidCallback onStart;
  final String? message;
  final VoidCallback? onOpenSettings;
  final double? distance;
  final double? bearing;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final top = [_status(context), _circle(context), _actions()];
    final bottom = [_checklist(context), _activity(context), _details()];

    return Scaffold(
      appBar: AppBar(title: const Text('Geofence')),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            if (box.maxWidth < 800) {
              return ListView(
                padding: const EdgeInsets.all(20),
                children: [...top, ...bottom],
              );
            }
            return Row(
              children: [
                for (final column in [top, bottom])
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.all(24),
                      children: column,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _status(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final healthy = checks.values.every((ok) => ok);
    final (icon, title, text) = !isTracking
        ? (Icons.location_off_outlined, 'Tracking is off', 'Tap Start to begin.')
        : healthy
        ? (
    Icons.my_location,
    'Tracking is on',
    'Your location updates when you leave the circle.',
    )
        : (
    Icons.error_outline,
    'Needs attention',
    'Check the items marked below.',
    );
    final filled = isTracking && healthy;
    final foreground = filled ? colors.onPrimary : colors.onSurface;

    return Semantics(
      liveRegion: true,
      child: AnimatedContainer(
        duration: _duration(context),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: filled ? colors.primary : colors.surface,
          border: Border.all(color: colors.outlineVariant),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          children: [
            Icon(icon, color: foreground, size: 32),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(color: foreground, fontSize: 20)),
                  Text(text, style: TextStyle(color: foreground)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _circle(BuildContext context) {
    final meters = distance;
    final label = !isTracking
        ? 'No circle yet'
        : meters == null
        ? 'Finding you…'
        : '${meters.round()} m of ${radius.round()} m';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 280),
            child: AspectRatio(
              aspectRatio: 1,
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: ((meters ?? 0) / radius).clamp(0.0, 1.0)),
                duration: _duration(context),
                curve: Curves.easeOutCubic,
                builder: (context, value, _) => CustomPaint(
                  painter: _CirclePainter(
                    fraction: value,
                    bearing: bearing ?? 0,
                    color: Theme.of(context).colorScheme.onSurface,
                    showUser: isTracking && meters != null,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(label, style: Theme.of(context).textTheme.titleMedium),
        ],
      ),
    );
  }

  Widget _actions() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: isStarting ? null : onStart,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          child: Text(isStarting ? 'Starting…' : 'Start tracking'),
        ),
        if (message != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(message!, textAlign: TextAlign.center),
          ),
        if (onOpenSettings != null)
          TextButton(
            onPressed: onOpenSettings,
            child: const Text('Open app settings'),
          ),
      ],
    );
  }

  Widget _checklist(BuildContext context) {
    return Column(
      children: [
        for (final check in checks.entries)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              check.value ? Icons.check_circle : Icons.warning_amber,
              semanticLabel: check.value ? 'Ready' : 'Needs attention',
            ),
            title: Text(check.key),
          ),
        const Divider(),
      ],
    );
  }

  Widget _activity(BuildContext context) {
    final visible = entries
        .where((e) => e['diagnostic'] == null && e['webhookResult'] != null)
        .take(10)
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Recent activity', style: Theme.of(context).textTheme.titleMedium),
        if (visible.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('Nothing yet.'),
          ),
        for (final entry in visible)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              entry['source'] == 'exit' ? Icons.logout : Icons.play_arrow,
            ),
            title: Text(
              entry['source'] == 'exit'
                  ? 'You left the area'
                  : 'Tracking started',
            ),
            subtitle: Text(
              '${entry['webhookResult'] == 'sent' ? 'Location sent' : 'Waiting to send'}'
                  ' · ${_age(entry['time'] as String)}',
            ),
          ),
      ],
    );
  }

  Widget _details() {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: const Text('Technical details'),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final line in technical) SelectableText(line),
        const Divider(),
        for (final entry in entries.take(50)) SelectableText('$entry'),
      ],
    );
  }

  Duration _duration(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 500);

  String _age(String time) {
    final age = DateTime.now().difference(DateTime.parse(time));
    if (age.inMinutes < 1) return 'just now';
    if (age.inHours < 1) return '${age.inMinutes} min ago';
    if (age.inDays < 1) return '${age.inHours} hr ago';
    return '${age.inDays} days ago';
  }
}

class _CirclePainter extends CustomPainter {
  const _CirclePainter({
    required this.fraction,
    required this.bearing,
    required this.color,
    required this.showUser,
  });

  final double fraction;
  final double bearing;
  final Color color;
  final bool showUser;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 12;
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;

    canvas.drawCircle(
      center,
      radius,
      Paint()..color = color.withValues(alpha: 0.06),
    );
    canvas.drawCircle(center, radius, line);
    canvas.drawCircle(center, 4, Paint()..color = color);

    if (!showUser) return;
    final angle = (bearing - 90) * math.pi / 180;
    final user =
        center + Offset(math.cos(angle), math.sin(angle)) * radius * fraction;
    canvas.drawLine(center, user, line);
    canvas.drawCircle(user, 10, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_CirclePainter old) =>
      old.fraction != fraction ||
          old.bearing != bearing ||
          old.color != color ||
          old.showUser != showUser;
}