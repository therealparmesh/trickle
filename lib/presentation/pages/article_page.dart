import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:markdown/markdown.dart' as markdown;
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/formatters.dart';
import '../../core/url_identity.dart';
import '../../core/youtube_support.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/article_cache.dart';
import '../../data/repositories/article_repository.dart';
import '../../data/security/private_feed_store.dart';
import '../../features/video/video_session.dart';
import '../links.dart';
import '../widgets/article_attachments.dart';
import '../widgets/article_content.dart';
import '../widgets/common.dart';
import '../widgets/design_system.dart';
import '../widgets/item_header_actions.dart';

final class _WebReaderContent {
  const _WebReaderContent({
    required this.url,
    required this.title,
    required this.byline,
    required this.siteName,
    required this.html,
  });

  final String url;
  final String title;
  final String byline;
  final String siteName;
  final String html;
}

final class ArticlePage extends ConsumerStatefulWidget {
  const ArticlePage({required this.articleId, super.key});

  final String articleId;

  @override
  ConsumerState<ArticlePage> createState() => _ArticlePageState();
}

class _ArticlePageState extends ConsumerState<ArticlePage> {
  static const _minReaderTextLength = 180;
  static const _readerGraceDuration = Duration(seconds: 4);
  static String? _readabilityScript;

  (String, int, String, String?)? _localSource;
  Future<ExtractedArticle>? _localContent;
  String? _presentedVideoArticleId;
  Future<void> _readStateWrite = Future<void>.value();
  (String?, String)? _revealedContentWarning;

  WebViewController? _controller;
  ArticleSource? _loadedWebTarget;
  int _navigationGeneration = 0;
  int? _readerGeneration;
  bool _viewingFeed = false;
  bool _readerPreferred = true;
  bool _readerUnavailable = false;
  bool _graceExpired = false;
  Timer? _readerGraceTimer;
  _WebReaderContent? _extracted;
  int _progress = 0;
  bool _pageLoaded = false;
  bool _canGoBack = false;
  bool _canGoForward = false;
  Uri? _currentUri;
  Uri? _initialDocument;
  String? _webError;

  @override
  void initState() {
    super.initState();
    _markCurrentItemRead();
  }

