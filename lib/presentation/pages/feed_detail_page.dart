import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/content_filters.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/feed_category.dart';
import '../../core/youtube_support.dart';
import '../../data/database/app_database.dart';
import '../../domain/feed_models.dart';
import '../subscription_actions.dart';
import '../widgets/common.dart';
import '../widgets/content_tiles.dart';
import '../widgets/content_list_controls.dart';
import '../widgets/design_system.dart';
import '../widgets/feed_category_field.dart';
import '../widgets/feed_credentials.dart';
import '../widgets/stable_sliver_list.dart';

/// Detail surface shared by podcast and non-podcast feeds.
final class FeedDetailPage extends ConsumerStatefulWidget {
  const FeedDetailPage({required String this.feedId, super.key})
    : podcast = null;

  const FeedDetailPage.catalog({this.podcast, super.key}) : feedId = null;

  final String? feedId;
  final PodcastSearchResult? podcast;

  @override
  ConsumerState<FeedDetailPage> createState() => _FeedDetailPageState();
}

class _FeedDetailPageState extends ConsumerState<FeedDetailPage> {
  late String? _feedId = widget.feedId;
  late PodcastSearchResult? _podcast = widget.podcast;
  Future<PodcastPreview>? _catalogPreview;
  PodcastPreview? _catalogPreviewSnapshot;
  Feed? _transitionFeed;
  bool _subscribing = false;
  bool _unsubscribing = false;
  bool _refreshing = false;
  late final _list = ContentListController(() => setState(() {}));
  ContentSort _sort = ContentSort.newest;
  EpisodeFeedFilter _episodeFilter = EpisodeFeedFilter.all;
  ArticleFeedFilter _articleFilter = ArticleFeedFilter.all;

  @override
  void initState() {
    super.initState();
    _catalogPreview = _loadCatalogPreview();
  }

  @override
  void dispose() {
    _list.dispose();
    super.dispose();
  }

  Future<PodcastPreview>? _loadCatalogPreview() {
    final podcast = _podcast;
    if (_feedId != null || podcast == null) return null;
    return ref
        .read(feedRepositoryProvider)
        .loadPodcastPreview(podcast.feedUrl.toString())
        .then((preview) {
          _catalogPreviewSnapshot = preview;
          return preview;
        });
  }

