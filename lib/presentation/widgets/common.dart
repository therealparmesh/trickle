import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/progress_operation.dart';
import '../../core/url_identity.dart';
import '../../core/youtube_support.dart';
import '../../data/database/app_database.dart';
import 'design_system.dart';

Future<void> runUiAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } on Object catch (error) {
    if (context.mounted) showErrorSnackBar(context, error);
  }
}

Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  String cancelLabel = 'Cancel',
  bool destructive = false,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(cancelLabel),
        ),
        FilledButton(
          style: destructive
              ? FilledButton.styleFrom(
                  backgroundColor: AppConstants.danger,
                  foregroundColor: AppConstants.background,
                )
              : null,
          onPressed: () => Navigator.pop(context, true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

void showErrorSnackBar(BuildContext context, Object error) {
  showMessageSnackBar(context, friendlyError(error));
}

void showMessageSnackBar(
  BuildContext context,
  String message, {
  SnackBarAction? action,
}) {
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message), action: action));
}

/// Saved items can outlive the subscription and its entry in the library.
final class RetainedSourceLink extends StatelessWidget {
  const RetainedSourceLink(this.feed, {super.key});
  final Feed feed;

  @override
  Widget build(BuildContext context) {
    final podcast = feed.kind == FeedKind.podcast.index;
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: podcast ? AppConstants.cyan : AppConstants.magenta,
      ),
      onPressed: () => context.push('/feed/${feed.id}'),
      icon: Icon(
        podcast ? Icons.podcasts_rounded : Icons.dynamic_feed_outlined,
      ),
      label: Text(podcast ? 'View podcast' : 'View feed'),
    );
  }
}

// Reserve space for the title beside Back and up to four toolbar actions.
bool useCompactToolbar(BuildContext context) =>
    MediaQuery.sizeOf(context).width < 360 ||
    MediaQuery.textScalerOf(context).scale(1) > 1.5;

