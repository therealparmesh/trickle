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

class _PodcastsPageState extends ConsumerState<PodcastsPage> {
  int _limit = contentPageSize;
  PodcastEpisodeFilter _filter = PodcastEpisodeFilter.all;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      initialIndex: widget.initialPodcasts ? 1 : 0,
      child: Scaffold(
        appBar: AppBar(
          title: const PageTitle('Podcasts'),
          bottom: const AdaptiveTabBar(
            tabs: [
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
          child: LibraryTabView(children: [_episodes(), _podcasts()]),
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
            loading: () => LoadingView.sliver,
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
        podcastEpisodesProvider((filter: _filter, limit: limit));
    final (episodes, loadingMore, hasMore) = watchContentPageWithMore(
      ref,
      _limit,
      provider,
    );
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
                    items: items,
                    itemId: (item) => item.id,
                    itemBuilder: (context, item) => EpisodeTile(item),
                  ),
            loading: () => LoadingView.sliver,
            error: (error, _) => SliverToBoxAdapter(
              child: ErrorView(
                friendlyError(error),
                onRetry: () => ref.invalidate(provider(_limit + 1)),
              ),
            ),
          ),
          if (hasMore)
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