  @override
  Widget build(BuildContext context) {
    final feedId = _feedId;
    if (feedId == null) {
      return _catalogPodcast(context, subscribedFeed: _transitionFeed);
    }
    final feed = ref.watch(feedProvider(feedId));
    if (feed.isLoading && _transitionFeed != null && _catalogPreview != null) {
      return _catalogPodcast(context, subscribedFeed: _transitionFeed);
    }
    final kind = feed.value == null
        ? null
        : FeedKind.values[feed.value!.kind.clamp(
            0,
            FeedKind.values.length - 1,
          )];
    final youtubeKind = youtubeFeedKind(
      Uri.tryParse(feed.value?.feedUrl ?? ''),
    );
    final canShowEpisodes = kind == FeedKind.podcast;
    final canShowArticles = kind == FeedKind.reader;
    episodePage(int limit) => filteredEpisodesForFeedProvider((
      feedId: feedId,
      limit: limit,
      sort: _sort,
      filter: _episodeFilter,
      query: _list.query,
    ));
    articlePage(int limit) => filteredArticlesProvider((
      feedId: feedId,
      category: null,
      limit: limit,
      sort: _sort,
      filter: _articleFilter,
      query: _list.query,
    ));
    final (episodes, loadingEpisodes) = canShowEpisodes
        ? watchContentPage(ref, _list.limit, episodePage)
        : (const AsyncData(<Episode>[]), false);
    final (articles, loadingArticles) = canShowArticles
        ? watchContentPage(ref, _list.limit, articlePage)
        : (const AsyncData(<Article>[]), false);
    final episodeTotal = canShowEpisodes
        ? ref
                  .watch(
                    filteredEpisodeCountForFeedProvider((
                      feedId: feedId,
                      filter: _episodeFilter,
                      query: _list.query,
                    )),
                  )
                  .value ??
              0
        : 0;
    final articleTotal = canShowArticles
        ? ref
                  .watch(
                    filteredArticleCountProvider((
                      feedId: feedId,
                      category: null,
                      filter: _articleFilter,
                      query: _list.query,
                    )),
                  )
                  .value ??
              0
        : 0;
    return Scaffold(
      appBar: AppBar(
        title: PageTitle(switch (kind) {
          FeedKind.podcast => 'Podcast',
          FeedKind.reader => 'Feed',
          null => 'Subscription',
        }),
        actions: [
          if (feed.value case final value? when value.subscribed) ...[
            if (canShowArticles)
              IconButton(
                tooltip: 'Mark this feed read',
                icon: const Icon(Icons.done_all_rounded),
                onPressed: _unsubscribing ? null : () => _markRead(value),
              ),
            IconButton(
              tooltip: canShowEpisodes ? 'Podcast settings' : 'Feed settings',
              icon: const Icon(Icons.tune_rounded),
              onPressed: _unsubscribing ? null : () => _openFeedSettings(value),
            ),
          ],
        ],
      ),
      body: AppBackdrop(
        child: feed.when(
          data: (value) {
            if (value == null) {
              return const EmptyState(
                icon: Icons.rss_feed_rounded,
                title: 'Subscription unavailable',
                message: 'This subscription is no longer on this device.',
              );
            }
            final itemLabel = value.protocol == FeedProtocol.nostr.index
                ? 'Posts'
                : youtubeKind == null
                ? 'Articles'
                : 'Videos';
            return RefreshIndicator(
              onRefresh: value.subscribed ? () => _refresh(value) : () async {},
              notificationPredicate: (_) => value.subscribed,
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
                  SliverToBoxAdapter(
                    child: _FeedHero(
                      feed: value,
                      refreshing: _refreshing,
                      onRefresh: value.subscribed
                          ? () => _refresh(value)
                          : null,
                      subscriptionControl: value.subscribed
                          ? null
                          : _SubscribeButton(
                              busy: _subscribing,
                              onPressed: () => _resubscribe(value),
                              accent: canShowEpisodes
                                  ? AppConstants.cyan
                                  : AppConstants.magenta,
                            ),
                      onCategoryTap:
                          value.subscribed && canShowArticles && !_unsubscribing
                          ? () => _openFeedSettings(value)
                          : null,
                    ),
                  ),
                  if (canShowEpisodes) ...[
                    const SliverToBoxAdapter(child: SectionHeader('Episodes')),
                    SliverToBoxAdapter(child: _episodeControls()),
                    episodes.when(
                      data: (items) => items.isEmpty
                          ? SliverToBoxAdapter(
                              child: _filteredEmptyState(
                                noun: 'episodes',
                                allEmptyMessage: value.subscribed
                                    ? 'Pull down to refresh this podcast.'
                                    : 'Subscribe to check for new episodes.',
                              ),
                            )
                          : StableSliverList(
                              key: ValueKey((
                                feedId,
                                _episodeFilter,
                                _sort,
                                _list.query,
                              )),
                              items: items,
                              itemId: (item) => item.id,
                              itemBuilder: (_, item) =>
                                  EpisodeTile(item, showSource: false),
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
                          onRetry: () =>
                              ref.invalidate(episodePage(_list.limit)),
                        ),
                      ),
                    ),
                  ],
                  if (canShowArticles) ...[
                    SliverToBoxAdapter(child: SectionHeader(itemLabel)),
                    SliverToBoxAdapter(child: _articleControls()),
                    articles.when(
                      data: (items) => items.isEmpty
                          ? SliverToBoxAdapter(
                              child: _filteredEmptyState(
                                noun: itemLabel.toLowerCase(),
                                allEmptyMessage: value.subscribed
                                    ? 'Pull down to refresh this feed.'
                                    : 'Subscribe to check for new items.',
                              ),
                            )
                          : StableSliverList(
                              key: ValueKey((
                                feedId,
                                _articleFilter,
                                _sort,
                                _list.query,
                              )),
                              items: items,
                              itemId: (item) => item.id,
                              itemBuilder: (_, item) =>
                                  ArticleTile(item, showSource: false),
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
                          onRetry: () =>
                              ref.invalidate(articlePage(_list.limit)),
                        ),
                      ),
                    ),
                  ],
                  if ((canShowEpisodes &&
                          episodes.hasValue &&
                          episodes.requireValue.length < episodeTotal) ||
                      (canShowArticles &&
                          articles.hasValue &&
                          articles.requireValue.length < articleTotal))
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.lg,
                          AppSpacing.md,
                          AppSpacing.lg,
                          0,
                        ),
                        child: OutlinedButton.icon(
                          onPressed: loadingEpisodes || loadingArticles
                              ? null
                              : () => setState(_list.loadMore),
                          icon: const Icon(Icons.expand_more_rounded),
                          label: Text(
                            canShowEpisodes
                                ? 'Load more episodes'
                                : 'Load more feed items',
                          ),
                        ),
                      ),
                    ),
                  const SliverPadding(
                    padding: EdgeInsets.only(bottom: AppSpacing.xl),
                  ),
                ],
              ),
            );
          },
          loading: () => const LoadingView(),
          error: (error, _) => ErrorView(
            friendlyError(error),
            onRetry: () => ref.invalidate(feedProvider(feedId)),
          ),
        ),
      ),
    );
  }

  Widget _episodeControls() {
    return ContentListControls<EpisodeFeedFilter>(
      searchController: _list.search,
      searchHint: 'Search episodes…',
      onSearchChanged: _list.scheduleSearch,
      filter: _episodeFilter,
      filterOptions: const [
        AdaptiveFilterOption(EpisodeFeedFilter.all, 'All'),
        AdaptiveFilterOption(EpisodeFeedFilter.unplayed, 'Unplayed'),
        AdaptiveFilterOption(EpisodeFeedFilter.inProgress, 'In progress'),
        AdaptiveFilterOption(EpisodeFeedFilter.saved, 'Saved'),
        AdaptiveFilterOption(EpisodeFeedFilter.downloaded, 'Downloaded'),
      ],
      onFilterChanged: (value) => setState(() {
        _episodeFilter = value;
        _list.resetPage();
      }),
      sort: _sort,
      onSortChanged: _setSort,
    );
  }

  Widget _articleControls() {
    return ContentListControls<ArticleFeedFilter>(
      searchController: _list.search,
      searchHint: 'Search this feed…',
      onSearchChanged: _list.scheduleSearch,
      filter: _articleFilter,
      filterOptions: const [
        AdaptiveFilterOption(ArticleFeedFilter.all, 'All'),
        AdaptiveFilterOption(ArticleFeedFilter.unread, 'Unread'),
        AdaptiveFilterOption(ArticleFeedFilter.saved, 'Saved'),
      ],
      onFilterChanged: (value) => setState(() {
        _articleFilter = value;
        _list.resetPage();
      }),
      sort: _sort,
      onSortChanged: _setSort,
      accent: AppConstants.magenta,
    );
  }

  Widget _filteredEmptyState({
    required String noun,
    required String allEmptyMessage,
  }) {
    final filtered =
        _list.query.isNotEmpty ||
        _episodeFilter != EpisodeFeedFilter.all ||
        _articleFilter != ArticleFeedFilter.all;
    return EmptyState(
      icon: Icons.filter_alt_off_outlined,
      title: filtered ? 'No matching $noun' : 'No $noun yet',
      message: filtered ? 'Try another search or filter.' : allEmptyMessage,
      compact: true,
    );
  }

  void _setSort(ContentSort value) {
    if (value == _sort) return;
    setState(() {
      _sort = value;
      _list.resetPage();
    });
  }

  Future<void> _markRead(Feed feed) async {
    final confirmed = await confirmAction(
      context,
      title: 'Mark this feed read?',
      message:
          'All unread items from ${feed.title} will be marked as read. You can still find them in All.',
      confirmLabel: 'Mark read',
    );
    if (!confirmed || !mounted) return;
    try {
      await ref
          .read(feedRepositoryProvider)
          .markAllArticlesRead(feedId: feed.id);
      if (mounted) showMessageSnackBar(context, '${feed.title} marked read');
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    }
  }

  Future<void> _openFeedSettings(Feed feed) async {
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      builder: (_) => FeedSettingsSheet(feed: feed),
    );
    if (confirmed != true || !mounted || _unsubscribing) return;
    setState(() => _unsubscribing = true);
    try {
      final kind =
          FeedKind.values[feed.kind.clamp(0, FeedKind.values.length - 1)];
      // A private feed cannot become a public catalog preview: its credentials
      // and playable media may no longer exist after removal.
      final canPreview = kind == FeedKind.podcast && !feed.isPrivate;
      final episodes = canPreview
          ? await ref
                .read(databaseProvider)
                .episodesForFeed(feed.id, limit: _list.limit)
          : const <Episode>[];
      final address = canPreview ? Uri.tryParse(feed.feedUrl) : null;
      final podcast = address != null
          ? PodcastSearchResult(
              name: feed.title,
              author: feed.author ?? '',
              feedUrl: address,
              artworkUrl: feed.imageUrl == null
                  ? null
                  : Uri.tryParse(feed.imageUrl!),
              genre: null,
              episodeCount: null,
              explicit: false,
            )
          : null;
      final retainedPreview = podcast == null
          ? null
          : (
              feedUrl: podcast.feedUrl,
              feed: _storedPodcastPreview(feed, episodes),
            );
      await removeSubscription(ref, feed);
      if (!mounted) return;
      final retained = await ref.read(databaseProvider).feedById(feed.id);
      if (!mounted) return;
      showMessageSnackBar(context, 'Unsubscribed from ${feed.title}');
      if (retained != null) {
        return;
      }
      if (podcast != null) {
        setState(() {
          _podcast = podcast;
          _catalogPreviewSnapshot = retainedPreview;
          _catalogPreview = Future.value(retainedPreview!);
          _feedId = null;
          _transitionFeed = null;
          _unsubscribing = false;
        });
      } else if (context.canPop()) {
        context.pop();
      } else {
        context.go('/');
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _feedId = feed.id;
          _transitionFeed = null;
        });
        showErrorSnackBar(context, error);
      }
    } finally {
      if (mounted) setState(() => _unsubscribing = false);
    }
  }

  Future<void> _resubscribe(Feed feed) async {
    if (_subscribing) return;
    setState(() => _subscribing = true);
    try {
      await ref.read(feedRepositoryProvider).resubscribe(feed);
      if (mounted) showMessageSnackBar(context, 'Subscribed to ${feed.title}');
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _subscribing = false);
    }
  }

  Widget _catalogPodcast(BuildContext context, {Feed? subscribedFeed}) {
    final podcast = _podcast;
    if (podcast == null) {
      return Scaffold(
        appBar: AppBar(title: const PageTitle('Podcast')),
        body: const AppBackdrop(
          child: EmptyState(
            icon: Icons.podcasts_rounded,
            title: 'Podcast unavailable',
            message: 'Return to search and choose this podcast again.',
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const PageTitle('Podcast')),
      body: AppBackdrop(
        child: FutureBuilder<PodcastPreview>(
          future: _catalogPreview,
          initialData: _catalogPreviewSnapshot,
          builder: (context, snapshot) {
            final preview = snapshot.data;
            final details = preview?.feed;
            final episodes = details?.episodes ?? const <ParsedEpisode>[];
            final visibleCount = episodes.length < _list.limit
                ? episodes.length
                : _list.limit;
            final loading =
                snapshot.connectionState != ConnectionState.done &&
                details == null;
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: _FeedHero(
                    feed: _previewFeed(podcast, details),
                    refreshing: false,
                    subscriptionControl: subscribedFeed == null
                        ? _SubscribeButton(
                            busy: _subscribing,
                            onPressed: _subscribe,
                          )
                        : null,
                  ),
                ),
                const SliverToBoxAdapter(child: SectionHeader('Episodes')),
                if (loading)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: AppSpacing.lg),
                      child: InlineLoadingView(
                        label: 'Loading podcast details',
                      ),
                    ),
                  )
                else if (snapshot.hasError)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.lg,
                      ),
                      child: InlineErrorView(
                        friendlyError(snapshot.error!),
                        title: 'Couldn’t load podcast details',
                        onRetry: _retryCatalogPreview,
                      ),
                    ),
                  )
                else if (episodes.isEmpty)
                  const SliverToBoxAdapter(
                    child: SizedBox(
                      height: AppSizes.loadingHeight,
                      child: EmptyState(
                        icon: Icons.podcasts_rounded,
                        title: 'No episodes yet',
                        message: 'This podcast has not published any episodes.',
                        compact: true,
                      ),
                    ),
                  )
                else
                  SliverList.builder(
                    itemCount: visibleCount,
                    itemBuilder: (_, index) => PodcastPreviewEpisodeTile(
                      episode: episodes[index],
                      fallbackArtworkUrl:
                          details?.imageUrl ?? podcast.artworkUrl,
                      onPlay: () => _playPreviewEpisode(
                        podcast,
                        preview!,
                        episodes[index],
                      ),
                    ),
                  ),
                if (visibleCount < episodes.length)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.lg,
                        AppSpacing.md,
                        AppSpacing.lg,
                        0,
                      ),
                      child: OutlinedButton.icon(
                        onPressed: () => setState(_list.loadMore),
                        icon: const Icon(Icons.expand_more_rounded),
                        label: const Text('Load older episodes'),
                      ),
                    ),
                  ),
                const SliverPadding(
                  padding: EdgeInsets.only(bottom: AppSpacing.xl),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _playPreviewEpisode(
    PodcastSearchResult podcast,
    PodcastPreview preview,
    ParsedEpisode parsedEpisode,
  ) async {
    try {
      final audio = ref.read(audioHandlerProvider);
      final repository = ref.read(feedRepositoryProvider);
      await audio.playPreviewEpisode(() async {
        final episode = await repository.cachePodcastPreviewEpisode(
          podcast: podcast,
          preview: preview,
          episode: parsedEpisode,
        );
        return episode.id;
      });
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    }
  }

  void _retryCatalogPreview() {
    setState(() {
      _list.resetPage();
      _catalogPreviewSnapshot = null;
      _catalogPreview = _loadCatalogPreview();
    });
  }

  Future<void> _subscribe() async {
    final podcast = _podcast;
    if (_subscribing || podcast == null) return;
    setState(() => _subscribing = true);
    try {
      final feed = await ref
          .read(feedRepositoryProvider)
          .subscribe(
            podcast.feedUrl.toString(),
            expectedKind: FeedKind.podcast,
          );
      if (!mounted) return;
      setState(() {
        _feedId = feed.id;
        _transitionFeed = feed;
        _subscribing = false;
      });
      showMessageSnackBar(context, 'Subscribed to ${feed.title}');
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _subscribing = false);
    }
  }

  Future<void> _refresh(Feed feed) async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      final result = await ref.read(syncCoordinatorProvider).refreshFeed(feed);
      if (result.failedFeeds > 0 && mounted) {
        showMessageSnackBar(
          context,
          'Couldn’t refresh this feed. Check the error below.',
        );
      }
    } on Object catch (error) {
      if (mounted) showErrorSnackBar(context, error);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }
}

