import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../host_service.dart';
import 'board_setup_screen.dart';
import '../audio_choice.dart';
import '../sims.dart';

/// The SIM phone's screen: link status and PIN, the SIM settings, and a
/// separate log page.
class HostScreen extends StatefulWidget {
  const HostScreen({super.key, required this.onChangeRole});

  final VoidCallback onChangeRole;

  @override
  State<HostScreen> createState() => _HostScreenState();
}

class _HostScreenState extends State<HostScreen> with WidgetsBindingObserver {
  final _host = HostService.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Keep the screen awake while the host screen is showing.
    WakelockPlus.enable();
    _host.start().then((_) => _host.requestPermissions());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _host.refreshPermissions();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _host,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(
            title: const Text('تليفون الخط'),
            actions: [
              IconButton(
                tooltip: 'السجل',
                icon: const Icon(Icons.receipt_long_outlined),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => _LogPage(host: _host),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'تغيير دور التليفون',
                icon: const Icon(Icons.swap_horiz),
                onPressed: () async {
                  await _host.stop();
                  widget.onChangeRole();
                },
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              if (_host.error != null)
                _Notice(
                  icon: Icons.error_outline,
                  color: scheme.errorContainer,
                  onColor: scheme.onErrorContainer,
                  title: _host.error!,
                  action: 'حاول تاني',
                  onAction: _host.start,
                ),
              if (_host.missingPermissions.isNotEmpty)
                _Notice(
                  icon: Icons.lock_outline,
                  color: scheme.tertiaryContainer,
                  onColor: scheme.onTertiaryContainer,
                  title: 'في صلاحيات ناقصة',
                  subtitle: _host.missingPermissions.join('، '),
                  action: 'اسمح',
                  onAction: _host.requestPermissions,
                ),
              _StatusCard(host: _host),
              const SizedBox(height: 24),
              const _SectionHeader('الخطوط'),
              if (_host.sims.isEmpty)
                const Card.outlined(
                  child: ListTile(
                    leading: Icon(Icons.sim_card_alert_outlined),
                    title: Text('مفيش شريحة شغالة'),
                    subtitle: Text('أو صلاحية التليفون لسه ناقصة'),
                  ),
                ),
              for (final sim in _host.sims) ...[
                _SimCard(host: _host, sim: sim),
                const SizedBox(height: 12),
              ],
              if (_host.sims.isNotEmpty) ...[
                const SizedBox(height: 12),
                const _SectionHeader('الخط الافتراضي'),
                _DefaultSimCard(host: _host),
              ],
              const SizedBox(height: 24),
              const _SectionHeader('طريقة الصوت'),
              _AudioMethodCard(host: _host),
            ],
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 0, 4, 8),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.color,
    required this.onColor,
    required this.title,
    required this.action,
    required this.onAction,
    this.subtitle,
  });

  final IconData icon;
  final Color color;
  final Color onColor;
  final String title;
  final String? subtitle;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card.filled(
        color: color,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(icon, color: onColor),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(color: onColor),
                    ),
                    if (subtitle != null)
                      Text(subtitle!, style: TextStyle(color: onColor)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(onPressed: onAction, child: Text(action)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Connected phone, the pairing PIN (large, with copy and refresh), the
/// address and whether the service is running.
class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.host});
  final HostService host;

  Future<void> _unpair(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.link_off),
        title: const Text('إلغاء الربط؟'),
        content: Text(
          'التليفون ده هينسى ${host.pairedDevices.join('، ')} ويعمل كود ربط جديد. '
          'علشان ترجع تربطه لازم تدخل الكود الجديد عليه.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('رجوع'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('إلغاء الربط'),
          ),
        ],
      ),
    );
    if (ok == true) await host.unpairAll();
  }

  Widget _paired(BuildContext context, bool connected) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card.filled(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  connected
                      ? Icons.link
                      : host.bleLinked
                      ? Icons.bluetooth_connected
                      : Icons.link_off,
                  color: scheme.onPrimaryContainer,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'مربوط بـ ${host.pairedDevices.join('، ')}',
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: scheme.onPrimaryContainer,
                        ),
                      ),
                      Text(
                        connected
                            ? 'متوصل دلوقتي'
                            : host.bleLinked
                            ? 'متوصل بالبلوتوث (التطبيق في الخلفية)'
                            : 'مش متوصل دلوقتي',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onPrimaryContainer.withValues(
                            alpha: 0.8,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Chip(
                  avatar: Icon(
                    Icons.circle,
                    size: 10,
                    color: host.running ? Colors.green : scheme.error,
                  ),
                  label: Text(host.running ? 'شغال' : 'واقف'),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                onPressed: () => _unpair(context),
                icon: const Icon(Icons.link_off),
                label: const Text('إلغاء الربط'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final connected = host.clientCount > 0;
    // With a paired phone the code is hidden; it comes back after unpairing.
    if (host.pairedDevices.isNotEmpty) {
      return _paired(context, connected);
    }
    return Card.filled(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  connected ? Icons.link : Icons.link_off,
                  color: scheme.onPrimaryContainer,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    connected
                        ? 'متوصل بـ ${host.clientNames.join('، ')}'
                        : 'مستني التليفون التاني',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                ),
                Chip(
                  avatar: Icon(
                    Icons.circle,
                    size: 10,
                    color: host.running ? Colors.green : scheme.error,
                  ),
                  label: Text(host.running ? 'شغال' : 'واقف'),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 20),
            Text(
              'كود الربط',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelLarge?.copyWith(
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                host.pin.isEmpty ? '······' : host.pin,
                textDirection: TextDirection.ltr,
                style: theme.textTheme.displayMedium?.copyWith(
                  color: scheme.onPrimaryContainer,
                  letterSpacing: 10,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton.icon(
                  onPressed: host.pin.isEmpty
                      ? null
                      : () {
                          Clipboard.setData(ClipboardData(text: host.pin));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('اتنسخ الكود')),
                          );
                        },
                  icon: const Icon(Icons.copy),
                  label: const Text('نسخ'),
                ),
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: host.resetPin,
                  icon: const Icon(Icons.refresh),
                  label: const Text('كود جديد'),
                ),
              ],
            ),
            const Divider(height: 24),
            Row(
              children: [
                Icon(
                  Icons.wifi,
                  size: 18,
                  color: scheme.onPrimaryContainer.withValues(alpha: 0.7),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    host.addresses.isEmpty
                        ? 'بيدوّر على عنوان الشبكة...'
                        : host.addresses.join('  ·  '),
                    textDirection: TextDirection.ltr,
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onPrimaryContainer.withValues(alpha: 0.8),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SimCard extends StatelessWidget {
  const _SimCard({required this.host, required this.sim});
  final HostService host;
  final Sim sim;

  void _save(void Function(SimSettings s) change) {
    final next = SimSettings.fromJson(host.simSettings.toJson());
    change(next);
    host.updateSimSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final settings = host.simSettings;
    final scheme = Theme.of(context).colorScheme;
    final carrier = sim.name.isNotEmpty ? sim.name : sim.carrier;
    return Card.outlined(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: CircleAvatar(
              backgroundColor: scheme.secondaryContainer,
              foregroundColor: scheme.onSecondaryContainer,
              child: Text(sim.badge),
            ),
            title: Text(carrier.isEmpty ? 'الخط ${sim.badge}' : carrier),
            subtitle: Text(
              sim.number.isEmpty ? 'الخط ${sim.badge}' : sim.number,
              textDirection: sim.number.isEmpty ? null : TextDirection.ltr,
              textAlign: TextAlign.start,
            ),
          ),
          const Divider(height: 1),
          SwitchListTile(
            secondary: const Icon(Icons.call_outlined),
            title: const Text('ابعت المكالمات'),
            subtitle: const Text(
              'المكالمات اللي بتيجي على الخط ده توصل للآيفون',
            ),
            value: settings.callsOn(sim.subId),
            onChanged: (v) => _save((s) => s.relayCalls[sim.subId] = v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.sms_outlined),
            title: const Text('ابعت الرسايل'),
            subtitle: const Text('رسايل الخط ده توصل للآيفون'),
            value: settings.smsOn(sim.subId),
            onChanged: (v) => _save((s) => s.relaySms[sim.subId] = v),
          ),
        ],
      ),
    );
  }
}

/// Which SIM new calls and messages from the other phone use. Each row
/// opens a bottom sheet with the choices.
class _DefaultSimCard extends StatelessWidget {
  const _DefaultSimCard({required this.host});
  final HostService host;

  String _label(int value) {
    if (value == SimChoice.ask) return 'اسأل كل مرة';
    for (final sim in host.sims) {
      if (sim.subId == value) return sim.label;
    }
    return 'الافتراضي بتاع التليفون';
  }

  Future<void> _choose(
    BuildContext context,
    String title,
    int current,
    void Function(SimSettings s, int v) apply,
  ) async {
    final choices = <(int, String)>[
      (SimChoice.system, 'الافتراضي بتاع التليفون'),
      if (host.sims.length > 1) (SimChoice.ask, 'اسأل كل مرة'),
      for (final sim in host.sims) (sim.subId, sim.label),
    ];
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            for (final (value, label) in choices)
              ListTile(
                leading: Icon(
                  value == current
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  color: value == current
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                title: Text(label),
                onTap: () => Navigator.pop(context, value),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null) return;
    final next = SimSettings.fromJson(host.simSettings.toJson());
    apply(next, picked);
    await host.updateSimSettings(next);
  }

  @override
  Widget build(BuildContext context) {
    final settings = host.simSettings;
    return Card.outlined(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            leading: const Icon(Icons.phone_forwarded_outlined),
            title: const Text('المكالمات الجديدة من'),
            subtitle: Text(_label(settings.callSim)),
            trailing: const Icon(Icons.expand_more),
            onTap: () => _choose(
              context,
              'المكالمات الجديدة من',
              settings.callSim,
              (s, v) => s.callSim = v,
            ),
          ),
          const Divider(height: 1, indent: 16, endIndent: 16),
          ListTile(
            leading: const Icon(Icons.forward_to_inbox_outlined),
            title: const Text('الرسايل الجديدة من'),
            subtitle: Text(_label(settings.smsSim)),
            trailing: const Icon(Icons.expand_more),
            onTap: () => _choose(
              context,
              'الرسايل الجديدة من',
              settings.smsSim,
              (s, v) => s.smsSim = v,
            ),
          ),
        ],
      ),
    );
  }
}