  @override
  void didUpdateWidget(covariant ArticlePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.articleId != widget.articleId) {
      _revealedContentWarning = null;
      _localSource = null;
      _localContent = null;
      _presentedVideoArticleId = null;
      _resetWebState();
      _markCurrentItemRead();
    }
  }

  @override
  void dispose() {
    _readerGraceTimer?.cancel();
    super.dispose();
  }

  void _resetWebState() {
    _readerGraceTimer?.cancel();
    _controller = null;
    _loadedWebTarget = null;
    _navigationGeneration++;
    _viewingFeed = false;
    _readerPreferred = true;
    _readerUnavailable = false;
    _graceExpired = false;
    _extracted = null;
    _progress = 0;
    _pageLoaded = false;
    _canGoBack = false;
    _canGoForward = false;
    _currentUri = null;
    _initialDocument = null;
    _webError = null;
  }

  @override
  Widget build(BuildContext context) {
    final article = ref.watch(articleProvider(widget.articleId));
    final value = article.asData?.value;
    final feedState = value == null
        ? null
        : ref.watch(feedProvider(value.feedId));
    final feed = feedState?.isLoading == true ? null : feedState?.asData?.value;
    final link = Uri.tryParse(value?.canonicalUrl ?? '');
    final sourceUri = link != null && link.userInfo.isEmpty ? link : null;
    final playbackUri = privacyYouTubePlaybackUri(sourceUri);
    final isNostr = sourceUri?.scheme == 'nostr';
    final isVideo =
        playbackUri != null || value?.mediaKind == ArticleMediaKind.video.index;
    final isWeb =
        value != null &&
        playbackUri == null &&
        sourceUri != null &&
        isWebUri(sourceUri);
    final access = feed != null && feed.isPrivate
        ? ref.watch(privateFeedSecretProvider(feed.id))
        : null;
    final secret = access?.isLoading == true ? null : access?.asData?.value;
    final canLoad =
        isWeb && feed != null && (!feed.isPrivate || secret != null);
    final mode = canLoad ? articleAccess(sourceUri, secret) : null;
    final source = canLoad ? articleSource(value, feed) : null;
    final signedInTarget =
        source != null && secret != null && mode == ArticleAccess.signedIn
        ? signedInArticleProvider((source, secret))
        : null;
    final signedIn = signedInTarget == null ? null : ref.watch(signedInTarget);
    final signedInCopy = signedIn?.asData?.value;
    final useWeb = canLoad && mode == ArticleAccess.web;
    final externalPdf = useWeb && _externalPdf(sourceUri);
    _syncWebTarget(useWeb ? source : null);
    final webArticle = useWeb && !externalPdf;
    final hasFeedText = value != null && _hasFeedText(value);
    final failedPage =
        _webError != null &&
        !_canGoBack &&
        (_initialDocument == null ||
            _currentUri?.removeFragment() == _initialDocument);
    final cached = failedPage && webArticle && source != null
        ? ref.watch(cachedArticleProvider(source))
        : null;
    final offlineHtml = cached?.asData?.value;
    final showFeed =
        hasFeedText && (_viewingFeed || (failedPage && offlineHtml == null));
    final browsing = webArticle && !showFeed && !failedPage;
    final pageTitle = playbackUri != null
        ? 'Video'
        : isNostr
        ? 'Post'
        : 'Article';

    return Scaffold(
      appBar: AppBar(
        title: PageTitle(pageTitle),
        actions: buildItemHeaderActions(
          context,
          accent: AppConstants.magenta,
          overflowTooltip: '$pageTitle actions',
          saved: value?.starred ?? false,
          onToggleSaved: value == null ? null : () => _setSaved(value),
          completed: value?.readAt != null,
          markCompleteLabel: isVideo ? 'Mark opened' : 'Mark read',
          markIncompleteLabel: isVideo ? 'Mark unopened' : 'Mark unread',
          onToggleCompleted: value == null ? null : () => _toggleRead(value),
          onShare: articleShareAction(
            ref,
            value,
            currentUri: browsing ? _currentUri : null,
          ),
          readerActive: _readerPreferred && !_readerUnavailable,
          readerAvailable: !_readerUnavailable,
          onToggleReader: browsing ? _toggleReaderMode : null,
          extraActions: [
            if ((webArticle || signedInCopy != null) &&
                hasFeedText &&
                !showFeed)
              (
                label: 'View feed content',
                onSelected: () async => setState(() => _viewingFeed = true),
              ),
            if (signedInCopy != null)
              (
                label: 'Open in browser',
                onSelected: () => _openExternal(sourceUri!),
              ),
          ],
        ),
      ),
      body: AppBackdrop(
        child: article.when(
          data: (value) {
            if (value == null) {
              return const EmptyState(
                icon: Icons.article_outlined,
                title: 'Article unavailable',
                message: 'This item is no longer on this device.',
              );
            }
            if (link != null && link.userInfo.isNotEmpty) {
              return _localArticleBody(
                value,
                feed,
                null,
                notice: const Text(
                  'This link contains sign-in details and can’t be opened.',
                ),
              );
            }
            if (!isWeb && playbackUri == null) {
              return _localArticleBody(value, feed, secret);
            }
            if (feedState?.isLoading == true || access?.isLoading == true) {
              return const LoadingView();
            }
            if (feedState?.hasError == true) {
              return ErrorView(
                friendlyError(feedState!.error!),
                onRetry: () => ref.invalidate(feedProvider(value.feedId)),
              );
            }
            if (feed == null) {
              return const ErrorView('This feed is no longer available.');
            }
            if (feed.isPrivate && secret == null) {
              return _localArticleBody(
                value,
                feed,
                null,
                notice: _accessNotice(value, access!.hasError),
              );
            }
            if (playbackUri != null) {
              _presentVideo(value, sourceUri!, playbackUri);
              return _videoDetails(value, feed, sourceUri, playbackUri);
            }
            if (!useWeb) {
              if (signedIn?.isLoading == true) return const LoadingView();
              if (signedInCopy != null && !showFeed) {
                return _articleText(
                  value,
                  feed,
                  secret,
                  signedInCopy.html,
                  beforeContent: signedInCopy.offline
                      ? _retryCopy(() => ref.invalidate(signedInTarget!))
                      : null,
                  storageKey: 'signed:${value.id}:${feed.credentialRef}',
                );
              }
              if (!hasFeedText) {
                return EmptyState(
                  icon: Icons.open_in_browser_rounded,
                  title: 'Article link',
                  message: 'This feed has no article text. You may need to sign in on the website.',
                  action: 'Open in browser',
                  onAction: () => _openExternal(sourceUri!),
                );
              }
              return _localArticleBody(
                value,
                feed,
                secret,
                notice: signedInCopy != null
                    ? _returnToPage()
                    : _articleNotice(
                        label: 'Open in browser',
                        icon: Icons.open_in_browser_rounded,
                        onPressed: () => _openExternal(sourceUri!),
                      ),
              );
            }
            if (externalPdf) return _pdfBody(sourceUri);
            return _webArticleBody(
              value,
              feed,
              sourceUri,
              secret,
              showFeed: showFeed,
              cached: cached,
            );
          },
          loading: () => const LoadingView(),
          error: (error, _) => ErrorView(
            friendlyError(error),
            onRetry: () => ref.invalidate(articleProvider(widget.articleId)),
          ),
        ),
      ),
    );
  }

  void _syncWebTarget(ArticleSource? target) {
    if (_loadedWebTarget == target) return;
    _resetWebState();
    _loadedWebTarget = target;
    if (target == null) return;
    final uri = Uri.parse(target.url);
    final generation = _navigationGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _navigationGeneration) return;
      unawaited(_externalPdf(uri) ? _openExternal(uri) : _loadWebArticle(uri));
    });
  }

  Widget _pdfBody(Uri uri) {
    return EmptyState(
      icon: Icons.picture_as_pdf_outlined,
      title: 'PDF document',
      message: 'Open this document in your browser.',
      action: 'Open PDF',
      onAction: () => _openExternal(uri),
    );
  }

  Widget _accessNotice(Article article, bool failed) => Padding(
    padding: const EdgeInsets.only(bottom: AppSpacing.lg),
    child: failed
        ? TextButton.icon(
            onPressed: () =>
                ref.invalidate(privateFeedSecretProvider(article.feedId)),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Retry private access'),
          )
        : const Text(
            'Choose Update private access in feed settings to reconnect this feed.',
          ),
  );

  bool _hasFeedText(Article article) =>
      article.contentHtml?.trim().isNotEmpty == true ||
      article.summary?.trim().isNotEmpty == true;

  Widget _returnToPage() => _articleNotice(
    label: 'Return to page',
    icon: Icons.language_rounded,
    onPressed: () => setState(() => _viewingFeed = false),
  );

  Widget _retryCopy(VoidCallback retry) => _articleNotice(
    source: 'Offline copy',
    label: 'Retry loading page',
    icon: Icons.refresh_rounded,
    onPressed: retry,
  );

  Widget _articleNotice({
    String source = 'From the feed',
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: AppSpacing.md),
    child: Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.md,
      children: [
        Text(source),
        TextButton.icon(
          icon: Icon(icon),
          label: Text(label),
          onPressed: onPressed,
        ),
      ],
    ),
  );

  Widget _webArticleBody(
    Article article,
    Feed feed,
    Uri initialUri,
    PrivateFeedSecret? secret, {
    required bool showFeed,
    required AsyncValue<String?>? cached,
  }) {
    final showReaderOverlay =
        !showFeed && _readerPreferred && _extracted != null;
    final showInitialLoader =
        _webError == null &&
        _readerPreferred &&
        !_readerUnavailable &&
        _extracted == null &&
        !_graceExpired;
    final showProgressBar =
        !showFeed && _webError == null && (!_pageLoaded || _progress < 100);
    final showWebBar =
        !(showFeed && _viewingFeed) &&
        (_canGoBack || _canGoForward || _webError != null);
    final webViewCovered =
        showFeed || showReaderOverlay || showInitialLoader || _webError != null;

    return Column(
      children: [
        if (showProgressBar)
          LinearProgressIndicator(
            value: _progress <= 0 ? null : _progress / 100,
            minHeight: 2,
            color: AppConstants.magenta,
            backgroundColor: AppConstants.hairline,
          ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_controller != null)
                IgnorePointer(
                  ignoring: webViewCovered,
                  child: ExcludeSemantics(
                    excluding: webViewCovered,
                    child: WebViewWidget(
                      key: const ValueKey('article-webview'),
                      controller: _controller!,
                    ),
                  ),
                ),
              if (showReaderOverlay)
                ColoredBox(
                  color: AppConstants.background,
                  child: _webReaderOverlay(
                    article: article,
                    feed: feed,
                    extracted: _extracted!,
                  ),
                )
              else if (cached?.isLoading == true)
                const ColoredBox(
                  color: AppConstants.background,
                  child: LoadingView(),
                )
              else if (!showFeed && cached?.asData?.value != null)
                ColoredBox(
                  color: AppConstants.background,
                  child: _articleText(
                    article,
                    feed,
                    null,
                    cached!.requireValue!,
                    storageKey: 'offline:${article.id}:${feed.credentialRef}',
                    // The copy came from the public page, like the live view.
                    allowRemoteImages: true,
                    beforeContent: _retryCopy(
                      () => _loadWebArticle(initialUri),
                    ),
                  ),
                )
              else if (showFeed)
                ColoredBox(
                  color: AppConstants.background,
                  child: _localArticleBody(
                    article,
                    feed,
                    secret,
                    notice: _viewingFeed
                        ? _returnToPage()
                        : _articleNotice(
                            label: 'Retry loading page',
                            icon: Icons.refresh_rounded,
                            onPressed: () => _loadWebArticle(initialUri),
                          ),
                  ),
                )
              else if (_webError != null)
                ColoredBox(
                  color: AppConstants.background,
                  child: ErrorView(
                    _webError!,
                    title: 'Couldn’t load page',
                    onRetry: () =>
                        unawaited(_loadWebArticle(_currentUri ?? initialUri)),
                  ),
                )
              else if (showInitialLoader)
                const ColoredBox(
                  color: AppConstants.background,
                  child: LoadingView(label: 'Loading article'),
                ),
            ],
          ),
        ),
        if (showWebBar)
          _WebNavigationBar(
            canGoBack: _canGoBack,
            canGoForward: _canGoForward,
            host: (_currentUri ?? initialUri).host,
            onBack: () => _navigateHistory(forward: false),
            onForward: () => _navigateHistory(forward: true),
            onOpenExternal: () => _openExternal(_currentUri ?? initialUri),
          ),
      ],
    );
  }

  Widget _webReaderOverlay({
    required Article article,
    required Feed feed,
    required _WebReaderContent extracted,
  }) {
    final isInitialPage = !_canGoBack;
    final displayTitle = isInitialPage && article.title.trim().isNotEmpty
        ? article.title.trim()
        : extracted.title.trim().isNotEmpty
        ? extracted.title.trim()
        : article.title;
    final displaySource = extracted.siteName.trim().isNotEmpty
        ? extracted.siteName.trim()
        : feed.title;
    final displayAuthor = extracted.byline.trim().isNotEmpty
        ? extracted.byline.trim()
        : (isInitialPage ? article.author : null);
    return _readerScrollView(
      storageKey: 'reader:${article.id}:${extracted.url}',
      title: displayTitle,
      publishedAt: isInitialPage ? article.publishedAt : null,
      sourceTitle: displaySource,
      author: displayAuthor,
      retainedFeed: !feed.subscribed && isInitialPage ? feed : null,
      html: extracted.html,
      secret: null,
      allowRemoteImages: true,
      onTapUrl: _handleReaderLinkTap,
    );
  }

  Widget _localArticleBody(
    Article article,
    Feed? feed,
    PrivateFeedSecret? secret, {
    Widget? notice,
  }) {
    final warning = article.contentWarning?.trim();
    if (warning != null && warning.isNotEmpty) {
      final revision = (article.sourceEventId, warning);
      if (_revealedContentWarning != revision) {
        return ListView(
          padding: AppInsets.page,
          children: [
            _ContentWarningGate(
              warning: warning,
              onReveal: () =>
                  setState(() => _revealedContentWarning = revision),
            ),
          ],
        );
      }
    }
    final content = _localContentFor(article);
    return FutureBuilder(
      key: ValueKey(_localSource),
      future: content,
      builder: (context, snapshot) {
        if (!snapshot.hasData &&
            snapshot.connectionState != ConnectionState.done) {
          return const LoadingView();
        }
        if (snapshot.hasError) {
          return ErrorView(
            friendlyError(snapshot.error!),
            title: 'Couldn’t prepare post',
            onRetry: () => setState(() {
              _localSource = null;
              _localContent = null;
            }),
          );
        }
        return _articleText(
          article,
          feed,
          secret,
          snapshot.requireData.html,
          storageKey: article.id,
          beforeContent: notice ?? ArticleAttachmentsView(article: article),
        );
      },
    );
  }

  Widget _articleText(
    Article article,
    Feed? feed,
    PrivateFeedSecret? secret,
    String html, {
    required String storageKey,
    Widget? beforeContent,
    bool? allowRemoteImages,
  }) => _readerScrollView(
    storageKey: storageKey,
    title: article.title,
    publishedAt: article.publishedAt,
    sourceTitle: feed?.title,
    author: article.author,
    retainedFeed: feed != null && !feed.subscribed ? feed : null,
    beforeContent: beforeContent,
    html: html,
    secret: secret,
    allowRemoteImages:
        allowRemoteImages ??
        (feed != null && (!feed.isPrivate || secret != null)),
  );

  Widget _readerScrollView({
    required String storageKey,
    required String title,
    required DateTime? publishedAt,
    required String? sourceTitle,
    required String? author,
    required Feed? retainedFeed,
    required String html,
    required PrivateFeedSecret? secret,
    required bool allowRemoteImages,
    Widget? beforeContent,
    Future<bool> Function(String url)? onTapUrl,
  }) {
    return SelectionArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720 + AppSpacing.lg * 2),
          child: CustomScrollView(
            key: PageStorageKey(storageKey),
            slivers: [
              SliverPadding(
                padding: AppInsets.page,
                sliver: SliverMainAxisGroup(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Semantics(
                            header: true,
                            child: Text(
                              title,
                              style: Theme.of(context).textTheme.displaySmall,
                            ),
                          ),
                          const SizedBox(height: AppSpacing.md),
                          _metadataRow(
                            publishedAt: publishedAt,
                            sourceTitle: sourceTitle,
                            author: author,
                          ),
                          if (retainedFeed != null)
                            RetainedSourceLink(retainedFeed),
                          const SizedBox(height: AppSpacing.xl),
                          ?beforeContent,
                        ],
                      ),
                    ),
                    ArticleContent(
                      html: html,
                      privateSecret: secret,
                      allowRemoteImages: allowRemoteImages,
                      leadingTitleToOmit: title,
                      sliver: true,
                      onTapUrl: onTapUrl,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _videoDetails(
    Article article,
    Feed? feed,
    Uri sourceUri,
    Uri playbackUri,
  ) {
    final summary = article.summary?.trim();
    final activeVideo = ref.watch(videoSessionProvider);
    return SelectionArea(
      child: ListView(
        padding: AppInsets.page,
        children: [
          Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      article.title,
                      style: Theme.of(context).textTheme.displaySmall,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _metadataRow(
                    publishedAt: article.publishedAt,
                    sourceTitle: feed?.title,
                    author: article.author,
                  ),
                  if (feed != null && !feed.subscribed)
                    RetainedSourceLink(feed),
                  if (summary?.isNotEmpty == true) ...[
                    const SizedBox(height: AppSpacing.xl),
                    Text(
                      summary!,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  ],
                  const SizedBox(height: AppSpacing.xl),
                  FilledButton.icon(
                    onPressed: () {
                      if (activeVideo?.articleId == article.id) {
                        ref.read(videoSessionProvider.notifier).expand();
                      } else {
                        _presentVideo(
                          article,
                          sourceUri,
                          playbackUri,
                          force: true,
                        );
                      }
                    },
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text(
                      activeVideo?.articleId == article.id
                          ? 'Open video player'
                          : 'Play video',
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.picture_in_picture_alt_rounded,
                        size: AppSizes.smallIcon,
                        color: AppConstants.secondaryText,
                      ),
                      SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          'Use Picture in Picture for background or lock-screen audio.',
                          style: TextStyle(
                            color: AppConstants.secondaryText,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<WebViewController> _createController() async {
    late final PlatformWebViewControllerCreationParams params;
    if (WebViewPlatform.instance is WebKitWebViewPlatform) {
      params = WebKitWebViewControllerCreationParams(
        allowsInlineMediaPlayback: true,
        mediaTypesRequiringUserAction: PlaybackMediaTypes.values.toSet(),
      );
    } else {
      params = const PlatformWebViewControllerCreationParams();
    }
    final controller = WebViewController.fromPlatformCreationParams(params);
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    var loading = false;
    var subframeStarted = false;
    (Uri, int)? earlyError;
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageStarted: (url) {
          if (!_isCurrentController(controller)) return;
          loading = true;
          subframeStarted = false;
          _beginNavigation(Uri.tryParse(url) ?? _currentUri!);
          if (earlyError case (final uri, final status)
              when uri == _currentUri?.removeFragment()) {
            _handleHttpError(status);
          }
          earlyError = null;
          unawaited(_syncNavigationHistory(controller));
        },
        onUrlChange: (change) {
          if (!_isCurrentController(controller)) return;
          final uri = Uri.tryParse(change.url ?? '');
          if (uri == null || uri.host.isEmpty) return;
          if (uri != _currentUri) {
            // History API navigation can change pages without a load event.
            final changedPage =
                _pageLoaded &&
                _webError == null &&
                uri.removeFragment() != _currentUri?.removeFragment();
            setState(() {
              _currentUri = uri;
              if (changedPage) {
                _navigationGeneration++;
                _readerGraceTimer?.cancel();
                _graceExpired = true;
                _extracted = null;
                _readerUnavailable = false;
              }
            });
            if (changedPage) unawaited(_extractReader());
          }
          unawaited(_syncNavigationHistory(controller));
        },
        onProgress: (progress) {
          if (!_isCurrentController(controller)) return;
          setState(() => _progress = progress);
        },
        onPageFinished: (url) {
          if (!_isCurrentController(controller)) return;
          loading = false;
          earlyError = null;
          setState(() {
            _currentUri = Uri.tryParse(url) ?? _currentUri;
            // The first document may be the destination of an RSS redirect.
            if (_webError == null) {
              _initialDocument ??= _currentUri?.removeFragment();
            }
            _pageLoaded = true;
            _progress = 100;
          });
          unawaited(_syncNavigationHistory(controller));
          unawaited(_extractReader());
        },
        onWebResourceError: (error) {
          if (!_isCurrentController(controller)) return;
          if (error.isForMainFrame == false) return;
          if (_isIgnoredWebError(error)) return;
          _showWebError(_friendlyWebError(error.errorType));
        },
        onHttpError: (error) {
          if (!_isCurrentController(controller)) return;
          final status = error.response?.statusCode;
          if (status == null) return;
          final uri = (error.request?.uri ?? error.response?.uri)
              ?.removeFragment();
          if (uri == null) {
            // WebKit omits the URL, including for embedded pages.
            if (!loading || subframeStarted) return;
          } else if (!loading || uri != _currentUri?.removeFragment()) {
            // Android can report a response before onPageStarted. Only
            // apply it if the next main document has this exact URL.
            earlyError = (uri, status);
            return;
          }
          _handleHttpError(status);
        },
        onNavigationRequest: (request) {
          if (!_isCurrentController(controller)) {
            return NavigationDecision.prevent;
          }
          if (!request.isMainFrame) {
            subframeStarted = true;
            return NavigationDecision.navigate;
          }
          final uri = Uri.tryParse(request.url);
          if (uri == null || uri.userInfo.isNotEmpty) {
            return NavigationDecision.prevent;
          }
          if (uri.scheme == 'about') return NavigationDecision.navigate;
          if ((uri.scheme != 'http' && uri.scheme != 'https') ||
              _externalPdf(uri)) {
            unawaited(_openExternal(uri));
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ),
    );
    if (controller.platform case final WebKitWebViewController webkit) {
      await webkit.setAllowsBackForwardNavigationGestures(false);
    } else if (controller.platform
        case final AndroidWebViewController android) {
      await android.setMediaPlaybackRequiresUserGesture(true);
    }
    return controller;
  }

  bool _isCurrentController(WebViewController controller) =>
      mounted && identical(_controller, controller);

  void _handleHttpError(int status) {
    // Keep sign-in and verification interactive without saving error pages.
    if (const {401, 403, 407, 429}.contains(status)) {
      setState(() => _readerUnavailable = true);
    } else {
      _showWebError('Try again or open this page in your browser.');
    }
  }

  void _beginNavigation(Uri uri) {
    final generation = ++_navigationGeneration;
    _startReaderGraceTimer(generation);
    setState(() {
      _currentUri = uri;
      _pageLoaded = false;
      _progress = 0;
      _webError = null;
      _extracted = null;
      _graceExpired = false;
      _readerUnavailable = false;
    });
  }

  Future<void> _loadWebArticle(Uri uri) async {
    if (!mounted || _loadedWebTarget == null || uri.userInfo.isNotEmpty) {
      return;
    }
    if (uri == Uri.parse(_loadedWebTarget!.url)) _initialDocument = null;
    _beginNavigation(uri);
    final generation = _navigationGeneration;
    late final WebViewController controller;
    try {
      controller = _controller ?? await _createController();
    } on Object {
      if (!mounted || generation != _navigationGeneration) return;
      _showWebError(
        'Couldn’t open this page. Try again or open it in your browser.',
      );
      return;
    }
    if (!mounted || generation != _navigationGeneration) return;
    setState(() => _controller = controller);
    try {
      await controller.loadRequest(uri);
    } on Object {
      if (!_isCurrentController(controller) ||
          generation != _navigationGeneration) {
        return;
      }
      _showWebError('Check your connection and try again.');
    }
  }

  void _showWebError(String message) {
    _navigationGeneration++;
    _readerGraceTimer?.cancel();
    setState(() {
      _pageLoaded = true;
      _progress = 100;
      _extracted = null;
      _readerUnavailable = true;
      _webError = message;
    });
  }

  void _startReaderGraceTimer(int generation) {
    _readerGraceTimer?.cancel();
    if (!_readerPreferred) return;
    _readerGraceTimer = Timer(_readerGraceDuration, () {
      if (!mounted || generation != _navigationGeneration) return;
      if (_extracted == null && !_readerUnavailable) {
        setState(() => _graceExpired = true);
      }
    });
  }

  Future<void> _toggleReaderMode() async {
    _readerGraceTimer?.cancel();
    setState(() {
      _readerPreferred = !_readerPreferred;
      _graceExpired = true;
    });
    await _extractReader();
  }

  Future<void> _extractReader() async {
    final controller = _controller;
    final generation = _navigationGeneration;
    if (controller == null ||
        !_readerPreferred ||
        _readerUnavailable ||
        !_pageLoaded ||
        _webError != null ||
        _readerGeneration == generation) {
      return;
    }
    // A toggle can arrive while the original extraction is still pending.
    _readerGeneration = generation;
    bool current() =>
        _isCurrentController(controller) && generation == _navigationGeneration;
    _WebReaderContent? content;
    try {
      final script = _readabilityScript ??= await rootBundle.loadString(
        'assets/reader/readability.min.js',
      );
      if (!current()) return;
      final result = await controller
          .runJavaScriptReturningResult('$script\n$_extractReaderScript')
          .timeout(_readerGraceDuration);
      if (!current()) return;
      if (result is String) {
        // Android JSON-encodes the returned string. WebKit returns it directly.
        final decoded = jsonDecode(result);
        final payload = decoded is String ? jsonDecode(decoded) : decoded;
        if (payload case {
          'content': final String html,
          'url': final String url,
        }) {
          final cleaned = await ref
              .read(articleRepositoryProvider)
              .sanitizeContent(html, url);
          if (cleaned.text.length >= _minReaderTextLength) {
            content = _WebReaderContent(
              url: url,
              title: payload['title'] as String? ?? '',
              byline: payload['byline'] as String? ?? '',
              siteName: payload['siteName'] as String? ?? '',
              html: cleaned.html,
            );
          }
        }
      }
    } on Object {
      // Keep the live page accessible if extraction or sanitizing fails.
    }
    if (!current()) return;
    final source = _loadedWebTarget;
    // Reading a link inside the browser must never replace the feed item.
    final document = _initialDocument;
    if (source != null &&
        content != null &&
        document != null &&
        !_canGoBack &&
        document.userInfo.isEmpty &&
        !hasAccessParameters(document) &&
        Uri.tryParse(content.url)?.removeFragment() == document) {
      unawaited(
        ref.read(articleRepositoryProvider).cache.store(source, content.html),
      );
    }
    _readerGraceTimer?.cancel();
    setState(() {
      _extracted = content;
      _readerUnavailable = content == null;
    });
  }

  Future<bool> _handleReaderLinkTap(String url) async {
    if (url.startsWith('#')) return false;
    if (!mounted || _controller == null) return true;
    final uri = Uri.tryParse(url);
    if (uri == null) return true;
    if (_externalPdf(uri) ||
        hasAccessParameters(uri) ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      await _openExternal(uri);
    } else if (uri.host.isNotEmpty) {
      await _loadWebArticle(uri);
    }
    return true;
  }

  Future<void> _syncNavigationHistory(WebViewController controller) async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!_isCurrentController(controller)) return;
      if (back != _canGoBack || forward != _canGoForward) {
        setState(() {
          _canGoBack = back;
          _canGoForward = forward;
        });
      }
    } on Object {
      // Ignore transient platform view navigation-state failures.
    }
  }

  Future<void> _navigateHistory({required bool forward}) async {
    final controller = _controller;
    if (controller == null) return;
    await runUiAction(
      context,
      forward ? controller.goForward : controller.goBack,
    );
    if (_isCurrentController(controller)) {
      await _syncNavigationHistory(controller);
    }
  }

  Future<void> _openExternal(Uri uri) async {
    if (!await launchExternalLink(uri) && mounted) {
      showMessageSnackBar(context, 'Couldn’t open this link in your browser.');
    }
  }

  void _presentVideo(
    Article article,
    Uri sourceUri,
    Uri playbackUri, {
    bool force = false,
  }) {
    final presentation = (article.id, playbackUri);
    if (!force && _presentedVideoArticleId == article.id) return;
    _presentedVideoArticleId = article.id;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!_isCurrentVideo(presentation)) return;
      final active = ref.read(videoSessionProvider);
      if (active != null &&
          active.articleId == article.id &&
          active.playbackUri == playbackUri &&
          active.attachmentId == null) {
        ref.read(videoSessionProvider.notifier).expand();
        return;
      }
      final handler = ref.read(audioHandlerProvider);
      final intent = handler.beginWebVideoPlayback();
      try {
        final prepared = await handler.prepareWebVideoPlayback(intent);
        if (!prepared || !_isCurrentVideo(presentation)) {
          await handler.endWebVideoPlayback(intent).catchError((Object _) {});
          return;
        }
        ref
            .read(videoSessionProvider.notifier)
            .open(
              intentRevision: intent,
              articleId: article.id,
              title: article.title,
              sourceUri: sourceUri,
              playbackUri: playbackUri,
            );
      } on Object catch (error) {
        await handler.endWebVideoPlayback(intent).catchError((Object _) {});
        if (mounted) showErrorSnackBar(context, error);
      }
    });
  }

  bool _isCurrentVideo((String, Uri) presentation) {
    final (articleId, playbackUri) = presentation;
    if (!mounted || widget.articleId != articleId) return false;
    final url = ref.read(articleProvider(articleId)).value?.canonicalUrl;
    return privacyYouTubePlaybackUri(Uri.tryParse(url ?? '')) == playbackUri;
  }

  Future<ExtractedArticle> _localContentFor(Article article) {
    final hasBody = article.contentHtml?.trim().isNotEmpty == true;
    final format = hasBody
        ? article.contentFormat
        : ArticleContentFormat.plainText.index;
    final content = hasBody ? article.contentHtml! : (article.summary ?? '');
    final source = (article.id, format, content, article.canonicalUrl);
    if (_localContent == null || _localSource != source) {
      _localSource = source;
      _localContent = compute(_renderStoredArticle, (
        format: format,
        content: content,
        baseUrl: article.canonicalUrl,
      ));
    }
    return _localContent!;
  }

  Future<void> _setSaved(Article article) => ref
      .read(articleRepositoryProvider)
      .setSaved(article.id, saved: !article.starred);

  Future<void> _toggleRead(Article article) async {
    final repository = ref.read(feedRepositoryProvider);
    // Explicit changes must follow the automatic write even if the page closes.
    await _readStateWrite;
    await repository.markArticleRead(article.id, read: article.readAt == null);
  }

  void _markCurrentItemRead() {
    final articleId = widget.articleId;
    final repository = ref.read(feedRepositoryProvider);
    _readStateWrite = Future<void>.microtask(() async {
      try {
        await repository.markArticleRead(articleId, read: true);
      } on Object catch (error) {
        if (mounted) showErrorSnackBar(context, error);
      }
    });
  }

  Widget _metadataRow({
    required DateTime? publishedAt,
    required String? sourceTitle,
    required String? author,
  }) {
    final line = metadataLine([
      itemTimestamp(publishedAt),
      if (sourceTitle?.isNotEmpty == true) sourceTitle!,
      if (author?.isNotEmpty == true &&
          author!.trim().toLowerCase() != sourceTitle?.trim().toLowerCase())
        author,
    ]);
    if (line.isEmpty) return const SizedBox.shrink();
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: Container(
            width: AppSpacing.lg,
            height: AppSpacing.xs,
            color: AppConstants.magenta,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(line, style: const TextStyle(color: AppConstants.cyan)),
        ),
      ],
    );
  }
}

