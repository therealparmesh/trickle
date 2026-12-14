import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/content_filters.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/feed_category.dart';
import '../../data/database/app_database.dart';
import '../widgets/common.dart';
import '../widgets/content_tiles.dart';
import '../widgets/content_list_controls.dart';
import '../widgets/feed_category_field.dart';
import '../widgets/add_feed_sheet.dart';
import '../widgets/stable_sliver_list.dart';

enum _ReaderFilter { unread, all, starred }

final class ReaderPage extends ConsumerStatefulWidget {
  const ReaderPage({
    this.initialFeeds = false,
    this.initialFilter = 'unread',
    super.key,
  });

  final bool initialFeeds;
  final String initialFilter;

  @override
  ConsumerState<ReaderPage> createState() => _ReaderPageState();
}

class _ReaderPageState extends ConsumerState<ReaderPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  late int _tabIndex;
  late _ReaderFilter _filter;
  bool _confirmingMarkRead = false;
  bool _markingAllRead = false;
  bool _organizingFeeds = false;
  late final _list = ContentListController(() => setState(() {}));
  String _category = '';
  ContentSort _sort = ContentSort.newest;

  @override
  void initState() {
    super.initState();
    _tabIndex = widget.initialFeeds ? 1 : 0;
    _tabs = TabController(length: 2, vsync: this, initialIndex: _tabIndex)
      ..addListener(_onTabChanged);
    _filter = switch (widget.initialFilter) {
      'all' => _ReaderFilter.all,
      'starred' => _ReaderFilter.starred,
      _ => _ReaderFilter.unread,
    };
  }

  @override
  void dispose() {
    _list.dispose();
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const PageTitle('Feeds'),
        bottom: AdaptiveTabBar(
          accent: AppConstants.magenta,
          controller: _tabs,
          tabs: const [
            Tab(text: 'Feed items'),
            Tab(text: 'Feeds'),
          ],
        ),
        actions: [
          if (_tabIndex == 1 &&
              ref.watch(readerFeedsProvider).value?.isNotEmpty == true)
            IconButton(
              tooltip: 'Organize feeds',
              onPressed: _organizingFeeds ? null : _organizeFeeds,
              icon: _organizingFeeds
                  ? const SizedBox.square(
                      dimension: AppSizes.progressIndicator,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.drive_file_move_outline),
            ),
          IconButton(
            tooltip: 'Add feed',
            onPressed: () => showAddFeedSheet(context),
            icon: const Icon(Icons.add_rounded),
          ),
        ],
      ),
      body: AppBackdrop(
        child: LibraryTabView(
          controller: _tabs,
          children: [_articles(), _feeds()],
        ),
      ),
    );
  }

  Widget _articles() {
    final readerFeeds = ref.watch(readerFeedsProvider).value ?? const <Feed>[];
    final unreadByFeed =
        ref.watch(unreadArticleCountsByFeedProvider).value ?? const {};
    final categories = feedCategoryOptions(
      readerFeeds.map((feed) => feed.category),
    );
    final unreadByCategory = _categoryUnreadCounts(readerFeeds, unreadByFeed);
    final allUnread = readerFeeds.fold<int>(
      0,
      (total, feed) => total + (unreadByFeed[feed.id] ?? 0),
    );
    final selectedCategory = categories
        .where((category) => matchesFeedCategory(category, _category))
        .firstOrNull;
    final selectedUnread = selectedCategory == null
        ? allUnread
        : unreadByCategory[_category] ?? 0;
    final filter = switch (_filter) {
      _ReaderFilter.unread => ArticleFeedFilter.unread,
      _ReaderFilter.all => ArticleFeedFilter.all,
      _ReaderFilter.starred => ArticleFeedFilter.saved,
    };
    page(int limit) => filteredArticlesProvider((
      feedId: null,
      category: selectedCategory,
      limit: limit,
      sort: _sort,
      filter: filter,
      query: _list.query,
    ));
    final (articles, loadingMore) = watchContentPage(ref, _list.limit, page);
    final total =
        ref
            .watch(
              filteredArticleCountProvider((
                feedId: null,
                category: selectedCategory,
                filter: filter,
                query: _list.query,
              )),
            )
            .value ??
        0;
    return RefreshIndicator(
      onRefresh: () => refreshAllFeeds(context, ref),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: AppSpacing.md),
                if (categories.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      0,
                      AppSpacing.lg,
                      AppSpacing.sm,
                    ),
                    child: AdaptiveDropdownField<String>(
                      label: 'Category',
                      initialValue: selectedCategory ?? '',
                      items: [
                        DropdownMenuItem(
                          value: '',
                          child: Text(_unreadLabel('All feeds', allUnread)),
                        ),
                        for (final category in categories)
                          DropdownMenuItem(
                            value: category,
                            child: Text(
                              _unreadLabel(
                                category,
                                unreadByCategory[feedCategoryIdentity(
                                      category,
                                    )] ??
                                    0,
                              ),
                            ),
                          ),
                      ],
                      onChanged: (value) => setState(() {
                        _category = feedCategoryIdentity(value) ?? '';
                        _list.resetPage();
                      }),
                    ),
                  ),
                ContentListControls<_ReaderFilter>(
                  searchController: _list.search,
                  searchHint: 'Search feed items…',
                  onSearchChanged: _list.scheduleSearch,
                  filter: _filter,
                  filterOptions: const [
                    AdaptiveFilterOption(_ReaderFilter.unread, 'Unread'),
                    AdaptiveFilterOption(_ReaderFilter.all, 'All'),
                    AdaptiveFilterOption(_ReaderFilter.starred, 'Saved'),
                  ],
                  onFilterChanged: (value) => setState(() {
                    _filter = value;
                    _list.resetPage();
                  }),
                  sort: _sort,
                  onSortChanged: (value) => setState(() {
                    _sort = value;
                    _list.resetPage();
                  }),
                  accent: AppConstants.magenta,
                ),
                if (_filter == _ReaderFilter.unread &&
                    _list.search.text.trim().isEmpty &&
                    _list.query.isEmpty &&
                    selectedUnread > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      0,
                      AppSpacing.lg,
                      AppSpacing.sm,
                    ),
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: _markingAllRead || _confirmingMarkRead
                            ? null
                            : () => _markAllRead(selectedCategory),
                        icon: _markingAllRead
                            ? const SizedBox.square(
                                dimension: AppSizes.progressIndicator,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.done_all_rounded),
                        label: Text(
                          _markingAllRead
                              ? 'Marking read…'
                              : selectedCategory == null
                              ? 'Mark all read'
                              : 'Mark category read',
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          articles.when(
            data: (items) => items.isEmpty
                ? SliverToBoxAdapter(
                    child: EmptyState(
                      icon: Icons.auto_stories_outlined,
                      accent: AppConstants.magenta,
                      title: _list.query.isNotEmpty
                          ? 'No matching feed items'
                          : switch (_filter) {
                              _ReaderFilter.unread => 'All caught up',
                              _ReaderFilter.all => 'No feed items yet',
                              _ReaderFilter.starred => 'No saved feed items',
                            },
                      message: _list.query.isNotEmpty
                          ? 'Try another search or filter.'
                          : selectedCategory == null
                          ? switch (_filter) {
                              _ReaderFilter.unread =>
                                'There are no unread feed items.',
                              _ReaderFilter.all =>
                                'Add a feed to see new items here.',
                              _ReaderFilter.starred =>
                                'Save a feed item to keep it here.',
                            }
                          : 'There are no matching items in $selectedCategory.',
                    ),
                  )
                : StableSliverList(
                    key: ValueKey((
                      _filter,
                      _sort,
                      _list.query,
                      selectedCategory,
                    )),
                    items: items,
                    itemId: (item) => item.id,
                    itemBuilder: (context, item) => ArticleTile(item),
                  ),
            loading: () => const SliverToBoxAdapter(
              child: SizedBox(
                height: AppSizes.loadingHeight,
                child: LoadingView(),
              ),
            ),
            error: (error, _) => SliverToBoxAdapter(
              child: ErrorView(
                friendlyError(error),
                onRetry: () => ref.invalidate(page(_list.limit)),
              ),
            ),
          ),
          if (articles.value case final items? when items.length < total)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  AppSpacing.sm,
                  AppSpacing.lg,
                  AppSpacing.xs,
                ),
                child: OutlinedButton.icon(
                  onPressed: loadingMore
                      ? null
                      : () => setState(_list.loadMore),
                  icon: const Icon(Icons.expand_more_rounded),
                  label: Text('Load more · ${total - items.length} remaining'),
                ),
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: AppSpacing.xl)),
        ],
      ),
    );
  }

  Widget _feeds() {
    final feeds = ref.watch(readerFeedsProvider);
    final unreadCounts =
        ref.watch(unreadArticleCountsByFeedProvider).value ?? const {};
    return RefreshIndicator(
      onRefresh: () => refreshAllFeeds(context, ref),
      child: feeds.when(
        data: (items) => items.isEmpty
            ? ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  EmptyState(
                    icon: Icons.rss_feed_rounded,
                    accent: AppConstants.magenta,
                    title: 'No feeds yet',
                    message: 'Add a website, RSS feed, YouTube channel, playlist, or Nostr profile.',
                    action: 'Add feed',
                    onAction: () => showAddFeedSheet(context),
                  ),
                ],
              )
            : _FeedList(items, unreadCounts: unreadCounts),
        loading: () => const LoadingView(),
        error: (error, _) => ErrorView(
          friendlyError(error),
          onRetry: () => ref.invalidate(feedsProvider),
        ),
      ),
    );
  }

  void _onTabChanged() {
    if (_tabs.index == _tabIndex) return;
    setState(() => _tabIndex = _tabs.index);
  }

  Future<void> _organizeFeeds() async {
    if (_organizingFeeds) return;
    final feeds = ref.read(readerFeedsProvider).value ?? const <Feed>[];
    if (feeds.isEmpty) return;
    final move = await showModalBottomSheet<_FeedCategoryMove>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      builder: (_) => _OrganizeFeedsSheet(feeds: feeds),
    );
    if (!mounted || move == null) return;
    setState(() => _organizingFeeds = true);
    try {
      final moved = await ref
          .read(feedRepositoryProvider)
          .updateFeedCategories(move.feedIds, move.category);
      if (!mounted) return;
      final destination = move.category ?? 'Uncategorized';
      showMessageSnackBar(
        context,
        moved == 0
            ? 'Selected feeds are already in $destination'
            : 'Moved ${formatCount(moved, 'feed')} to $destination',
      );
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _organizingFeeds = false);
    }
  }

  Future<void> _markAllRead(String? category) async {
    if (_markingAllRead || _confirmingMarkRead) return;
    setState(() => _confirmingMarkRead = true);
    final confirmed = await confirmAction(
      context,
      title: category == null
          ? 'Mark all feed items read?'
          : 'Mark category read?',
      message: category == null
          ? 'You can still find these items in All.'
          : 'All unread items in $category will be marked as read. You can still find them in All.',
      confirmLabel: category == null ? 'Mark all read' : 'Mark category read',
    );
    if (!mounted) return;
    setState(() {
      _confirmingMarkRead = false;
      _markingAllRead = confirmed;
    });
    if (!confirmed) return;
    try {
      await ref
          .read(feedRepositoryProvider)
          .markAllArticlesRead(category: category);
    } on Object catch (error) {
      if (!mounted) return;
      showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _markingAllRead = false);
    }
  }
}