class _LogPage extends StatelessWidget {
  const _LogPage({required this.host});
  final HostService host;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: host,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('السجل')),
        body: host.log.isEmpty
            ? const Center(child: Text('مفيش حاجة لسه'))
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: host.log.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (context, i) {
                  final line = host.log[i];
                  final time = line.length > 5 ? line.substring(0, 5) : '';
                  final rest = line.length > 7 ? line.substring(7) : line;
                  return ListTile(
                    dense: true,
                    leading: Text(
                      time,
                      textDirection: TextDirection.ltr,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    title: Text(rest),
                  );
                },
              ),
      ),
    );
  }
}

class _AudioMethodCard extends StatelessWidget {
  const _AudioMethodCard({required this.host});
  final HostService host;

  void _info(BuildContext context, AudioChoice choice) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(choice.icon),
        title: Text(choice.title),
        content: Text(choice.info),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('تمام'),
          ),
        ],
      ),
    );
  }

  static const _uplinkLabels = {
    'auto': 'تلقائي',
    'direct': 'مباشر',
    'intercept': 'اعتراض المكالمة',
  };

  Future<void> _chooseUplink(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'لو المتصل مش سامع صوتك، جرّب طريقة تانية. التغيير بيسري من المكالمة الجاية.',
              ),
            ),
            for (final entry in _uplinkLabels.entries)
              ListTile(
                leading: Icon(
                  entry.key == host.uplinkMode
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                ),
                title: Text(entry.value),
                onTap: () => Navigator.pop(context, entry.key),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked != null) await host.setUplinkMode(picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card.outlined(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (final (i, choice) in AudioChoice.all.indexed) ...[
            if (i > 0) const Divider(height: 1, indent: 72),
            Builder(
              builder: (context) {
                final selected = host.audioMethod == choice.value;
                final usable = AudioChoice.usable(
                  choice.value,
                  host.rootAvailable,
                  host.boardState,
                );
                return ListTile(
                  contentPadding: const EdgeInsetsDirectional.only(
                    start: 16,
                    end: 4,
                  ),
                  enabled: usable,
                  selected: selected,
                  leading: CircleAvatar(
                    backgroundColor: selected
                        ? scheme.primaryContainer
                        : scheme.surfaceContainerHighest,
                    foregroundColor: selected
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                    child: Icon(choice.icon, size: 20),
                  ),
                  title: Text(choice.title),
                  subtitle: Text(
                    AudioChoice.status(
                      choice.value,
                      host.rootAvailable,
                      host.boardState,
                      host.rootGranted,
                      host.rootTelephonyTx,
                      host.shizukuState,
                      host.audioUplinkReady,
                    ),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (selected)
                        Icon(Icons.check_circle, color: scheme.primary),
                      IconButton(
                        tooltip: 'الاختيار ده بيعمل إيه',
                        icon: const Icon(Icons.info_outline),
                        onPressed: () => _info(context, choice),
                      ),
                    ],
                  ),
                  onTap: usable
                      ? () => host.setAudioMethod(choice.value)
                      : null,
                );
              },
            ),
          ],
          if (host.rootAvailable && host.audioMethod == 'root') ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: FilledButton.tonalIcon(
                onPressed: host.probingRoot ? null : host.testRoot,
                icon: host.probingRoot
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.verified_user_outlined),
                label: Text(
                  host.probingRoot
                      ? 'بجرب صلاحية الروت...'
                      : host.rootGranted
                      ? 'إعادة فحص الروت والصوت'
                      : 'تجهيز واختبار الروت',
                ),
              ),
            ),
          ],
          if (host.audioMethod == 'shizuku' &&
              host.shizukuState != 'ready') ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: FilledButton.tonalIcon(
                onPressed: () async {
                  if (host.shizukuState == 'no_permission') {
                    await host.requestShizuku();
                    await Future<void>.delayed(const Duration(seconds: 2));
                  }
                  await host.refreshAudioStatus();
                },
                icon: const Icon(Icons.lock_open_outlined),
                label: Text(
                  host.shizukuState == 'no_permission'
                      ? 'طلب إذن Shizuku'
                      : 'إعادة فحص Shizuku',
                ),
              ),
            ),
          ],
          if (host.audioMethod == 'shizuku') ...[
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('طريقة إرسال صوتك للمكالمة'),
              subtitle: Text(_uplinkLabels[host.uplinkMode] ?? 'تلقائي'),
              trailing: const Icon(Icons.expand_more),
              onTap: () => _chooseUplink(context),
            ),
          ],
          if (host.audioMethod == 'board') ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: FilledButton.tonalIcon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => BoardSetupScreen(host: host),
                  ),
                ),
                icon: const Icon(Icons.memory_outlined),
                label: Text(
                  host.board.found ? 'إدارة وإعداد بوردة ESP' : 'إعداد بوردة ESP',
                ),
              ),
            ),
          ],
          if (host.audioStreaming) ...[
            const Divider(height: 1),
            ListTile(
              leading: Icon(Icons.graphic_eq, color: scheme.primary),
              title: const Text('صوت المكالمة رايح للتليفون التاني دلوقتي'),
            ),
          ],
        ],
      ),
    );
  }
}