bool _externalPdf(Uri uri) =>
    defaultTargetPlatform == TargetPlatform.android &&
    uri.path.toLowerCase().endsWith('.pdf');

bool _isIgnoredWebError(WebResourceError error) {
  if (error.errorType == WebResourceErrorType.unsupportedScheme) return true;
  return defaultTargetPlatform == TargetPlatform.iOS &&
      (error.errorCode == -999 || error.errorCode == 102);
}

String _friendlyWebError(WebResourceErrorType? type) => switch (type) {
  WebResourceErrorType.hostLookup ||
  WebResourceErrorType.connect ||
  WebResourceErrorType.proxyAuthentication =>
    'Check your connection and try again.',
  WebResourceErrorType.timeout => 'This page took too long to respond.',
  WebResourceErrorType.failedSslHandshake =>
    'Couldn’t establish a secure connection to this site.',
  _ => 'Try again or open this page in your browser.',
};

const _extractReaderScript = '''
(() => {
  const lib = globalThis.__trickleReadability;
  if (!lib.isProbablyReaderable(document)) return false;
  const article = new lib.Readability(document.cloneNode(true)).parse();
  if (!article?.content) return false;
  return JSON.stringify({
    url: location.href,
    title: article.title,
    byline: article.byline,
    siteName: article.siteName,
    content: article.content
  });
})();
''';