final class _FeedList extends ConsumerStatefulWidget {
  const _FeedList(this.feeds, {required this.unreadCounts});

  final List<Feed> feeds;
  final Map<String, int> unreadCounts;

  @override
  ConsumerState<_FeedList> createState() => _FeedListState();
}

final class _FeedListState extends ConsumerState<_FeedList> {
  String? _renamingCategory;

  @override
  Widget build(BuildContext context) {
    final groups = _feedGroups(widget.feeds);
    final showHeaders = groups.any((group) => group.category != null);
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (!showHeaders)
          const SliverPadding(padding: EdgeInsets.only(top: AppSpacing.sm)),
        for (final group in groups) ...[
          if (showHeaders)
            SliverToBoxAdapter(
              child: SectionHeader(
                _categoryHeader(group),
                accent: AppConstants.magenta,
                compact: true,
                action: group.category != null && _renamingCategory == null
                    ? 'Rename'
                    : null,
                onAction: group.category != null && _renamingCategory == null
                    ? () => _rename(group.category!)
                    : null,
              ),
            ),
          StableSliverList(
            key: ValueKey(group.category),
            items: group.feeds,
            itemId: (item) => item.id,
            itemBuilder: (context, item) => SubscriptionTile(
              item,
              unreadCount: widget.unreadCounts[item.id] ?? 0,
            ),
          ),
        ],
        const SliverPadding(padding: EdgeInsets.only(bottom: AppSpacing.xl)),
      ],
    );
  }

  String _categoryHeader(_FeedGroup group) {
    final unread = group.feeds.fold<int>(
      0,
      (total, feed) => total + (widget.unreadCounts[feed.id] ?? 0),
    );
    final title = group.category ?? 'Uncategorized';
    return unread == 0 ? title : '$title · $unread unread';
  }

  Future<void> _rename(String currentName) async {
    if (_renamingCategory != null) return;
    final renamed = await showDialog<String>(
      context: context,
      builder: (_) => _RenameCategoryDialog(initialName: currentName),
    );
    if (!mounted || renamed == null || renamed == currentName) return;

    final currentIdentity = feedCategoryIdentity(currentName);
    final targetIdentity = feedCategoryIdentity(renamed);
    String? existingTarget;
    if (targetIdentity != currentIdentity) {
      for (final category in feedCategoryOptions(
        widget.feeds.map((feed) => feed.category),
      )) {
        if (feedCategoryIdentity(category) == targetIdentity) {
          existingTarget = category;
          break;
        }
      }
    }
    final sourceCount = widget.feeds
        .where((feed) => feedCategoryIdentity(feed.category) == currentIdentity)
        .length;
    final destination = existingTarget ?? renamed;
    if (existingTarget != null) {
      final confirmed = await confirmAction(
        context,
        title: 'Merge categories?',
        message:
            '$existingTarget already exists. Move '
            '${formatCount(sourceCount, 'feed')} from $currentName into it?',
        confirmLabel: 'Merge',
      );
      if (!mounted || !confirmed) return;
    }

    setState(() => _renamingCategory = feedCategoryIdentity(currentName));
    try {
      final changed = await ref
          .read(feedRepositoryProvider)
          .renameFeedCategory(currentName, destination);
      if (mounted && changed > 0) {
        showMessageSnackBar(
          context,
          existingTarget == null
              ? 'Renamed $currentName to $destination'
              : 'Merged ${formatCount(changed, 'feed')} into $destination',
        );
      }
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _renamingCategory = null);
    }
  }
}