final class AppSearchBar extends StatelessWidget {
  const AppSearchBar({
    required this.controller,
    required this.hintText,
    required this.onChanged,
    this.onSubmitted,
    this.autoFocus = false,
    super.key,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool autoFocus;

  @override
  Widget build(BuildContext context) => SearchBar(
    controller: controller,
    autoFocus: autoFocus,
    textInputAction: TextInputAction.search,
    textCapitalization: TextCapitalization.none,
    smartDashesType: SmartDashesType.disabled,
    smartQuotesType: SmartQuotesType.disabled,
    hintText: hintText,
    leading: const Icon(Icons.search_rounded),
    trailing: [
      if (controller.text.isNotEmpty)
        IconButton(
          tooltip: 'Clear search',
          onPressed: () {
            controller.clear();
            onChanged('');
          },
          icon: const Icon(Icons.close_rounded),
        ),
    ],
    onChanged: onChanged,
    onSubmitted: onSubmitted,
  );
}

final class PageTitle extends StatelessWidget {
  const PageTitle(this.title, {super.key});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: title,
      header: true,
      excludeSemantics: true,
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 2,
        child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}

Future<void> refreshAllFeeds(
  BuildContext context,
  WidgetRef ref, {
  bool announceSuccess = false,
  ProgressCallback? onProgress,
}) async {
  try {
    final result = await ref
        .read(syncCoordinatorProvider)
        .refresh(onProgress: onProgress);
    if (!context.mounted) return;
    if (result.failedFeeds > 0) {
      final count = result.failedFeeds;
      showMessageSnackBar(
        context,
        'Couldn’t refresh ${formatCount(count, 'feed')}',
        action: SnackBarAction(
          label: 'Review',
          onPressed: () async {
            if (!context.mounted) return;
            await showDialog<void>(
              context: context,
              builder: (_) => const _RefreshErrorsDialog(),
            );
          },
        ),
      );
    } else if (announceSuccess) {
      showMessageSnackBar(context, 'Feeds refreshed');
    }
  } on Object catch (error) {
    if (context.mounted) showErrorSnackBar(context, error);
  }
}

final class _RefreshErrorsDialog extends ConsumerWidget {
  const _RefreshErrorsDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feeds = ref.watch(feedsProvider);
    return AlertDialog(
      scrollable: true,
      title: const Text('Refresh errors'),
      content: SizedBox(
        width: AppSizes.dialogWidth,
        height: MediaQuery.sizeOf(context).height / 2,
        child: feeds.when(
          data: (items) {
            final failed = items
                .where((feed) => feed.refreshError != null)
                .toList();
            if (failed.isEmpty) {
              return const Center(child: Text('No feeds need attention.'));
            }
            return ListView.builder(
              itemCount: failed.length,
              itemBuilder: (context, index) {
                final feed = failed[index];
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(feed.title),
                  subtitle: Text(feed.refreshError!),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    final router = GoRouter.of(context);
                    Navigator.pop(context);
                    await router.push<void>('/feed/${feed.id}');
                  },
                );
              },
            );
          },
          loading: () => const LoadingView(label: 'Loading feeds'),
          error: (error, _) => ErrorView(
            friendlyError(error),
            onRetry: () => ref.invalidate(feedsProvider),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

final class LibraryShortcutGrid extends StatelessWidget {
  const LibraryShortcutGrid({required this.children, super.key});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 3.2);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final columns = textScale > 1.5 || constraints.maxWidth < 320 ? 1 : 2;
          return Column(
            children: [
              for (var i = 0; i < children.length; i += columns) ...[
                if (i > 0) const SizedBox(height: AppSpacing.sm),
                IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: children[i]),
                      if (columns == 2) ...[
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: i + 1 < children.length
                              ? children[i + 1]
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

final class EpisodeTitle extends StatelessWidget {
  const EpisodeTitle({
    required this.title,
    required this.explicit,
    this.maxLines = 2,
    this.textAlign = TextAlign.start,
    this.style,
    super.key,
  });

  final String title;
  final bool explicit;
  final int? maxLines;
  final TextAlign textAlign;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    final textScaler = MediaQuery.textScalerOf(context);
    final lineHeight =
        textScaler.scale(effectiveStyle.fontSize ?? 14) *
        (effectiveStyle.height ?? 1.2);
    final badgeTop = ((lineHeight - 13) / 2).clamp(0.0, double.infinity);
    return Semantics(
      label: explicit ? '$title, explicit' : title,
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: textAlign == TextAlign.center
            ? MainAxisAlignment.center
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (explicit)
            Padding(
              padding: EdgeInsets.only(right: AppSpacing.xs, top: badgeTop),
              child: const _ExplicitBadge(),
            ),
          Flexible(
            fit: FlexFit.loose,
            child: Text(
              title,
              maxLines: maxLines,
              overflow: maxLines == null
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
              textAlign: textAlign,
              style: style,
            ),
          ),
        ],
      ),
    );
  }
}

final class _ExplicitBadge extends StatelessWidget {
  const _ExplicitBadge();

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 13,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: AppConstants.secondaryText, width: 1),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Center(
          child: MediaQuery.withNoTextScaling(
            child: Text(
              'E',
              textHeightBehavior: const TextHeightBehavior(
                applyHeightToFirstAscent: false,
                applyHeightToLastDescent: false,
              ),
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: AppConstants.secondaryText,
                fontSize: 8,
                height: 1,
                fontWeight: FontWeight.w700,
                letterSpacing: 0,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class TrickleMark extends StatelessWidget {
  const TrickleMark({this.size = 92, super.key});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      image: true,
      label: 'trickle',
      child: SizedBox.square(
        dimension: size,
        child: const CustomPaint(painter: _TrickleMarkPainter()),
      ),
    );
  }
}

final class _TrickleMarkPainter extends CustomPainter {
  const _TrickleMarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 1024, size.height / 1024);
    canvas
      ..translate(512, 512)
      ..scale(1.35)
      ..translate(-512, -512);

    final headphoneBand = Paint()
      ..color = AppConstants.magenta
      ..style = PaintingStyle.stroke
      ..strokeWidth = 46
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      Path()
        ..moveTo(286, 570)
        ..cubicTo(286, 380, 386, 278, 512, 278)
        ..cubicTo(638, 278, 738, 380, 738, 570),
      headphoneBand,
    );

    final droplet = Path()
      ..moveTo(512, 168)
      ..cubicTo(512, 168, 310, 410, 310, 582)
      ..cubicTo(310, 720, 400, 818, 512, 818)
      ..cubicTo(624, 818, 714, 720, 714, 582)
      ..cubicTo(714, 410, 512, 168, 512, 168)
      ..close();
    canvas.drawPath(droplet, Paint()..color = AppConstants.surface);
    canvas.drawPath(
      droplet,
      Paint()
        ..color = AppConstants.cyan
        ..style = PaintingStyle.stroke
        ..strokeWidth = 38
        ..strokeJoin = StrokeJoin.round,
    );

    final cupFill = Paint()..color = AppConstants.background;
    final cupStroke = Paint()
      ..color = AppConstants.magenta
      ..style = PaintingStyle.stroke
      ..strokeWidth = 34;
    for (final rect in const [
      Rect.fromLTWH(244, 520, 112, 202),
      Rect.fromLTWH(668, 520, 112, 202),
    ]) {
      final cup = RRect.fromRectAndRadius(rect, const Radius.circular(42));
      canvas.drawRRect(cup, cupFill);
      canvas.drawRRect(cup, cupStroke);
    }

    final cyanDetail = Paint()
      ..color = AppConstants.cyan
      ..style = PaintingStyle.stroke
      ..strokeWidth = 20
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(326, 570), const Offset(326, 672), cyanDetail);
    canvas.drawLine(const Offset(698, 570), const Offset(698, 672), cyanDetail);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

final class GlassIconButton extends StatelessWidget {
  const GlassIconButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        label: tooltip,
        excludeSemantics: true,
        onTap: onPressed,
        child: Material(
          color: AppConstants.surface.withValues(alpha: 0.94),
          shape: const CutCornerBorder(cut: AppCuts.small),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: SizedBox.square(
              dimension: AppSizes.control,
              child: Icon(
                icon,
                size: AppSizes.icon,
                color: AppConstants.primaryText,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class PlaybackSpeedSelector extends StatelessWidget {
  const PlaybackSpeedSelector({
    required this.selected,
    required this.onSelected,
    super.key,
  });

  final int selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    if (textScale > 1.5) {
      return LayoutBuilder(
        builder: (context, constraints) {
          const spacing = AppSpacing.sm;
          final width = (constraints.maxWidth - spacing) / 2;
          return Wrap(
            spacing: spacing,
            runSpacing: spacing,
            children: [
              for (final value in AppConstants.allowedSpeeds)
                SizedBox(
                  width: width,
                  child: _SpeedCell(
                    value: value,
                    selected: selected == value,
                    onTap: () => onSelected(value),
                  ),
                ),
            ],
          );
        },
      );
    }
    return Row(
      children: [
        for (var index = 0; index < AppConstants.allowedSpeeds.length; index++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(
                right: index == AppConstants.allowedSpeeds.length - 1
                    ? 0
                    : AppSpacing.sm,
              ),
              child: _SpeedCell(
                value: AppConstants.allowedSpeeds[index],
                selected: selected == AppConstants.allowedSpeeds[index],
                onTap: () => onSelected(AppConstants.allowedSpeeds[index]),
              ),
            ),
          ),
      ],
    );
  }
}

final class AdaptiveDropdownField<T> extends StatelessWidget {
  const AdaptiveDropdownField({
    required this.label,
    required this.initialValue,
    required this.items,
    required this.onChanged,
    this.helperText,
    super.key,
  });

  final String label;
  final String? helperText;
  final T? initialValue;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;

  @override
  Widget build(BuildContext context) {
    final separateLabel = MediaQuery.textScalerOf(context).scale(1) > 1.8;
    final field = InputDecorator(
      decoration: InputDecoration(
        labelText: separateLabel ? null : label,
        helperText: separateLabel ? null : helperText,
      ),
      isEmpty: initialValue == null,
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: initialValue,
          isDense: true,
          isExpanded: true,
          items: items,
          onChanged: onChanged,
        ),
      ),
    );
    if (!separateLabel) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(label),
        const SizedBox(height: AppSpacing.sm),
        field,
        if (helperText case final helper?) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            helper,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: AppConstants.secondaryText),
          ),
        ],
      ],
    );
  }
}