ExtractedArticle _renderStoredArticle(
  ({int format, String content, String? baseUrl}) input,
) {
  final format = ArticleContentFormat
      .values[input.format.clamp(0, ArticleContentFormat.values.length - 1)];
  final html = switch (format) {
    ArticleContentFormat.markdown => markdown.markdownToHtml(
      input.content,
      enableTagfilter: true,
      extensionSet: markdown.ExtensionSet.gitHubWeb,
    ),
    ArticleContentFormat.plainText =>
      input.content
          .split(RegExp(r'\n\s*\n'))
          .where((paragraph) => paragraph.trim().isNotEmpty)
          .map((paragraph) => '<p>${_linkPlainText(paragraph.trim())}</p>')
          .join(),
    ArticleContentFormat.html => input.content,
  };
  return sanitizeArticleHtml(html, input.baseUrl);
}

String _linkPlainText(String input) {
  final output = StringBuffer();
  var offset = 0;
  for (final match in RegExp(
    r'https://[^\s<>]+',
    caseSensitive: false,
  ).allMatches(input)) {
    output.write(
      const HtmlEscape(HtmlEscapeMode.element)
          .convert(input.substring(offset, match.start)),
    );
    final url = trimUrlPunctuation(match[0]!);
    final label = const HtmlEscape(HtmlEscapeMode.element).convert(url);
    final href = const HtmlEscape(HtmlEscapeMode.attribute).convert(url);
    output.write('<a href="$href">$label</a>');
    offset = match.start + url.length;
  }
  output.write(
    const HtmlEscape(HtmlEscapeMode.element).convert(input.substring(offset)),
  );
  return output.toString().replaceAll('\n', '<br>');
}

