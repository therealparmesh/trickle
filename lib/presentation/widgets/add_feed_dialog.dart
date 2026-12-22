import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/app_providers.dart';
import '../../core/constants.dart';
import '../../core/errors.dart';
import '../../core/feed_category.dart';
import '../../core/nostr_identifier.dart';
import '../../core/youtube_support.dart';
import '../../data/database/app_database.dart';
import 'common.dart';
import 'feed_category_field.dart';
import 'feed_credentials.dart';

final class AddFeedDialog extends ConsumerStatefulWidget {
  const AddFeedDialog({this.initialInput, super.key})
    : youtubeOnly = false,
      podcastIntent = false;

  const AddFeedDialog.youtube({super.key})
    : youtubeOnly = true,
      podcastIntent = false,
      initialInput = null;

  const AddFeedDialog.podcast({super.key})
    : youtubeOnly = false,
      podcastIntent = true,
      initialInput = null;

  final bool youtubeOnly;
  final bool podcastIntent;
  final String? initialInput;

  @override
  ConsumerState<AddFeedDialog> createState() => _AddFeedDialogState();
}

class _AddFeedDialogState extends ConsumerState<AddFeedDialog> {
  late final _url = TextEditingController(text: widget.initialInput);
  final _credentials = FeedCredentials();
  final _category = TextEditingController();
  final _categoryFocus = FocusNode();
  bool _private = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    _credentials.dispose();
    _category.dispose();
    _categoryFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final categoryOptions = widget.podcastIntent
        ? const <String>[]
        : feedCategoryOptions(
            (ref.watch(readerFeedsProvider).value ?? const <Feed>[]).map(
              (feed) => feed.category,
            ),
          );
    return AlertDialog(
      title: Text(
        widget.youtubeOnly
            ? 'Add YouTube feed'
            : widget.podcastIntent
            ? 'Add podcast URL'
            : 'Add feed',
      ),
      content: SingleChildScrollView(
        child: SizedBox(
          width: AppSizes.dialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.youtubeOnly) ...[
                const Text(
                  'Paste a public YouTube channel or playlist. trickle finds its feed automatically.',
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              TextField(
                controller: _url,
                enabled: !_busy,
                onChanged: (_) => _clearError(),
                autofocus: true,
                keyboardType: TextInputType.url,
                enableSuggestions: false,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: widget.youtubeOnly
                      ? 'YouTube URL'
                      : widget.podcastIntent
                      ? 'Podcast RSS URL'
                      : 'URL or Nostr profile',
                  hintText: widget.youtubeOnly
                      ? 'youtube.com/@channel'
                      : widget.podcastIntent
                      ? 'example.com/podcast.xml'
                      : 'example.com/feed.xml',
                ),
              ),
              if (!widget.podcastIntent) ...[
                const SizedBox(height: AppSpacing.md),
                FeedCategoryField(
                  controller: _category,
                  focusNode: _categoryFocus,
                  options: categoryOptions,
                  enabled: !_busy,
                ),
              ],
              if (!widget.youtubeOnly) ...[
                const SizedBox(height: AppSpacing.md),
                AdaptiveSwitchTile(
                  value: _private,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() {
                          _private = value;
                          _error = null;
                        }),
                  title: 'Private feed',
                  subtitle: 'Turn on for a personal feed URL or a feed that requires sign-in.',
                ),
              ],
              if (_private) ...[
                const SizedBox(height: AppSpacing.md),
                FeedCredentialFields(
                  credentials: _credentials,
                  enabled: !_busy,
                  onChanged: (_) => _clearError(),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.md),
                InlineErrorView(_error!, title: 'Couldn’t subscribe'),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(_busy ? 'Close' : 'Cancel'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: Text(_busy ? 'Subscribing…' : 'Subscribe'),
        ),
      ],
    );
  }

  Future<void> _submit() async {
    if (_busy) return;
    final url = _url.text.trim();
    if (url.isEmpty) {
      setState(
        () => _error = widget.youtubeOnly
            ? 'Enter a public YouTube URL.'
            : widget.podcastIntent
            ? 'Enter a podcast RSS URL.'
            : 'Enter a feed, website, or Nostr profile.',
      );
      return;
    }
    if (!widget.youtubeOnly && looksLikeNostrProfile(url)) {
      if (widget.podcastIntent) {
        setState(() => _error = 'Enter a podcast RSS URL.');
        return;
      }
      if (_private) {
        setState(
          () => _error =
              'Nostr profiles are public. Turn off Private feed to continue.',
        );
        return;
      }
      return _subscribe(
        () => ref
            .read(nostrRepositoryProvider)
            .subscribe(url, category: _category.text),
      );
    }
    final parsed = Uri.tryParse(url);
    final rawCandidate = parsed?.hasScheme == true
        ? parsed
        : Uri.tryParse('https://$url');
    if (rawCandidate == null || rawCandidate.host.isEmpty) {
      setState(
        () => _error = widget.podcastIntent
            ? 'Enter a valid podcast RSS address.'
            : 'Enter a valid feed or website address.',
      );
      return;
    }
    final scheme = rawCandidate.scheme.toLowerCase();
    if (!const {'http', 'https'}.contains(scheme)) {
      setState(() => _error = 'Use an HTTP or HTTPS address.');
      return;
    }
    final candidate = scheme == 'http'
        ? rawCandidate.replace(scheme: 'https')
        : rawCandidate;
    if (widget.youtubeOnly && youtubeFeedKind(candidate) == null) {
      setState(
        () => _error =
            'Enter a YouTube channel, playlist, or YouTube Atom feed URL.',
      );
      return;
    }
    if (candidate.userInfo.isNotEmpty) {
      setState(
        () => _error = widget.youtubeOnly
            ? 'Use a public YouTube URL without a username or password.'
            : 'Remove the username and password from the URL. Use the Private feed fields instead.',
      );
      return;
    }
    final credentialError = _private ? _credentials.error : null;
    if (credentialError != null) {
      setState(() => _error = credentialError);
      return;
    }
    return _subscribe(
      () => ref
          .read(feedRepositoryProvider)
          .subscribe(
            candidate.toString(),
            username: _private ? _credentials.username.text.trim() : null,
            password: _private ? _credentials.password.text : null,
            bearerToken: _private ? _credentials.bearer.text.trim() : null,
            forcePrivate: _private,
            expectedKind: widget.youtubeOnly ? FeedKind.reader : null,
            category: widget.podcastIntent ? null : _category.text,
          ),
    );
  }

  Future<void> _subscribe(Future<Feed> Function() subscribe) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final feed = await subscribe();
      if (!mounted) return;
      final kind =
          FeedKind.values[feed.kind.clamp(0, FeedKind.values.length - 1)];
      final router = GoRouter.of(context);
      if (!widget.youtubeOnly &&
          widget.initialInput == null &&
          (kind == FeedKind.podcast) != widget.podcastIntent) {
        showMessageSnackBar(
          context,
          kind == FeedKind.podcast
              ? 'This is a podcast. Added to Podcasts.'
              : 'This is a feed. Added to Feeds.',
        );
      }
      Navigator.pop(context);
      unawaited(router.push('/feed/${feed.id}'));
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = friendlyError(error);
        });
      }
    }
  }

  void _clearError() {
    if (_error != null) setState(() => _error = null);
  }
}