final class _RenameCategoryDialog extends StatefulWidget {
  const _RenameCategoryDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameCategoryDialog> createState() => _RenameCategoryDialogState();
}

final class _RenameCategoryDialogState extends State<_RenameCategoryDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  bool get _canRename {
    final normalized = normalizeFeedCategory(_controller.text);
    return normalized != null && normalized != widget.initialName;
  }

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Rename category'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      maxLength: maxFeedCategoryLength,
      textCapitalization: TextCapitalization.words,
      decoration: const InputDecoration(
        labelText: 'Category name',
        helperText: 'Updates every feed in this category.',
      ),
      onSubmitted: _canRename ? _finish : null,
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _canRename ? () => _finish(_controller.text) : null,
        child: const Text('Rename'),
      ),
    ],
  );

  void _onChanged() => setState(() {});

  void _finish(String value) {
    final normalized = normalizeFeedCategory(value);
    if (normalized != null) Navigator.pop(context, normalized);
  }
}

final class _FeedGroup {
  const _FeedGroup(this.category, this.feeds);

  final String? category;
  final List<Feed> feeds;
}

List<_FeedGroup> _feedGroups(List<Feed> feeds) {
  final categorized = <String, _FeedGroup>{};
  final uncategorized = <Feed>[];
  for (final feed in feeds) {
    final category = normalizeFeedCategory(feed.category);
    final identity = feedCategoryIdentity(category);
    if (category == null || identity == null) {
      uncategorized.add(feed);
      continue;
    }
    categorized
        .putIfAbsent(identity, () => _FeedGroup(category, []))
        .feeds
        .add(feed);
  }
  final groups = categorized.values.toList(growable: true)
    ..sort(
      (left, right) =>
          left.category!.toLowerCase().compareTo(right.category!.toLowerCase()),
    );
  if (uncategorized.isNotEmpty) groups.add(_FeedGroup(null, uncategorized));
  return groups;
}

