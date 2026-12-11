import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import '../../core/content_filters.dart';
import 'common.dart';

final class ContentListController {
  ContentListController(this._onChanged);

  static const _pageSize = 100;
  final VoidCallback _onChanged;
  final search = TextEditingController();
  Timer? _debounce;
  String _query = '';
  int _limit = _pageSize;

  String get query => _query;
  int get limit => _limit;

  void resetPage() => _limit = _pageSize;
  void loadMore() => _limit += _pageSize;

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
    final sortButton = PopupMenuButton<ContentSort>(
      tooltip: 'Sort items',
      initialValue: sort,
      onSelected: onSortChanged,
      itemBuilder: (_) => const [
        PopupMenuItem(value: ContentSort.newest, child: Text('Newest first')),
        PopupMenuItem(value: ContentSort.oldest, child: Text('Oldest first')),
      ],
      child: ExcludeSemantics(
        child: IgnorePointer(
          child: OutlinedButton.icon(
            onPressed: () {},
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
          SearchBar(
            controller: searchController,
            hintText: searchHint,
            leading: const Icon(Icons.search_rounded),
            trailing: [
              if (searchController.text.isNotEmpty)
                IconButton(
                  tooltip: 'Clear search',
                  onPressed: () {
                    searchController.clear();
                    onSearchChanged('');
                  },
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
            textCapitalization: TextCapitalization.none,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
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