final class AdaptiveSwitchTile extends StatelessWidget {
  const AdaptiveSwitchTile({
    required this.value,
    required this.onChanged,
    required this.title,
    this.subtitle,
    this.secondary,
    super.key,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String title;
  final String? subtitle;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.textScalerOf(context).scale(1) <= 1.8) {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: value,
        onChanged: onChanged,
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle!),
        secondary: secondary,
      );
    }
    final enabled = onChanged != null;
    return Semantics(
      container: true,
      toggled: value,
      enabled: enabled,
      label: subtitle == null ? title : '$title. $subtitle',
      onTap: enabled ? () => onChanged!(!value) : null,
      excludeSemantics: true,
      child: InkWell(
        onTap: enabled ? () => onChanged!(!value) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (secondary != null) ...[
                    SizedBox.square(dimension: AppSizes.icon, child: secondary),
                    const SizedBox(width: AppSpacing.md),
                  ],
                  Expanded(child: Text(title)),
                ],
              ),
              if (subtitle != null) ...[
                const SizedBox(height: AppSpacing.xs),
                DefaultTextStyle.merge(
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: AppConstants.secondaryText),
                  child: Text(subtitle!),
                ),
              ],
              Align(
                alignment: Alignment.centerRight,
                child: Switch(value: value, onChanged: onChanged),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

final class AdaptiveFilterOption<T extends Object> {
  const AdaptiveFilterOption(this.value, this.label);

  final T value;
  final String label;
}

final class AdaptiveFilterControl<T extends Object> extends StatelessWidget {
  const AdaptiveFilterControl({
    required this.value,
    required this.options,
    required this.onChanged,
    this.label = 'Show',
    this.accent = AppConstants.cyan,
    super.key,
  }) : assert(options.length > 1, 'A filter needs at least two options');

  final T value;
  final List<AdaptiveFilterOption<T>> options;
  final Color accent;
  final ValueChanged<T> onChanged;
  final String label;

  @override
  Widget build(BuildContext context) {
    if (options.length > 3 || MediaQuery.textScalerOf(context).scale(1) > 1.8) {
      return AdaptiveDropdownField<T>(
        label: label,
        initialValue: value,
        items: [
          for (final option in options)
            DropdownMenuItem(value: option.value, child: Text(option.label)),
        ],
        onChanged: (selected) {
          if (selected != null) onChanged(selected);
        },
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: SegmentedButton<T>(
            style: SegmentedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              selectedBackgroundColor: accent.withValues(alpha: 0.12),
              selectedForegroundColor: accent,
            ),
            showSelectedIcon: false,
            segments: [
              for (final option in options)
                ButtonSegment(
                  value: option.value,
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: AppSizes.control,
                    ),
                    child: Center(widthFactor: 1, child: Text(option.label)),
                  ),
                ),
            ],
            selected: {value},
            onSelectionChanged: (selected) => onChanged(selected.first),
          ),
        ),
      ),
    );
  }
}