final class _FeedHero extends StatelessWidget {
  const _FeedHero({
    required this.feed,
    required this.refreshing,
    this.onRefresh,
    this.subscriptionControl,
    this.onCategoryTap,
  });

  final Feed feed;
  final bool refreshing;
  final VoidCallback? onRefresh;
  final Widget? subscriptionControl;
  final VoidCallback? onCategoryTap;

  @override
  Widget build(BuildContext context) {
    final stackIdentity = MediaQuery.textScalerOf(context).scale(1) > 1.8;
    final kind =
        FeedKind.values[feed.kind.clamp(0, FeedKind.values.length - 1)];
    final accent = kind == FeedKind.podcast
        ? AppConstants.cyan
        : AppConstants.magenta;
    return LayoutBuilder(
      builder: (context, constraints) => Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.md,
          AppSpacing.lg,
          0,
        ),
        child: SignalPanel(
          accent: accent,
          color: AppConstants.surface.withValues(alpha: 0.88),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (stackIdentity) ...[
                FeedArtwork(
                  feed: feed,
                  size: AppSizes.feedArtwork,
                  radius: AppCuts.small,
                ),
                if (subscriptionControl != null) ...[
                  const SizedBox(height: AppSpacing.md),
                  subscriptionControl!,
                ],
                const SizedBox(height: AppSpacing.md),
                _FeedIdentity(feed: feed),
                const SizedBox(height: AppSpacing.md),
                _FeedDescription(feed: feed),
              ] else if (constraints.maxWidth < 460) ...[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FeedArtwork(
                      feed: feed,
                      size: AppSizes.feedArtwork,
                      radius: AppCuts.small,
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(child: _FeedIdentity(feed: feed)),
                  ],
                ),
                const SizedBox(height: AppSpacing.md),
                _FeedDescription(feed: feed),
              ] else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FeedArtwork(
                      feed: feed,
                      size: AppSizes.wideFeedArtwork,
                      radius: AppCuts.small,
                    ),
                    const SizedBox(width: AppSpacing.lg),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _FeedIdentity(feed: feed),
                          const SizedBox(height: AppSpacing.md),
                          _FeedDescription(feed: feed),
                        ],
                      ),
                    ),
                  ],
                ),
              if (!stackIdentity && subscriptionControl != null) ...[
                const SizedBox(height: AppSpacing.sm),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: subscriptionControl,
                ),
              ],
              if (onCategoryTap != null) ...[
                const SizedBox(height: AppSpacing.sm),
                _FeedCategoryChip(
                  category: feed.category,
                  onPressed: onCategoryTap!,
                ),
              ],
              if (refreshing) ...[
                const SizedBox(height: AppSpacing.md),
                const InlineLoadingView(label: 'Refreshing feed'),
              ] else if (feed.subscribed && feed.refreshError != null) ...[
                const SizedBox(height: AppSpacing.md),
                InlineErrorView(
                  feed.refreshError!,
                  title: 'Couldn’t refresh feed',
                  onRetry: onRefresh,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

final class _FeedCategoryChip extends StatelessWidget {
  const _FeedCategoryChip({required this.category, required this.onPressed});

  final String? category;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final label = normalizeFeedCategory(category) ?? 'Uncategorized';
    return Tooltip(
      message: 'Change category',
      child: Semantics(
        label: 'Category: $label. Change category',
        button: true,
        excludeSemantics: true,
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 2,
          child: ActionChip(
            avatar: const Icon(Icons.folder_outlined, size: AppSizes.smallIcon),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            onPressed: onPressed,
            backgroundColor: AppConstants.magenta.withValues(alpha: 0.08),
            side: BorderSide(
              color: AppConstants.magenta.withValues(alpha: 0.35),
            ),
            shape: const CutCornerBorder(cut: AppCuts.small),
          ),
        ),
      ),
    );
  }
}

