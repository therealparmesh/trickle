import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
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
  Future<void> _settingsWriteTail = Future<void>.value();
  String? _refreshProgress;
  String? _opmlProgress;

  @override
  Widget build(BuildContext context) {
    final speedState = ref.watch(speedProvider);
    final autoDeleteState = ref.watch(autoDeleteProvider);
    final refreshState = ref.watch(refreshIntervalProvider);
    final imagesState = ref.watch(remoteImagesProvider);
    final readerScaleState = ref.watch(readerTextScaleProvider);
    final audio = ref.read(audioHandlerProvider);
    final downloads = ref.read(downloadCoordinatorProvider);
    final settings = ref.read(settingsRepositoryProvider);
    final speed = speedState.value ?? AppConstants.defaultSpeed;
    final autoDelete = autoDeleteState.value ?? AutoDeletePolicy.after1Day;
    final refresh = refreshState.value ?? RefreshInterval.every4Hours;
    final images = imagesState.value ?? true;
    final readerScale = readerScaleState.value ?? 100;
    final settingsError =
        speedState.error ??
        autoDeleteState.error ??
        refreshState.error ??
        imagesState.error ??
        readerScaleState.error;
    final package = ref.watch(packageInfoProvider).value;
    return Scaffold(
      appBar: AppBar(title: const PageTitle('Settings')),
      body: AppBackdrop(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.lg,
                48,
              ),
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
                        onSelected: (value) =>
                            _runSilent(() => audio.setSpeed(value / 100)),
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
                            'Scheduled by your device; timing is approximate.',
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
                        subtitle: 'Loads artwork, reader images, show-note images, and link previews from publishers.',
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      AdaptiveDropdownField<int>(
                        initialValue: readerScale,
                        label: 'Reader text size',
                        helperText: 'Used for article titles and body text.',
                        items: [
                          for (var value = 80; value <= 150; value += 10)
                            DropdownMenuItem(
                              value: value,
                              child: Text(value == 100 ? 'Default' : '$value%'),
                            ),
                        ],
                        onChanged: (value) async {
                          if (value == null) return;
                          await _runSilent(
                            () => settings.setReaderTextScale(value),
                          );
                        },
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
                        subtitle: 'Required before alerts chosen in feed settings can appear.',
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
                        subtitle: 'Choose podcasts, feeds, or all compatible subscriptions.',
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
                        subtitle: _opmlProgress ?? 'Imports podcast, RSS, and YouTube subscriptions from standard OPML files.',
                        busy: _busyActions.contains(_SettingsAction.opmlImport),
                        onTap: () => _runTracked(_SettingsAction.opmlImport, () async {
                          final scope = await _chooseOpmlScope(importing: true);
                          if (scope == null || !mounted) return;
                          try {
                            final result = await ref
                                .read(opmlServiceProvider)
                                .pickAndImport(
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
                            if (context.mounted && result != null) {
                              showMessageSnackBar(
                                context,
                                '${result.imported} ${result.imported == 1 ? 'subscription' : 'subscriptions'} imported · ${result.failed} failed',
                              );
                            }
                          } finally {
                            if (mounted) {
                              setState(() => _opmlProgress = null);
                            }
                          }
                        }),
                      ),
                      _ActionTile(
                        icon: Icons.archive_outlined,
                        title: 'Export local backup',
                        subtitle: 'Includes subscriptions and local history. Private feeds may need sign-in after restore. Downloaded media stays on this device.',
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
                        subtitle: 'Merges a trickle ZIP with your library.',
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
                              '${result.feeds} feeds · ${result.episodes} episodes · ${result.articles} feed items restored',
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
                    'trickle doesn’t collect your information.',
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
                Text(
                  'trickle ${package?.version ?? ''} (${package?.buildNumber ?? ''})',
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

  Future<void> _exportOpml(OpmlScope scope) async {
    final result = await ref
        .read(opmlServiceProvider)
        .exportAndShare(
          scope: scope,
          sharePositionOrigin: _shareOrigin(context),
        );
    if (!mounted) return;
    final noun = switch (scope) {
      OpmlScope.podcasts => ('podcast', 'podcasts'),
      OpmlScope.reading => ('feed', 'feeds'),
      OpmlScope.allSubscriptions => ('subscription', 'subscriptions'),
    };
    final details = <String>[
      '${result.exported} ${result.exported == 1 ? noun.$1 : noun.$2} exported',
      if (result.skippedHeaderAuth case final count when count > 0)
        '$count header-authenticated feed${count == 1 ? '' : 's'} skipped',
      if (result.skippedMissingCredentials case final count when count > 0)
        '$count feed${count == 1 ? '' : 's'} with unavailable credentials skipped',
    ];
    showMessageSnackBar(context, 'OPML ready · ${details.join(' · ')}');
  }

  Future<void> _runSilent(Future<void> Function() action) async {
    final result = _settingsWriteTail.then((_) => action());
    _settingsWriteTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    try {
      await result;
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    }
  }

  void _reloadSettings() {
    ref
      ..invalidate(speedProvider)
      ..invalidate(autoDeleteProvider)
      ..invalidate(refreshIntervalProvider)
      ..invalidate(remoteImagesProvider)
      ..invalidate(readerTextScaleProvider);
  }

  Future<OpmlScope?> _chooseOpmlScope({bool importing = false}) {
    return showModalBottomSheet<OpmlScope>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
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
