import 'package:material_ui/material_ui.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/content_filters.dart';
import '../../core/errors.dart';
import '../widgets/add_feed_dialog.dart';
import '../widgets/common.dart';
import '../widgets/content_list_controls.dart';
import '../widgets/content_tiles.dart';
import '../widgets/stable_sliver_list.dart';

final class PodcastsPage extends ConsumerStatefulWidget {
  const PodcastsPage({this.initialPodcasts = false, super.key});

  final bool initialPodcasts;

  @override
  ConsumerState<PodcastsPage> createState() => _PodcastsPageState();
}

class _PodcastsPageState extends ConsumerState<PodcastsPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  int _limit = contentPageSize;
  PodcastEpisodeFilter _filter = PodcastEpisodeFilter.all;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(
      length: 2,
      vsync: this,
      initialIndex: widget.initialPodcasts ? 1 : 0,
    );
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const PageTitle('Podcasts'),
        bottom: AdaptiveTabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: 'Episodes'),
            Tab(text: 'Podcasts'),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Add podcast URL',
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => const AddFeedDialog.podcast(),
            ),
            icon: const Icon(Icons.add_link_rounded),
          ),
          IconButton(
            tooltip: 'Add podcast',
            onPressed: () => context.push('/podcast-search'),
            icon: const Icon(Icons.add_rounded),
          ),
        ],
      ),
      body: AppBackdrop(
        child: LibraryTabView(
          controller: _tabs,
          children: [_episodes(), _podcasts()],
        ),
      ),
    );
  }

  Widget _podcasts() {
    final feeds = ref.watch(podcastFeedsProvider);
    return RefreshIndicator(
      onRefresh: () => refreshAllFeeds(context, ref),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          const SliverPadding(padding: EdgeInsets.only(top: AppSpacing.sm)),
          feeds.when(
            data: (items) => items.isEmpty
                ? SliverToBoxAdapter(
                    child: EmptyState(
                      icon: Icons.podcasts_rounded,
                      title: 'No podcasts',
                      message: 'Find a podcast or add its RSS URL.',
                      action: 'Add podcast',
                      onAction: () => context.push('/podcast-search'),
                    ),
                  )
                : StableSliverList(
                    items: items,
                    itemId: (item) => item.id,
                    itemBuilder: (context, item) => SubscriptionTile(item),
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
                onRetry: () => ref.invalidate(feedsProvider),
              ),
            ),
          ),
          const SliverPadding(padding: EdgeInsets.only(bottom: AppSpacing.xl)),
        ],
      ),
    );
  }

  Widget _episodes() {
    provider(int limit) =>
        podcastEpisodesProvider((filter: _filter, limit: limit + 1));
    final (episodes, loadingMore) = watchContentPage(ref, _limit, provider);
    final visibleLimit = loadingMore ? _limit - contentPageSize : _limit;
    return RefreshIndicator(
      onRefresh: () => refreshAllFeeds(context, ref),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.md,
                AppSpacing.lg,
                AppSpacing.md,
              ),
              child: AdaptiveFilterControl<PodcastEpisodeFilter>(
                value: _filter,
                options: const [
                  AdaptiveFilterOption(PodcastEpisodeFilter.newEpisodes, 'New'),
                  AdaptiveFilterOption(
                    PodcastEpisodeFilter.inProgress,
                    'In progress',
                  ),
                  AdaptiveFilterOption(PodcastEpisodeFilter.all, 'All'),
                ],
                onChanged: (value) => setState(() {
                  _filter = value;
                  _limit = contentPageSize;
                }),
              ),
            ),
          ),
          episodes.when(
            data: (items) => items.isEmpty
                ? SliverToBoxAdapter(
                    child: EmptyState(
                      icon: Icons.multitrack_audio_rounded,
                      title: switch (_filter) {
                        PodcastEpisodeFilter.newEpisodes => 'No new episodes',
                        PodcastEpisodeFilter.inProgress =>
                          'Nothing in progress',
                        PodcastEpisodeFilter.all => 'No episodes yet',
                      },
                      message: switch (_filter) {
                        PodcastEpisodeFilter.newEpisodes => 'You’re caught up.',
                        PodcastEpisodeFilter.inProgress =>
                          'Start an episode to continue it here.',
                        PodcastEpisodeFilter.all =>
                          'Add a podcast to start listening.',
                      },
                      action: _filter == PodcastEpisodeFilter.all
                          ? 'Add podcast'
                          : null,
                      onAction: _filter == PodcastEpisodeFilter.all
                          ? () => context.push('/podcast-search')
                          : null,
                    ),
                  )
                : StableSliverList(
                    key: ValueKey(_filter),
                    items: items.take(visibleLimit).toList(growable: false),
                    itemId: (item) => item.id,
                    itemBuilder: (context, item) => EpisodeTile(item),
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
                onRetry: () => ref.invalidate(provider(_limit)),
              ),
            ),
          ),
          if ((episodes.value?.length ?? 0) > visibleLimit)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: TextButton.icon(
                  onPressed: loadingMore
                      ? null
                      : () => setState(() => _limit += contentPageSize),
                  icon: const Icon(Icons.expand_more_rounded),
                  label: const Text('Load more'),
                ),
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: AppSpacing.xl)),
        ],
      ),
    );
  }
}