Feed _previewFeed(PodcastSearchResult podcast, ParsedFeed? details) {
  final timestamp = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  final parsedTitle = details?.title.trim();
  final parsedAuthor = details?.author?.trim();
  return Feed(
    id: 'catalog-preview',
    title: parsedTitle?.isNotEmpty == true ? parsedTitle! : podcast.name,
    description: details?.description?.trim().isNotEmpty == true
        ? details!.description!.trim()
        : podcast.genre,
    feedUrl: podcast.feedUrl.toString(),
    imageUrl: (details?.imageUrl ?? podcast.artworkUrl)?.toString(),
    author: parsedAuthor?.isNotEmpty == true ? parsedAuthor : podcast.author,
    kind: FeedKind.podcast.index,
    protocol: FeedProtocol.syndication.index,
    subscribed: false,
    isPrivate: false,
    autoDownload: false,
    autoDownloadLimit: 3,
    notifications: false,
    introSkipMs: 0,
    outroSkipMs: 0,
    autoQueue: false,
    createdAt: timestamp,
    updatedAt: timestamp,
  );
}

ParsedFeed _storedPodcastPreview(Feed feed, List<Episode> episodes) {
  return ParsedFeed(
    title: feed.title,
    description: feed.description,
    siteUrl: null,
    imageUrl: feed.imageUrl == null ? null : Uri.tryParse(feed.imageUrl!),
    author: feed.author,
    kind: FeedKind.podcast,
    episodes: [
      for (final episode in episodes)
        ParsedEpisode(
          guid: episode.guid,
          title: episode.title,
          description: episode.description,
          enclosureUrl: Uri.parse(episode.enclosureUrl),
          webpageUrl: episode.webpageUrl == null
              ? null
              : Uri.tryParse(episode.webpageUrl!),
          mimeType: episode.mimeType,
          imageUrl: episode.imageUrl == null
              ? null
              : Uri.tryParse(episode.imageUrl!),
          publishedAt: episode.publishedAt,
          duration: episode.durationMs == null
              ? null
              : Duration(milliseconds: episode.durationMs!),
          fileSize: episode.fileSize,
          explicit: episode.explicit,
          chaptersUrl: episode.chaptersUrl == null
              ? null
              : Uri.tryParse(episode.chaptersUrl!),
          transcripts: const [],
        ),
    ],
    articles: const [],
  );
}

