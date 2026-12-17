import 'package:material_ui/material_ui.dart';

import 'glass.dart';
import 'scope.dart';

/// Connections, simultaneous downloads, speed limit and theme.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  static const _limits = <int>[0, 256, 512, 1024, 2048, 5120, 10240];

  @override
  Widget build(BuildContext context) {
    final manager = ManagerScope.of(context);
    final s = manager.settings;
    final theme = Theme.of(context);
    final limitIndex = _limits.indexOf(s.speedLimitKBps).clamp(0, _limits.length - 1);
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: const Text('Settings'),
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
      ),
      body: GlassBackground(
        child: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
            children: [
              _Section(
                title: 'Speed',
                children: [
                  _SliderTile(
                    label: 'Connections per download',
                    hint: 'More connections download faster. Some servers allow only a few.',
                    value: s.maxConnections,
                    min: 1,
                    max: 16,
                    onChanged: (v) => manager.updateSettings((s) => s.maxConnections = v),
                  ),
                  _SliderTile(
                    label: 'Downloads at the same time',
                    hint: 'The rest wait in line and start automatically.',
                    value: s.maxSimultaneous,
                    min: 1,
                    max: 5,
                    onChanged: (v) => manager.updateSettings((s) => s.maxSimultaneous = v),
                  ),
                  _SliderTile(
                    label: 'Speed limit',
                    hint: 'For all downloads together.',
                    value: limitIndex,
                    min: 0,
                    max: _limits.length - 1,
                    display: (i) => _limits[i] == 0
                        ? 'Unlimited'
                        : _limits[i] >= 1024
                            ? '${_limits[i] ~/ 1024} MB/s'
                            : '${_limits[i]} KB/s',
                    onChanged: (i) => manager.updateSettings((s) => s.speedLimitKBps = _limits[i]),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _Section(
                title: 'Look',
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(value: 'system', label: Text('Auto'), icon: Icon(Icons.brightness_auto_rounded)),
                        ButtonSegment(value: 'light', label: Text('Light'), icon: Icon(Icons.light_mode_rounded)),
                        ButtonSegment(value: 'dark', label: Text('Dark'), icon: Icon(Icons.dark_mode_rounded)),
                      ],
                      selected: {s.theme},
                      onSelectionChanged: (v) => manager.updateSettings((s) => s.theme = v.first),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _Section(
                title: 'About',
                children: [
                  Text('MDM: Mobile Download Manager', style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 4),
                  Text(
                    'Downloads are saved in your phone\'s Download/MDM folder (on iPhone: Files → On My iPhone → MDM).',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return GlassPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }
}

class _SliderTile extends StatelessWidget {
  const _SliderTile({
    required this.label,
    required this.hint,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.display,
  });

  final String label;
  final String hint;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;
  final String Function(int value)? display;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = display?.call(value) ?? '$value';
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(label, style: theme.textTheme.bodyLarge)),
              Text(shown, style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.primary)),
            ],
          ),
          Slider(
            value: value.toDouble(),
            min: min.toDouble(),
            max: max.toDouble(),
            divisions: max - min,
            label: shown,
            onChanged: (v) => onChanged(v.round()),
          ),
          Text(hint, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }
}