Map<String, int> _categoryUnreadCounts(
  List<Feed> feeds,
  Map<String, int> unreadByFeed,
) {
  final result = <String, int>{};
  for (final feed in feeds) {
    final identity = feedCategoryIdentity(feed.category);
    if (identity == null) continue;
    result.update(
      identity,
      (count) => count + (unreadByFeed[feed.id] ?? 0),
      ifAbsent: () => unreadByFeed[feed.id] ?? 0,
    );
  }
  return result;
}

String _unreadLabel(String label, int unread) =>
    unread == 0 ? label : '$label · $unread unread';

typedef _FeedCategoryMove = ({Set<String> feedIds, String? category});

final class _OrganizeFeedsSheet extends StatefulWidget {
  const _OrganizeFeedsSheet({required this.feeds});

  final List<Feed> feeds;

  @override
  State<_OrganizeFeedsSheet> createState() => _OrganizeFeedsSheetState();
}

final class _OrganizeFeedsSheetState extends State<_OrganizeFeedsSheet> {
  final Set<String> _selected = {};
  final TextEditingController _category = TextEditingController();
  final FocusNode _categoryFocus = FocusNode();

  @override
  void dispose() {
    _category.dispose();
    _categoryFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final options = feedCategoryOptions(
      widget.feeds.map((feed) => feed.category),
    );
    final allSelected = _selected.length == widget.feeds.length;
    return SafeArea(
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
        padding: EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.lg,
          AppSpacing.lg + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: FractionallySizedBox(
          heightFactor: 0.9,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final header = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.sm,
                    children: [
                      Text(
                        'Organize feeds',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      TextButton(
                        onPressed: () => setState(() {
                          if (allSelected) {
                            _selected.clear();
                          } else {
                            _selected.addAll(
                              widget.feeds.map((feed) => feed.id),
                            );
                          }
                        }),
                        child: Text(
                          allSelected ? 'Deselect all' : 'Select all',
                        ),
                      ),
                    ],
                  ),
                  Text(
                    '${_selected.length} selected',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: AppConstants.secondaryText),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
              );
              final rows = SliverList.builder(
                itemCount: widget.feeds.length,
                itemBuilder: (context, index) {
                  final feed = widget.feeds[index];
                  final selected = _selected.contains(feed.id);
                  return CheckboxListTile(
                    value: selected,
                    onChanged: (value) => setState(() {
                      if (value == true) {
                        _selected.add(feed.id);
                      } else {
                        _selected.remove(feed.id);
                      }
                    }),
                    controlAffinity: ListTileControlAffinity.leading,
                    activeColor: AppConstants.magenta,
                    title: Text(
                      feed.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      normalizeFeedCategory(feed.category) ?? 'Uncategorized',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  );
                },
              );
              final footer = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: AppSpacing.md),
                  FeedCategoryField(
                    controller: _category,
                    focusNode: _categoryFocus,
                    options: options,
                    helperText:
                        'Choose a category or clear it for Uncategorized.',
                  ),
                  const SizedBox(height: AppSpacing.md),
                  OverflowBar(
                    alignment: MainAxisAlignment.end,
                    spacing: AppSpacing.sm,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: _selected.isEmpty
                            ? null
                            : () => Navigator.pop(context, (
                                feedIds: Set.unmodifiable(_selected),
                                category: normalizeFeedCategory(_category.text),
                              )),
                        child: const Text('Move'),
                      ),
                    ],
                  ),
                ],
              );
              return Column(
                children: [
                  Expanded(
                    child: CustomScrollView(
                      slivers: [
                        SliverToBoxAdapter(child: header),
                        rows,
                      ],
                    ),
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight * 0.6,
                    ),
                    child: SingleChildScrollView(primary: false, child: footer),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
