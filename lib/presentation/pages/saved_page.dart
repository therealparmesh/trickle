import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../widgets/common.dart';
import '../widgets/content_tiles.dart';
import '../widgets/stable_sliver_list.dart';

final class SavedPage extends ConsumerStatefulWidget {
  const SavedPage({this.initialTab = 0, super.key});

  final int initialTab;

  @override
  ConsumerState<SavedPage> createState() => _SavedPageState();
}

final class _SavedPageState extends ConsumerState<SavedPage> {
  static const _pageSize = 100;
  int _episodeLimit = _pageSize;
  int _articleLimit = _pageSize;

  @override
  Widget build(BuildContext context) {
    final episodes = ref.watch(starredEpisodesPageProvider(_episodeLimit));
    final articles = ref.watch(starredArticlesPageProvider(_articleLimit));
    final episodeTotal = ref.watch(starredEpisodeCountProvider).value ?? 0;
    final articleTotal = ref.watch(starredArticleCountProvider).value ?? 0;
    return DefaultTabController(
      length: 2,
      initialIndex: widget.initialTab.clamp(0, 1),
      child: Scaffold(
        appBar: AppBar(
          title: const PageTitle('Saved'),
          bottom: const AdaptiveTabBar(
            tabs: [
              Tab(text: 'Episodes'),
              Tab(text: 'Articles'),
            ],
          ),
        ),
        body: AppBackdrop(
          child: LibraryTabView(
            children: [
              episodes.when(
                data: (items) => _savedList(
                  items,
                  total: episodeTotal,
                  emptyTitle: 'No saved episodes',
                  emptyMessage: 'Save an episode to keep it here.',
                  itemId: (item) => item.id,
                  itemBuilder: (_, item) => EpisodeTile(item),
                  onLoadMore: () => setState(() => _episodeLimit += _pageSize),
                ),
                loading: () => const LoadingView(),
                error: (error, _) => ErrorView(
                  friendlyError(error),
                  onRetry: () => ref.invalidate(
                    starredEpisodesPageProvider(_episodeLimit),
                  ),
                ),
              ),
              articles.when(
                data: (items) => _savedList(
                  items,
                  total: articleTotal,
                  emptyTitle: 'No saved articles',
                  emptyMessage: 'Save an article to keep it here.',
                  itemId: (item) => item.id,
                  itemBuilder: (_, item) => ArticleTile(item),
                  onLoadMore: () => setState(() => _articleLimit += _pageSize),
                ),
                loading: () => const LoadingView(),
                error: (error, _) => ErrorView(
                  friendlyError(error),
                  onRetry: () => ref.invalidate(
                    starredArticlesPageProvider(_articleLimit),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _savedList<T>(
    List<T> items, {
    required int total,
    required String emptyTitle,
    required String emptyMessage,
    required String Function(T) itemId,
    required Widget Function(BuildContext, T) itemBuilder,
    required VoidCallback onLoadMore,
  }) {
    if (items.isEmpty) {
      return EmptyState(
        icon: Icons.bookmark_border_rounded,
        title: emptyTitle,
        message: emptyMessage,
      );
    }
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: AppInsets.list,
          sliver: StableSliverList(
            items: items,
            itemId: itemId,
            itemBuilder: itemBuilder,
          ),
        ),
        if (items.length < total)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                0,
                AppSpacing.lg,
                AppSpacing.xl,
              ),
              child: OutlinedButton.icon(
                onPressed: onLoadMore,
                icon: const Icon(Icons.expand_more_rounded),
                label: Text('Load more · ${total - items.length} remaining'),
              ),
            ),
          ),
      ],
    );
  }
}
