import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/serial_operations.dart';
import '../../services/opml_service.dart';
import '../widgets/common.dart';

enum _SettingsAction {
  refresh,
  notifications,
  opmlExport,
  opmlImport,
  backupExport,
  backupImport,
}

final class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  final Set<_SettingsAction> _busyActions = {};
  final _settingsWrites = SerialOperations();
  String? _refreshProgress;
  String? _opmlProgress;

  @override
  Widget build(BuildContext context) {
    final speedState = ref.watch(speedProvider);
    final autoDeleteState = ref.watch(autoDeleteProvider);
    final refreshState = ref.watch(refreshIntervalProvider);
    final imagesState = ref.watch(remoteImagesProvider);
    final settings = ref.read(settingsRepositoryProvider);
    final speed = speedState.value ?? AppConstants.defaultSpeed;
    final autoDelete = autoDeleteState.value ?? AutoDeletePolicy.after1Day;
    final refresh = refreshState.value ?? RefreshInterval.every4Hours;
    final images = imagesState.value ?? true;
    final settingsError =
        speedState.error ??
        autoDeleteState.error ??
        refreshState.error ??
        imagesState.error;
    final package = ref.watch(packageInfoProvider).value;
    return Scaffold(
      appBar: AppBar(title: const PageTitle('Settings')),
      body: AppBackdrop(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: AppInsets.page,
              children: [
                if (settingsError != null)
                  InlineErrorView(
                    friendlyError(settingsError),
                    title: 'Couldn’t load settings',
                    onRetry: _reloadSettings,
                  ),
                const SectionHeader('Playback', horizontalPadding: 0),
                AppCard(
                  accent: AppConstants.cyan,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text('Playback speed'),
                      const SizedBox(height: AppSpacing.sm),
                      PlaybackSpeedSelector(
                        selected: speed,
                        onSelected: (value) async {
                          final audio = ref.read(audioHandlerProvider);
                          await _runSilent(() => audio.setSpeed(value / 100));
                        },
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      AdaptiveDropdownField<AutoDeletePolicy>(
                        initialValue: autoDelete,
                        label: 'Remove played downloads',
                        items: AutoDeletePolicy.values
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(
                                  _autoDeleteLabel(value),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (value) async {
                          if (value == null) return;
                          final downloads = ref.read(
                            downloadCoordinatorProvider,
                          );
                          await _runSilent(() async {
                            await settings.setAutoDelete(value);
                            await downloads.cleanupPlayed();
                          });
                        },
                      ),
                    ],
                  ),
                ),
                const SectionHeader('Feeds', horizontalPadding: 0),
                AppCard(
                  accent: AppConstants.magenta,
                  child: Column(
                    children: [
                      AdaptiveDropdownField<RefreshInterval>(
                        initialValue: refresh,
                        label: 'Background refresh',
                        helperText:
                            'Your device decides when to check for updates.',
                        items: RefreshInterval.values
                            .map(
                              (value) => DropdownMenuItem(
                                value: value,
                                child: Text(value.label),
                              ),
                            )
                            .toList(),
                        onChanged: (value) async {
                          if (value == null) return;
                          await _runSilent(
                            () => settings.setRefreshInterval(value),
                          );
                        },
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      AdaptiveSwitchTile(
                        value: images,
                        onChanged: (value) =>
                            _runSilent(() => settings.setRemoteImages(value)),
                        title: 'Remote images',
                        subtitle: 'Load artwork, link previews, and images in reader view and show notes. Live web pages load their own images.',
                      ),
                      _ActionTile(
                        icon: Icons.sync_rounded,
                        title: 'Refresh now',
                        subtitle:
                            _refreshProgress ??
                            'Checks every subscription for new items.',
                        busy: _busyActions.contains(_SettingsAction.refresh),
                        onTap: () =>
                            _runTracked(_SettingsAction.refresh, () async {
                              setState(
                                () => _refreshProgress = 'Starting refresh…',
                              );
                              try {
                                await refreshAllFeeds(
                                  context,
                                  ref,
                                  announceSuccess: true,
                                  onProgress: (completed, total) {
                                    if (!mounted) return;
                                    setState(
                                      () => _refreshProgress = total == 0
                                          ? 'No subscriptions to refresh'
                                          : 'Refreshing $completed of $total',
                                    );
                                  },
                                );
                              } finally {
                                if (mounted) {
                                  setState(() => _refreshProgress = null);
                                }
                              }
                            }),
                      ),
                      _ActionTile(
                        icon: Icons.notifications_outlined,
                        title: 'Notification permission',
                        subtitle: 'Allow notifications, then choose alerts in each feed’s settings.',
                        busy: _busyActions.contains(
                          _SettingsAction.notifications,
                        ),
                        onTap: () => _runTracked(
                          _SettingsAction.notifications,
                          () async {
                            final granted = await ref
                                .read(notificationServiceProvider)
                                .requestPermission();
                            if (context.mounted) {
                              showMessageSnackBar(
                                context,
                                granted
                                    ? 'Notifications allowed'
                                    : 'Notifications remain disabled',
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                const SectionHeader('Import and export', horizontalPadding: 0),
                AppCard(
                  accent: AppConstants.acid,
                  child: Column(
                    children: [
                      _ActionTile(
                        icon: Icons.dynamic_feed_rounded,
                        title: 'Export OPML',
                        subtitle: 'Export podcasts or feeds. The file may include private feed URLs. Share it with care.',
                        busy: _busyActions.contains(_SettingsAction.opmlExport),
                        onTap: () =>
                            _runTracked(_SettingsAction.opmlExport, () async {
                              final scope = await _chooseOpmlScope();
                              if (scope != null) await _exportOpml(scope);
                            }),
                      ),
                      _ActionTile(
                        icon: Icons.file_download_outlined,
                        title: 'Import OPML',
                        subtitle:
                            _opmlProgress ??
                            'Add podcasts and feeds from an OPML file.',
                        busy: _busyActions.contains(_SettingsAction.opmlImport),
                        onTap: () => _runTracked(
                          _SettingsAction.opmlImport,
                          _importOpml,
                        ),
                      ),
                      _ActionTile(
                        icon: Icons.archive_outlined,
                        title: 'Export local backup',
                        subtitle: 'Includes your subscriptions, history, and any private feed URLs that grant access. Keep the backup safe. Downloads stay on this device.',
                        busy: _busyActions.contains(
                          _SettingsAction.backupExport,
                        ),
                        onTap: () => _runTracked(_SettingsAction.backupExport, () async {
                          final needsAccess = await ref
                              .read(backupServiceProvider)
                              .exportAndShare(
                                sharePositionOrigin: _shareOrigin(context),
                              );
                          if (!context.mounted) return;
                          if (needsAccess.isEmpty) {
                            showMessageSnackBar(
                              context,
                              'Backup ready to share',
                            );
                          } else {
                            await showDialog<void>(
                              context: context,
                              builder: (context) => AlertDialog(
                                title: const Text(
                                  'Private feeds to reconnect after restore',
                                ),
                                scrollable: true,
                                content: Text(
                                  'These subscriptions and their history are included. After restoring on another device, open each feed’s settings and choose Update private access.\n\n${needsAccess.join('\n')}',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(context),
                                    child: const Text('Close'),
                                  ),
                                ],
                              ),
                            );
                          }
                        }),
                      ),
                      _ActionTile(
                        icon: Icons.unarchive_outlined,
                        title: 'Restore local backup',
                        subtitle:
                            'Merge a trickle backup ZIP with your library.',
                        busy: _busyActions.contains(
                          _SettingsAction.backupImport,
                        ),
                        onTap: () => _runTracked(_SettingsAction.backupImport, () async {
                          final result = await ref
                              .read(backupServiceProvider)
                              .pickAndImport();
                          if (context.mounted && result != null) {
                            showMessageSnackBar(
                              context,
                              'Restored ${formatCount(result.feeds, 'feed')}, '
                              '${formatCount(result.episodes, 'episode')}, '
                              'and ${formatCount(result.articles, 'feed item')}',
                            );
                          }
                        }),
                      ),
                    ],
                  ),
                ),
                const SectionHeader('Privacy', horizontalPadding: 0),
                const AppCard(
                  accent: AppConstants.magenta,
                  child: Text(
                    'Your library stays on this device. Searches in Apple Podcasts go to Apple. Opening a web page connects to the publisher.',
                    style: TextStyle(
                      color: AppConstants.secondaryText,
                      height: 1.5,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                AppCard(
                  onTap: () => showLicensePage(
                    context: context,
                    applicationName: 'trickle',
                    applicationLegalese: 'Third-party open-source licenses',
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.balance_rounded, color: AppConstants.cyan),
                      SizedBox(width: AppSpacing.md),
                      Expanded(child: Text('Open-source licenses')),
                      Icon(Icons.chevron_right_rounded),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.xl),
                if (package != null)
                  Text(
                    'trickle ${package.version} (${package.buildNumber})',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: AppConstants.secondaryText,
                      fontSize: 12,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _autoDeleteLabel(AutoDeletePolicy policy) => switch (policy) {
    AutoDeletePolicy.immediately => 'Immediately',
    AutoDeletePolicy.after1Day => '1 day',
    AutoDeletePolicy.after1Week => '1 week',
  };

  Future<void> _runTracked(
    _SettingsAction action,
    Future<void> Function() operation,
  ) async {
    if (_busyActions.contains(action)) return;
    setState(() => _busyActions.add(action));
    try {
      await operation();
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _busyActions.remove(action));
    }
  }

  Future<void> _importOpml() async {
    final service = ref.read(opmlServiceProvider);
    final scope =
        service.activeImportScope ?? await _chooseOpmlScope(importing: true);
    if (scope == null || !mounted) return;
    try {
      final result = await service.pickAndImport(
        scope: scope,
        onProgress: (completed, total) {
          if (!mounted) return;
          setState(
            () => _opmlProgress = total == 0
                ? 'No subscriptions found'
                : 'Importing $completed of $total',
          );
        },
      );
      if (mounted && result != null) {
        showMessageSnackBar(
          context,
          '${formatCount(result.imported, 'subscription')} imported'
          '${result.failed == 0 ? '' : ' · ${result.failed} failed'}',
        );
      }
    } finally {
      if (mounted) setState(() => _opmlProgress = null);
    }
  }

  Future<void> _exportOpml(OpmlScope scope) async {
    final result = await ref
        .read(opmlServiceProvider)
        .exportAndShare(
          scope: scope,
          sharePositionOrigin: _shareOrigin(context),
        );
    if (!mounted) return;
    final noun = switch (scope) {
      OpmlScope.podcasts => 'podcast',
      OpmlScope.reading => 'feed',
      OpmlScope.allSubscriptions => 'subscription',
    };
    final details = <String>[
      '${formatCount(result.exported, noun)} exported',
      if (result.skippedHeaderAuth case final count when count > 0)
        '${formatCount(count, 'feed')} requiring sign-in skipped',
      if (result.skippedMissingCredentials case final count when count > 0)
        '${formatCount(count, 'feed')} with missing sign-in details skipped',
    ];
    showMessageSnackBar(context, 'OPML ready · ${details.join(' · ')}');
  }

  Future<void> _runSilent(Future<void> Function() action) async {
    try {
      await _settingsWrites.run(action);
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    }
  }

  void _reloadSettings() {
    ref
      ..invalidate(speedProvider)
      ..invalidate(autoDeleteProvider)
      ..invalidate(refreshIntervalProvider)
      ..invalidate(remoteImagesProvider);
  }

  Future<OpmlScope?> _chooseOpmlScope({bool importing = false}) {
    return showModalBottomSheet<OpmlScope>(
      context: context,
      useRootNavigator: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          children: [
            ListTile(
              title: Text(
                importing
                    ? 'What are you importing?'
                    : 'What should the OPML include?',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.podcasts_rounded),
              title: const Text('Podcasts'),
              onTap: () => Navigator.pop(context, OpmlScope.podcasts),
            ),
            ListTile(
              leading: const Icon(Icons.rss_feed_rounded),
              title: const Text('Feeds'),
              onTap: () => Navigator.pop(context, OpmlScope.reading),
            ),
            ListTile(
              leading: const Icon(Icons.dynamic_feed_rounded),
              title: Text(
                importing ? 'Mixed subscriptions' : 'All subscriptions',
              ),
              subtitle: Text(
                importing
                    ? 'Use saved types when available'
                    : 'Podcasts, RSS, and YouTube feeds',
              ),
              onTap: () => Navigator.pop(context, OpmlScope.allSubscriptions),
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
        ),
      ),
    );
  }
}

Rect _shareOrigin(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize || box.size.isEmpty) {
    return const Rect.fromLTWH(0, 0, 1, 1);
  }
  return box.localToGlobal(Offset.zero) & box.size;
}

final class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final effectiveOnTap = busy ? null : onTap;
    if (MediaQuery.textScalerOf(context).scale(1) > 1.8) {
      return Semantics(
        button: true,
        enabled: !busy,
        liveRegion: busy,
        label: busy ? '$title. In progress. $subtitle' : '$title. $subtitle',
        excludeSemantics: true,
        onTap: effectiveOnTap,
        child: InkWell(
          onTap: effectiveOnTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Text(
                        title,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    if (busy)
                      const Padding(
                        padding: EdgeInsets.only(top: AppSpacing.xs),
                        child: SizedBox.square(
                          dimension: AppSizes.progressIndicator,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  subtitle,
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: AppConstants.secondaryText),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Semantics(
      button: true,
      enabled: !busy,
      liveRegion: busy,
      label: busy ? '$title. In progress. $subtitle' : '$title. $subtitle',
      excludeSemantics: true,
      onTap: effectiveOnTap,
      child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(subtitle),
        trailing: busy
            ? const SizedBox.square(
                dimension: AppSizes.progressIndicator,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.chevron_right_rounded),
        onTap: effectiveOnTap,
      ),
    );
  }
}
