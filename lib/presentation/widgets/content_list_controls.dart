import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import '../../core/content_filters.dart';
import 'common.dart';

const contentPageSize = 100;

/// Keep the current rows mounted until the larger query emits its first result.
/// Both queries use the same filters, so changing filters never shows old rows.
(AsyncValue<List<T>>, bool loadingMore) watchContentPage<T>(
  WidgetRef ref,
  int limit,
  StreamProvider<List<T>> Function(int) query,
) {
  final page = ref.watch(query(limit));
  if (!page.hasValue && page.isLoading && limit > contentPageSize) {
    final previous = ref.watch(query(limit - contentPageSize));
    if (previous.hasValue) return (previous, true);
  }
  return (page, false);
}

/// Lists without a visible total can check for another page with one extra row.
(AsyncValue<List<T>>, bool loadingMore, bool hasMore) watchContentPageWithMore<
  T
>(WidgetRef ref, int limit, StreamProvider<List<T>> Function(int) query) {
  final (page, loadingMore) = watchContentPage(ref, limit, (n) => query(n + 1));
  final visible = loadingMore ? limit - contentPageSize : limit;
  final hasMore = (page.value?.length ?? 0) > visible;
  return (
    hasMore ? page.whenData((rows) => rows.sublist(0, visible)) : page,
    loadingMore,
    hasMore,
  );
}

final class ContentListController {
  ContentListController(this._onChanged);

  final VoidCallback _onChanged;
  final search = TextEditingController();
  Timer? _debounce;
  String _query = '';
  int _limit = contentPageSize;

  String get query => _query;
  int get limit => _limit;

  void resetPage() => _limit = contentPageSize;
  void loadMore() => _limit += contentPageSize;

  void scheduleSearch(String value) {
    _debounce?.cancel();
    _onChanged();
    _debounce = Timer(AppConstants.localSearchDebounce, () {
      final normalized = value.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (normalized == _query) return;
      _query = normalized;
      resetPage();
      _onChanged();
    });
  }

  void dispose() {
    _debounce?.cancel();
    search.dispose();
  }
}

final class ContentListControls<T extends Object> extends StatelessWidget {
  const ContentListControls({
    required this.searchController,
    required this.searchHint,
    required this.onSearchChanged,
    required this.filter,
    required this.filterOptions,
    required this.onFilterChanged,
    required this.sort,
    required this.onSortChanged,
    this.accent = AppConstants.cyan,
    super.key,
  });

  final TextEditingController searchController;
  final String searchHint;
  final ValueChanged<String> onSearchChanged;
  final T filter;
  final List<AdaptiveFilterOption<T>> filterOptions;
  final ValueChanged<T> onFilterChanged;
  final ContentSort sort;
  final ValueChanged<ContentSort> onSortChanged;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final filters = AdaptiveFilterControl<T>(
      value: filter,
      accent: accent,
      options: filterOptions,
      onChanged: onFilterChanged,
    );
    final sortButton = MenuAnchor(
      consumeOutsideTap: true,
      menuChildren: [
        for (final order in ContentSort.values)
          MenuItemButton(
            onPressed: () => onSortChanged(order),
            trailingIcon: order == sort
                ? const Icon(Icons.check_rounded)
                : null,
            child: Text(
              order == ContentSort.newest ? 'Newest first' : 'Oldest first',
            ),
          ),
      ],
      builder: (context, controller, _) => Tooltip(
        message: 'Sort items',
        child: OutlinedButton.icon(
          onPressed: () =>
              controller.isOpen ? controller.close() : controller.open(),
          style: OutlinedButton.styleFrom(
            minimumSize: Size(
              AppSizes.control,
              filterOptions.length > 3 ? AppSizes.field : AppSizes.control,
            ),
            foregroundColor: accent,
            side: BorderSide(color: accent.withValues(alpha: 0.45)),
          ),
          icon: const Icon(Icons.swap_vert_rounded),
          label: Text(
            sort == ContentSort.newest ? 'Newest' : 'Oldest',
            maxLines: 1,
          ),
        ),
      ),
    );
    final largeText =
        MediaQuery.textScalerOf(context).scale(1) > 1.5 ||
        MediaQuery.sizeOf(context).width < 360;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        0,
        AppSpacing.lg,
        AppSpacing.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppSearchBar(
            controller: searchController,
            hintText: searchHint,
            onChanged: onSearchChanged,
          ),
          const SizedBox(height: AppSpacing.sm),
          if (largeText) ...[
            filters,
            const SizedBox(height: AppSpacing.sm),
            Align(alignment: Alignment.centerLeft, child: sortButton),
          ] else
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: filters),
                const SizedBox(width: AppSpacing.sm),
                sortButton,
              ],
            ),
        ],
      ),
    );
  }
}