final class _FeedIdentity extends StatelessWidget {
  const _FeedIdentity({required this.feed});

  final Feed feed;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 2.4,
            child: Text(
              feed.title,
              style: Theme.of(context).textTheme.headlineMedium,
            ),
          ),
        ),
        if (feed.author?.isNotEmpty == true &&
            feed.author!.trim().toLowerCase() !=
                feed.title.trim().toLowerCase()) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            feed.author!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: feed.kind == FeedKind.reader.index
                  ? AppConstants.magenta
                  : AppConstants.cyan,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }
}

final class _SubscribeButton extends StatelessWidget {
  const _SubscribeButton({
    required this.busy,
    required this.onPressed,
    this.accent = AppConstants.cyan,
  });

  final bool busy;
  final VoidCallback onPressed;
  final Color accent;

  @override
  Widget build(BuildContext context) => FilledButton.icon(
    style: FilledButton.styleFrom(backgroundColor: accent),
    onPressed: busy ? null : onPressed,
    icon: const Icon(Icons.add_rounded),
    label: Text(busy ? 'Subscribing…' : 'Subscribe'),
  );
}

final class _FeedDescription extends StatelessWidget {
  const _FeedDescription({required this.feed});

  final Feed feed;

  @override
  Widget build(BuildContext context) {
    final youtubeKind = youtubeFeedKind(Uri.tryParse(feed.feedUrl));
    return Text(
      feed.description?.trim().isNotEmpty == true
          ? feed.description!
          : feed.protocol == FeedProtocol.nostr.index
          ? 'Nostr profile'
          : switch ((
              FeedKind.values[feed.kind.clamp(0, FeedKind.values.length - 1)],
              youtubeKind,
            )) {
              (FeedKind.reader, YouTubeFeedKind.channel) => 'YouTube channel',
              (FeedKind.reader, YouTubeFeedKind.playlist) => 'YouTube playlist',
              (FeedKind.reader, null) => 'RSS feed',
              (FeedKind.podcast, _) => 'Podcast',
            },
      maxLines: 5,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: AppConstants.secondaryText, height: 1.5),
    );
  }
}