final class _SpeedCell extends StatelessWidget {
  const _SpeedCell({
    required this.value,
    required this.selected,
    required this.onTap,
  });

  final int value;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: '${speedLabel(value)} playback speed',
      excludeSemantics: true,
      onTap: onTap,
      child: Material(
        color: selected
            ? AppConstants.cyan.withValues(alpha: 0.18)
            : AppConstants.elevated,
        shape: CutCornerBorder(
          cut: AppCuts.small,
          side: BorderSide(
            color: selected
                ? AppConstants.cyan
                : AppConstants.hairline.withValues(alpha: 0.7),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: AppSizes.control,
            child: Center(
              child: Text(
                speedLabel(value),
                maxLines: 1,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: selected
                      ? AppConstants.cyan
                      : AppConstants.secondaryText,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

final class SectionHeader extends StatelessWidget {
  const SectionHeader(
    this.title, {
    this.action,
    this.onAction,
    this.actionIcon,
    this.actionSemanticLabel,
    this.accent = AppConstants.cyan,
    this.compact = false,
    this.horizontalPadding = AppSpacing.lg,
    super.key,
  }) : assert(
         (action == null) == (onAction == null),
         'action and onAction must either both be set or both be null',
       );

  final String title;
  final String? action;
  final VoidCallback? onAction;
  final IconData? actionIcon;
  final String? actionSemanticLabel;
  final Color accent;
  final bool compact;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    final stackAction =
        action != null && MediaQuery.textScalerOf(context).scale(1) > 1.8;
    final titleWidget = Text(
      title,
      style: compact
          ? Theme.of(context).textTheme.titleLarge?.copyWith(fontSize: 16)
          : Theme.of(context).textTheme.titleLarge,
    );
    final actionWidget = action == null
        ? null
        : Semantics(
            container: true,
            label: actionSemanticLabel ?? '$action $title',
            button: true,
            onTap: onAction,
            excludeSemantics: true,
            child: actionIcon == null
                ? TextButton(onPressed: onAction, child: Text(action!))
                : TextButton.icon(
                    onPressed: onAction,
                    icon: Icon(actionIcon),
                    label: Text(action!),
                  ),
          );
    return Semantics(
      header: true,
      child: Padding(
        padding: compact
            ? EdgeInsets.fromLTRB(
                horizontalPadding,
                AppSpacing.md,
                AppSpacing.sm,
                AppSpacing.xs,
              )
            : EdgeInsets.fromLTRB(
                horizontalPadding,
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.sm,
              ),
        child: stackAction
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      _SectionSignal(accent),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(child: titleWidget),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Align(alignment: Alignment.centerRight, child: actionWidget),
                ],
              )
            : Row(
                children: [
                  _SectionSignal(accent),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(child: titleWidget),
                  if (actionWidget != null) ...[
                    const SizedBox(width: AppSpacing.sm),
                    actionWidget,
                  ],
                ],
              ),
      ),
    );
  }
}

final class _SectionSignal extends StatelessWidget {
  const _SectionSignal(this.accent);

  final Color accent;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Column(
      children: [
        Container(width: 3, height: 13, color: accent),
        const SizedBox(height: AppSpacing.xs),
        Container(
          width: 3,
          height: 5,
          color: accent == AppConstants.magenta
              ? AppConstants.cyan
              : AppConstants.magenta,
        ),
      ],
    ),
  );
}

// Keep the measured rows as well as the offset. Recreating a lazy list
// from its pixel offset alone can shift variable-height rows after a tab swap.
final class LibraryTabView extends StatelessWidget {
  const LibraryTabView({required this.children, this.controller, super.key});

  final List<Widget> children;
  final TabController? controller;

  @override
  Widget build(BuildContext context) => TabBarView(
    controller: controller,
    children: children.map(_LibraryTab.new).toList(),
  );
}

final class _LibraryTab extends StatefulWidget {
  const _LibraryTab(this.child);
  final Widget child;

  @override
  State<_LibraryTab> createState() => _LibraryTabState();
}

final class _LibraryTabState extends State<_LibraryTab>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

final class AdaptiveTabBar extends StatelessWidget
    implements PreferredSizeWidget {
  const AdaptiveTabBar({
    required this.tabs,
    this.controller,
    this.accent = AppConstants.cyan,
    super.key,
  });

  final Color accent;

  final List<Widget> tabs;
  final TabController? controller;

  @override
  Size get preferredSize => const Size.fromHeight(kTextTabBarHeight);

  @override
  Widget build(BuildContext context) {
    final scrollable = MediaQuery.textScalerOf(context).scale(1) > 1.5;
    return TabBar(
      controller: controller,
      isScrollable: scrollable,
      tabAlignment: scrollable ? TabAlignment.start : TabAlignment.fill,
      textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 2),
      labelColor: accent,
      indicatorColor: accent,
      indicatorSize: TabBarIndicatorSize.tab,
      indicatorWeight: 3,
      indicatorPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      overlayColor: WidgetStatePropertyAll(accent.withValues(alpha: 0.06)),
      tabs: tabs,
    );
  }
}

final class AppCard extends StatelessWidget {
  const AppCard({
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.lg),
    this.onTap,
    this.accent,
    super.key,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    return SignalPanel(
      onTap: onTap,
      padding: padding,
      accent: accent,
      child: child,
    );
  }
}

final class LibraryShortcut extends StatelessWidget {
  const LibraryShortcut({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color = AppConstants.cyan,
    this.badge,
    this.badgeNoun = 'item',
    super.key,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color color;
  final int? badge;
  final String badgeNoun;

  @override
  Widget build(BuildContext context) {
    final visibleBadge = switch (badge) {
      final count? when count > 0 => count,
      _ => null,
    };
    return Semantics(
      button: true,
      label: visibleBadge == null
          ? label
          : '$label, ${formatCount(visibleBadge, badgeNoun)}',
      excludeSemantics: true,
      onTap: onTap,
      child: SignalPanel(
        onTap: onTap,
        padding: const EdgeInsets.all(AppSpacing.md),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Row(
            children: [
              Icon(icon, color: color, size: AppSizes.icon),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (visibleBadge != null) ...[
                const SizedBox(width: AppSpacing.sm),
                Text(
                  visibleBadge.toString(),
                  style: Theme.of(context).textTheme.labelMedium
                      ?.copyWith(color: color),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

final class Artwork extends ConsumerWidget {
  const Artwork({
    this.url,
    this.headers = const {},
    this.size = AppSizes.artwork,
    this.aspectRatio = 1,
    this.radius = 8,
    this.icon = Icons.graphic_eq_rounded,
    this.fallback,
    super.key,
  }) : assert(aspectRatio > 0);

  final String? url;
  final Map<String, String> headers;
  final double size;
  final double aspectRatio;
  final double radius;
  final IconData icon;
  final Widget? fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final remoteImages = ref.watch(remoteImagesProvider).value ?? false;
    final normalizedUrl = url?.trim();
    final imageFile = remoteImages && normalizedUrl?.isNotEmpty == true
        ? ref.watch(
            safeImageFileProvider((url: normalizedUrl!, headers: headers)),
          )
        : null;
    final localPath = imageFile?.value;
    final failed =
        normalizedUrl?.isNotEmpty != true ||
        imageFile?.hasError == true ||
        (imageFile?.hasValue == true && localPath == null);
    final height = size / aspectRatio;
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final pixelWidth = (size * pixelRatio).round();
    final pixelHeight = (height * pixelRatio).round();
    final decodeSize = pixelWidth > pixelHeight ? pixelWidth : pixelHeight;
    return ExcludeSemantics(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox(
          width: size,
          height: height,
          child: localPath == null
              ? (remoteImages && failed ? fallback : null) ?? _placeholder()
              : Image(
                  key: ValueKey(localPath),
                  image: ResizeImage(
                    FileImage(File(localPath)),
                    width: decodeSize,
                    height: decodeSize,
                    policy: ResizeImagePolicy.fit,
                  ),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => fallback ?? _placeholder(),
                ),
        ),
      ),
    );
  }

  Widget _placeholder() {
    return ColoredBox(
      color: AppConstants.elevated,
      child: Icon(
        icon,
        color: AppConstants.cyan,
        size: (size / aspectRatio.clamp(1, double.infinity)) * 0.4,
      ),
    );
  }
}

final class EpisodeArtwork extends ConsumerWidget {
  const EpisodeArtwork({
    required this.episode,
    this.size = AppSizes.artwork,
    this.radius = 8,
    super.key,
  });

  final Episode episode;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(feedSnapshotProvider(episode.feedId));
    if (feed == null) {
      return Artwork(url: null, size: size, radius: radius);
    }
    return _SourceArtwork(
      feed: feed,
      urls: [episode.imageUrl, feed.imageUrl],
      size: size,
      radius: radius,
    );
  }
}

final class EpisodeArtworkById extends ConsumerWidget {
  const EpisodeArtworkById({
    required this.episodeId,
    this.fallbackUrl,
    this.size = AppSizes.artwork,
    this.radius = 8,
    super.key,
  });

  final String episodeId;
  final String? fallbackUrl;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref
        .watch(episodeProvider(episodeId))
        .when(
          data: (episode) => episode == null
              ? Artwork(url: fallbackUrl, size: size, radius: radius)
              : EpisodeArtwork(episode: episode, size: size, radius: radius),
          loading: () => Artwork(url: null, size: size, radius: radius),
          error: (_, _) => Artwork(url: null, size: size, radius: radius),
        );
  }
}

final class ArticleArtwork extends ConsumerWidget {
  const ArticleArtwork({
    required this.article,
    this.size = AppSizes.artwork,
    this.aspectRatio = 1,
    this.radius = 8,
    super.key,
  }) : assert(aspectRatio > 0);

  final Article article;
  final double size;
  final double aspectRatio;
  final double radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final remoteImages = ref.watch(remoteImagesProvider).value ?? false;
    final articleUrl = article.imageUrl?.trim();
    final hasArticleUrl = articleUrl?.isNotEmpty == true;
    final feed = ref.watch(feedSnapshotProvider(article.feedId));
    if (feed == null) {
      return Artwork(
        size: size,
        aspectRatio: aspectRatio,
        radius: radius,
        icon: Icons.article_outlined,
      );
    }
    final preview = remoteImages && !hasArticleUrl
        ? ref
              .watch(
                articlePreviewImageProvider((
                  id: article.id,
                  url: article.canonicalUrl,
                  credentialRef: feed.credentialRef,
                )),
              )
              .value
        : null;
    return _SourceArtwork(
      feed: feed,
      urls: [hasArticleUrl ? articleUrl : preview, feed.imageUrl],
      size: size,
      aspectRatio: aspectRatio,
      radius: radius,
      icon: Icons.article_outlined,
    );
  }
}

final class FeedArtwork extends StatelessWidget {
  const FeedArtwork({
    required this.feed,
    this.size = AppSizes.artwork,
    this.radius = 8,
    super.key,
  });

  final Feed feed;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final icon = feed.protocol == FeedProtocol.nostr.index
        ? Icons.person_outline_rounded
        : feed.kind == FeedKind.podcast.index
        ? Icons.graphic_eq_rounded
        : youtubeFeedKind(Uri.tryParse(feed.feedUrl)) != null
        ? Icons.ondemand_video_rounded
        : Icons.article_outlined;
    return _SourceArtwork(
      feed: feed,
      urls: [feed.imageUrl],
      size: size,
      radius: radius,
      icon: icon,
      fallback: feed.kind == FeedKind.reader.index
          ? _RecentFeedArtwork(
              feed: feed,
              size: size,
              radius: radius,
              icon: icon,
            )
          : null,
    );
  }
}

final class _RecentFeedArtwork extends ConsumerWidget {
  const _RecentFeedArtwork({
    required this.feed,
    required this.size,
    required this.radius,
    required this.icon,
  });

  final Feed feed;
  final double size;
  final double radius;
  final IconData icon;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _SourceArtwork(
    feed: feed,
    urls: [ref.watch(recentFeedImageProvider(feed.id)).value],
    size: size,
    radius: radius,
    icon: icon,
  );
}

/// Share fallback ordering and same-origin credentials across artwork views.
final class _SourceArtwork extends ConsumerWidget {
  const _SourceArtwork({
    required this.feed,
    required this.urls,
    required this.size,
    required this.radius,
    this.aspectRatio = 1,
    this.icon = Icons.graphic_eq_rounded,
    this.fallback,
  });

  final Feed feed;
  final List<String?> urls;
  final double size;
  final double radius;
  final double aspectRatio;
  final IconData icon;
  final Widget? fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final candidates = urls
        .whereType<String>()
        .map((url) => url.trim())
        .where((url) => url.isNotEmpty)
        .toSet()
        .toList(growable: false);
    Widget placeholder() => Artwork(
      size: size,
      radius: radius,
      aspectRatio: aspectRatio,
      icon: icon,
      fallback: fallback,
    );
    if (candidates.isEmpty) return placeholder();
    final access = feed.isPrivate
        ? ref.watch(privateFeedSecretProvider(feed.id))
        : null;
    final secret = access?.isLoading == true ? null : access?.asData?.value;
    if (feed.isPrivate && secret == null) {
      return Artwork(
        size: size,
        radius: radius,
        aspectRatio: aspectRatio,
        icon: icon,
      );
    }
    Widget imageAt(int index) {
      final url = candidates[index];
      final uri = Uri.tryParse(url);
      return Artwork(
        url: url,
        headers: secret != null && uri != null && sameOrigin(uri, secret.url)
            ? secret.headers
            : const {},
        size: size,
        radius: radius,
        aspectRatio: aspectRatio,
        icon: icon,
        fallback: index + 1 < candidates.length ? imageAt(index + 1) : fallback,
      );
    }

    return imageAt(0);
  }
}

final class EmptyState extends StatelessWidget {
  const EmptyState({
    required this.icon,
    required this.title,
    required this.message,
    this.action,
    this.onAction,
    this.compact = false,
    this.accent = AppConstants.cyan,
    super.key,
  }) : assert(
         (action == null) == (onAction == null),
         'action and onAction must either both be set or both be null',
       );

  final IconData icon;
  final String title;
  final String message;
  final String? action;
  final VoidCallback? onAction;
  final bool compact;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final content = Padding(
          padding: EdgeInsets.symmetric(
            horizontal: AppSpacing.xxl,
            vertical: compact ? AppSpacing.lg : AppSpacing.xxl,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ExcludeSemantics(
                  child: Icon(
                    icon,
                    size: compact ? AppSpacing.xxl : AppSizes.control,
                    color: accent,
                  ),
                ),
                SizedBox(height: compact ? AppSpacing.sm : AppSpacing.lg),
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppConstants.secondaryText),
                ),
                if (action != null) ...[
                  const SizedBox(height: AppSpacing.lg),
                  FilledButton(
                    onPressed: onAction,
                    style: FilledButton.styleFrom(backgroundColor: accent),
                    child: Text(action!),
                  ),
                ],
              ],
            ),
          ),
        );
        if (!constraints.hasBoundedHeight) {
          return Center(child: content);
        }
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(child: content),
          ),
        );
      },
    );
  }
}

