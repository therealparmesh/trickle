import 'dart:convert';

bool isWebUri(Uri uri) =>
    (uri.scheme == 'https' || uri.scheme == 'http') && uri.host.isNotEmpty;

/// Resolve a publisher link without accepting embedded credentials or app schemes.
Uri? resolveWebUri(String? value, [Uri? base]) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  try {
    final uri = base?.resolve(raw) ?? Uri.parse(raw);
    if (!isWebUri(uri) || uri.userInfo.isNotEmpty) return null;
    return uri.scheme == 'http' ? uri.replace(scheme: 'https') : uri;
  } on FormatException {
    return null;
  }
}

String credentialAgnosticUrl(Uri uri) {
  final query = _publicQuery(uri);
  final normalized = uri
      .replace(userInfo: '', query: query)
      .removeFragment()
      .toString();
  return query.isEmpty && normalized.endsWith('?')
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
}

String _publicQuery(Uri uri) {
  final Map<String, List<String>> fields;
  try {
    fields = uri.queryParametersAll;
  } on FormatException {
    // A publisher may encode a query using non-UTF-8 bytes. Preserve those
    // bytes for identity, decoding only field names to spot credentials.
    final parts = uri.query.split('&').where((part) {
      final key = Uri.decodeQueryComponent(
        part.split('=').first,
        encoding: latin1,
      );
      return !_looksLikeCredential(key);
    }).toList()..sort();
    return parts.join('&');
  }
  final parameters = <MapEntry<String, String>>[];
  for (final entry in fields.entries) {
    if (_looksLikeCredential(entry.key)) continue;
    for (final value in entry.value) {
      parameters.add(MapEntry(entry.key, value));
    }
  }
  parameters.sort((left, right) {
    final key = left.key.compareTo(right.key);
    return key == 0 ? left.value.compareTo(right.value) : key;
  });
  return parameters
      .map(
        (entry) =>
            '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
      )
      .join('&');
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

// Keep the persisted identity of GUID-less items stable. Sharing and opening
// a link can be more conservative than matching an existing item on refresh.
bool hasAccessParameters(Uri uri) {
  bool sensitive(String name) =>
      _looksLikeCredential(name) ||
      const {
        'apikey',
        'accesskey',
        'password',
        'passcode',
      }.contains(_compact(name));
  try {
    return uri.queryParameters.keys.any(sensitive) ||
        (uri.fragment.contains('=') &&
            Uri.splitQueryString(uri.fragment).keys.any(sensitive));
  } on FormatException {
    return true;
  }
}

String _compact(String name) =>
    name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

bool _looksLikeCredential(String key) {
  final compact = _compact(key);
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