final class FeedSettingsSheet extends ConsumerStatefulWidget {
  const FeedSettingsSheet({required this.feed, super.key});

  final Feed feed;

  @override
  ConsumerState<FeedSettingsSheet> createState() => _FeedSettingsSheetState();
}

enum _FeedSettingsOperation { notifications, save, privateAccess }

class _FeedSettingsSheetState extends ConsumerState<FeedSettingsSheet> {
  late bool _autoDownload = widget.feed.autoDownload;
  late bool _notifications = widget.feed.notifications;
  late bool _autoQueue = widget.feed.autoQueue;
  late int _limit = widget.feed.autoDownloadLimit;
  late final _address = TextEditingController(text: widget.feed.feedUrl);
  String? _saveError;
  bool _protectAddress = false;
  bool get _editingAddress =>
      !widget.feed.isPrivate &&
      widget.feed.protocol == FeedProtocol.syndication.index &&
      _address.text.trim() != widget.feed.feedUrl;
  late final TextEditingController _intro = TextEditingController(
    text: '${widget.feed.introSkipMs ~/ 1000}',
  );
  late final TextEditingController _outro = TextEditingController(
    text: '${widget.feed.outroSkipMs ~/ 1000}',
  );
  late final TextEditingController _category = TextEditingController(
    text: widget.feed.category ?? '',
  );
  final FocusNode _categoryFocus = FocusNode();
  _FeedSettingsOperation? _operation;

  bool get _busy => _operation != null;

  FeedKind get _kind =>
      FeedKind.values[widget.feed.kind.clamp(0, FeedKind.values.length - 1)];

  bool get _isReader => _kind == FeedKind.reader;

  bool get _isYouTube =>
      youtubeFeedKind(Uri.tryParse(widget.feed.feedUrl)) != null;

