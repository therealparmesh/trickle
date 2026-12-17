String credentialAgnosticUrl(Uri uri) {
  final parameters = <MapEntry<String, String>>[];
  for (final entry in uri.queryParametersAll.entries) {
    if (_looksLikeCredential(entry.key)) continue;
    for (final value in entry.value) {
      parameters.add(MapEntry(entry.key, value));
    }
  }
  parameters.sort((left, right) {
    final key = left.key.compareTo(right.key);
    return key == 0 ? left.value.compareTo(right.value) : key;
  });
  final query = parameters
      .map(
        (entry) =>
            '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
      )
      .join('&');
  final normalized = uri
      .replace(userInfo: '', query: query)
      .removeFragment()
      .toString();
  return query.isEmpty && normalized.endsWith('?')
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
}

String feedUrlIdentity(String value) {
  final trimmed = value.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return trimmed;
  return uri
      .replace(
        scheme: uri.scheme.toLowerCase() == 'http'
            ? 'https'
            : uri.scheme.toLowerCase(),
        host: uri.host.toLowerCase(),
      )
      .removeFragment()
      .toString();
}

bool sameOrigin(Uri left, Uri right) {
  return left.scheme == right.scheme &&
      left.host.toLowerCase() == right.host.toLowerCase() &&
      left.port == right.port;
}

bool hasAccessParameters(Uri uri) =>
    uri.queryParameters.keys.any(_looksLikeCredential);

bool _looksLikeCredential(String key) {
  final compact = key.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  return compact.contains('token') ||
      compact == 'auth' ||
      compact.endsWith('auth') ||
      compact.contains('authorization') ||
      compact.contains('authentication') ||
      compact == 'authcode' ||
      compact == 'authkey' ||
      compact.contains('signature') ||
      compact == 'sig' ||
      compact == 'key' ||
      compact.contains('secret') ||
      compact.contains('expires') ||
      compact.contains('expiry') ||
      compact.startsWith('xamz') ||
      compact == 'googleaccessid';
}

/// Strip surrounding prose, keeping balanced delimiters in the URL itself.
String trimUrlPunctuation(String url) {
  const pairs = {')': '(', ']': '[', '}': '{'};
  final excess = <String, int>{};
  var end = url.length;
  while (end > 0) {
    final last = url[end - 1];
    final opener = pairs[last];
    if (opener != null) {
      final extra =
          excess[last] ??
          last.allMatches(url).length - opener.allMatches(url).length;
      if (extra <= 0) break;
      excess[last] = extra - 1;
    } else if (!''',.;:!?>"'”’'''.contains(last)) {
      break;
    }
    end--;
  }
  return url.substring(0, end);
}