final class _WebNavigationBar extends StatelessWidget {
  const _WebNavigationBar({
    required this.canGoBack,
    required this.canGoForward,
    required this.host,
    required this.onBack,
    required this.onForward,
    required this.onOpenExternal,
  });

  final bool canGoBack;
  final bool canGoForward;
  final String host;
  final VoidCallback onBack;
  final VoidCallback onForward;
  final VoidCallback onOpenExternal;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppConstants.surface,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AppConstants.hairline)),
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: AppSizes.control,
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Previous page',
                  onPressed: canGoBack ? onBack : null,
                  icon: const Icon(
                    Icons.arrow_back_ios_new_rounded,
                    size: AppSizes.smallIcon,
                  ),
                ),
                IconButton(
                  tooltip: 'Next page',
                  onPressed: canGoForward ? onForward : null,
                  icon: const Icon(
                    Icons.arrow_forward_ios_rounded,
                    size: AppSizes.smallIcon,
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                    ),
                    child: Text(
                      host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppConstants.secondaryText,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Open in browser',
                  onPressed: onOpenExternal,
                  icon: const Icon(
                    Icons.open_in_browser_rounded,
                    size: AppSizes.smallIcon,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final class _ContentWarningGate extends StatelessWidget {
  const _ContentWarningGate({required this.warning, required this.onReveal});

  final String warning;
  final VoidCallback onReveal;

  @override
  Widget build(BuildContext context) {
    return SignalPanel(
      accent: AppConstants.danger,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Content warning',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(warning),
          const SizedBox(height: AppSpacing.md),
          FilledButton.tonal(
            onPressed: onReveal,
            child: const Text('Show content'),
          ),
        ],
      ),
    );
  }
}