final class LoadingView extends StatelessWidget {
  const LoadingView({this.label = 'Loading', super.key});

  static const sliver = SliverToBoxAdapter(
    child: SizedBox(height: AppSizes.loadingHeight, child: LoadingView()),
  );

  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    liveRegion: true,
    child: ExcludeSemantics(
      child: Center(
        child: SizedBox(
          width: 72,
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: const CutCornerBorder(cut: 3)),
            child: const LinearProgressIndicator(minHeight: 4),
          ),
        ),
      ),
    ),
  );
}

final class ErrorView extends StatelessWidget {
  const ErrorView(
    this.message, {
    this.title = 'Couldn’t load',
    this.onRetry,
    super.key,
  });

  final String message;
  final String title;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => EmptyState(
    icon: Icons.warning_amber_rounded,
    accent: AppConstants.danger,
    title: title,
    message: message,
    action: onRetry == null ? null : 'Try again',
    onAction: onRetry,
  );
}

final class InlineLoadingView extends StatelessWidget {
  const InlineLoadingView({
    this.label = 'Loading',
    this.padding = const EdgeInsets.symmetric(vertical: AppSpacing.lg),
    super.key,
  });

  final String label;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    liveRegion: true,
    child: ExcludeSemantics(
      child: Padding(
        padding: padding,
        child: const LinearProgressIndicator(minHeight: 2),
      ),
    ),
  );
}

final class InlineErrorView extends StatelessWidget {
  const InlineErrorView(
    this.message, {
    required this.title,
    this.onRetry,
    super.key,
  });

  final String title;
  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: AppSpacing.xs),
                  child: Icon(
                    Icons.warning_amber_rounded,
                    color: AppConstants.danger,
                  ),
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        message,
                        style: const TextStyle(
                          color: AppConstants.secondaryText,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (onRetry != null)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: onRetry,
                  child: const Text('Try again'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final class AppBackdrop extends StatelessWidget {
  const AppBackdrop({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF0A1017), AppConstants.background],
          stops: [0, 0.34],
        ),
      ),
      child: CustomPaint(
        painter: const SignalBackdropPainter(),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth > 840
                ? 840.0
                : constraints.maxWidth;
            return Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: width,
                height: constraints.maxHeight,
                child: child,
              ),
            );
          },
        ),
      ),
    );
  }
}