  @override
  void dispose() {
    _address.dispose();
    _intro.dispose();
    _outro.dispose();
    _category.dispose();
    _categoryFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final categoryOptions = _isReader
        ? feedCategoryOptions(
            (ref.watch(readerFeedsProvider).value ?? const <Feed>[]).map(
              (feed) => feed.category,
            ),
          )
        : const <String>[];
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.lg,
          AppSpacing.lg + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(switch (_kind) {
                FeedKind.reader => 'Feed settings',
                FeedKind.podcast => 'Podcast settings',
              }, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: AppSpacing.md),
              if (widget.feed.protocol == FeedProtocol.nostr.index)
                TextField(
                  controller: _address,
                  readOnly: true,
                  maxLines: 3,
                  minLines: 1,
                  decoration: const InputDecoration(labelText: 'Nostr profile'),
                )
              else if (widget.feed.isPrivate)
                OutlinedButton.icon(
                  onPressed: _busy ? null : _updatePrivateAccess,
                  icon: const Icon(Icons.key_rounded),
                  label: Text(
                    _operation == _FeedSettingsOperation.privateAccess
                        ? 'Updating access…'
                        : 'Update private access',
                  ),
                )
              else
                TextField(
                  controller: _address,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  minLines: 1,
                  maxLines: 3,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(labelText: 'Feed URL'),
                  onChanged: (_) => setState(() => _saveError = null),
                ),
              if (_editingAddress)
                AdaptiveSwitchTile(
                  title: 'Private feed',
                  subtitle:
                      'Turn on if the URL includes a personal access code.',
                  value: _protectAddress,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _protectAddress = value),
                ),
              if (_isReader) ...[
                const SizedBox(height: AppSpacing.md),
                FeedCategoryField(
                  controller: _category,
                  focusNode: _categoryFocus,
                  options: categoryOptions,
                  enabled: !_busy,
                  initialCategory: widget.feed.category,
                ),
                const SizedBox(height: AppSpacing.xs),
              ],
              if (!_isReader) ...[
                AdaptiveSwitchTile(
                  value: _autoDownload,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _autoDownload = value),
                  title: 'Automatically download new episodes',
                  subtitle: 'Downloads over Wi-Fi only.',
                ),
                if (_autoDownload)
                  AdaptiveDropdownField<int>(
                    initialValue: _limit,
                    label: 'Maximum new episodes per refresh',
                    items: [1, 2, 3, 5, 10]
                        .map(
                          (value) => DropdownMenuItem(
                            value: value,
                            child: Text(formatCount(value, 'episode')),
                          ),
                        )
                        .toList(),
                    onChanged: _busy
                        ? null
                        : (value) => setState(() => _limit = value ?? 3),
                  ),
                AdaptiveSwitchTile(
                  value: _autoQueue,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _autoQueue = value),
                  title: 'Add new episodes to Up next',
                ),
              ],
              AdaptiveSwitchTile(
                value: _notifications,
                onChanged: _busy ? null : _setNotifications,
                secondary: _operation == _FeedSettingsOperation.notifications
                    ? const SizedBox.square(
                        dimension: AppSizes.progressIndicator,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : null,
                title: switch (_kind) {
                  FeedKind.reader when _isYouTube => 'New video notifications',
                  FeedKind.reader
                      when widget.feed.protocol == FeedProtocol.nostr.index =>
                    'New post notifications',
                  FeedKind.reader => 'New feed item notifications',
                  FeedKind.podcast => 'New episode notifications',
                },
                subtitle: 'Alerts arrive when your device refreshes this feed.',
              ),
              if (!_isReader) ...[
                const SizedBox(height: AppSpacing.sm),
                Column(
                  children: [
                    TextField(
                      enabled: !_busy,
                      controller: _intro,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        labelText: 'Skip intro (seconds)',
                        helperText: '0–600',
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    TextField(
                      enabled: !_busy,
                      controller: _outro,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        labelText: 'Skip outro (seconds)',
                        helperText: '0–600',
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: AppSpacing.lg),
              if (_saveError case final message?) ...[
                InlineErrorView(message, title: 'Couldn’t save settings'),
                const SizedBox(height: AppSpacing.sm),
              ],
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: _isReader
                      ? AppConstants.magenta
                      : AppConstants.cyan,
                ),
                onPressed: _busy ? null : _save,
                child: Text(
                  _operation == _FeedSettingsOperation.save
                      ? 'Saving…'
                      : 'Save settings',
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: AppConstants.danger,
                ),
                onPressed: _busy
                    ? null
                    : () async {
                        final confirmed = await confirmUnsubscribe(
                          context,
                          widget.feed,
                        );
                        if (confirmed && context.mounted) {
                          Navigator.pop(context, true);
                        }
                      },
                icon: const Icon(Icons.remove_circle_outline_rounded),
                label: const Text('Unsubscribe'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (_busy) return;
    final intro = int.tryParse(_intro.text.trim().isEmpty ? '0' : _intro.text);
    final outro = int.tryParse(_outro.text.trim().isEmpty ? '0' : _outro.text);
    if (intro == null ||
        outro == null ||
        intro < 0 ||
        outro < 0 ||
        intro > 600 ||
        outro > 600) {
      setState(() {
        _saveError = 'Skip times must be between 0 and 600 seconds.';
      });
      return;
    }
    final category = _isReader ? normalizeFeedCategory(_category.text) : null;
    final categoryChanged = _isReader && widget.feed.category != category;
    final address = _address.text.trim();
    final change = _editingAddress;
    setState(() {
      _saveError = null;
      _operation = _FeedSettingsOperation.save;
    });
    try {
      await ref
          .read(feedRepositoryProvider)
          .updateFeedSettings(
            widget.feed.id,
            addressChange: change
                ? (
                    from: widget.feed.feedUrl,
                    to: address,
                    forcePrivate: _protectAddress,
                  )
                : null,
            autoDownload: _autoDownload,
            autoDownloadLimit: _limit,
            notifications: _notifications,
            introSkipMs: intro * 1000,
            outroSkipMs: outro * 1000,
            autoQueue: _autoQueue,
            category: category,
          );
      if (!mounted) return;
      setState(() => _operation = null);
      if (change) {
        showMessageSnackBar(context, 'Feed URL updated');
      } else if (categoryChanged) {
        showMessageSnackBar(
          context,
          'Moved ${widget.feed.title} to ${category ?? 'Uncategorized'}',
        );
      }
      Navigator.pop(context);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _saveError = friendlyError(error));
    } finally {
      _finishOperation(_FeedSettingsOperation.save);
    }
  }

  Future<void> _setNotifications(bool value) async {
    if (_busy) return;
    if (!value) {
      setState(() => _notifications = false);
      return;
    }
    setState(() => _operation = _FeedSettingsOperation.notifications);
    try {
      final enabled = await ref
          .read(notificationServiceProvider)
          .requestPermission();
      if (!mounted) return;
      setState(() => _notifications = enabled);
      if (!enabled) {
        showMessageSnackBar(context, 'Notifications remain disabled');
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _notifications = false);
      showErrorSnackBar(context, error);
    } finally {
      _finishOperation(_FeedSettingsOperation.notifications);
    }
  }

  Future<void> _updatePrivateAccess() async {
    if (_busy) return;
    setState(() => _operation = _FeedSettingsOperation.privateAccess);
    try {
      final secret = await ref.read(
        privateFeedSecretProvider(widget.feed.id).future,
      );
      if (!mounted) return;
      final replacement = await showDialog<_PrivateAccessInput>(
        context: context,
        builder: (_) =>
            _PrivateAccessDialog(initialUrl: secret?.url.toString() ?? ''),
      );
      if (replacement == null || !mounted) return;
      await ref
          .read(feedRepositoryProvider)
          .updatePrivateAccess(
            widget.feed.id,
            replacement.url,
            username: replacement.username,
            password: replacement.password,
            bearerToken: replacement.bearer,
          );
      ref.invalidate(privateFeedSecretProvider(widget.feed.id));
      if (!mounted) return;
      showMessageSnackBar(context, 'Private access updated');
    } on Object catch (error) {
      if (!mounted) return;
      showErrorSnackBar(context, error);
    } finally {
      _finishOperation(_FeedSettingsOperation.privateAccess);
    }
  }

  void _finishOperation(_FeedSettingsOperation operation) {
    if (mounted && _operation == operation) {
      setState(() => _operation = null);
    }
  }
}

typedef _PrivateAccessInput = ({
  String url,
  String username,
  String password,
  String bearer,
});

final class _PrivateAccessDialog extends StatefulWidget {
  const _PrivateAccessDialog({required this.initialUrl});

  final String initialUrl;

  @override
  State<_PrivateAccessDialog> createState() => _PrivateAccessDialogState();
}

class _PrivateAccessDialogState extends State<_PrivateAccessDialog> {
  late final TextEditingController _url = TextEditingController(
    text: widget.initialUrl,
  );
  final _credentials = FeedCredentials();
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    _credentials.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Update private access'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: AppSizes.dialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _url,
                keyboardType: TextInputType.url,
                enableSuggestions: false,
                minLines: 1,
                maxLines: 3,
                textInputAction: TextInputAction.done,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Private feed URL',
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              const Text(
                'If your access code is in the URL, leave the fields below blank. Otherwise, enter your username and password or a bearer token.',
                style: TextStyle(
                  color: AppConstants.secondaryText,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              FeedCredentialFields(credentials: _credentials),
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.md),
                InlineErrorView(
                  _error!,
                  title: 'Couldn’t update private access',
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Verify and update'),
        ),
      ],
    );
  }

  void _submit() {
    final rawUrl = _url.text.trim();
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      setState(() => _error = 'Enter a valid HTTP or HTTPS feed URL.');
      return;
    }
    if (_credentials.error case final error?) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, (
      url: rawUrl,
      username: _credentials.username.text.trim(),
      password: _credentials.password.text,
      bearer: _credentials.bearer.text.trim(),
    ));
  }
}
