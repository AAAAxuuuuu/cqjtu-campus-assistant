import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:core/models/course.dart';
import 'package:core/models/exam.dart';
import 'package:core/models/grade.dart';
import 'package:core/models/study_progress.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:pointycastle/export.dart';

import '../campus_failure.dart';
import '../campus_gateway.dart';
import '../self_hosted/self_hosted_session_manager.dart';

String _redactIdentifier(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return '<empty>';
  if (trimmed.length <= 4) return 'user_****';
  return 'user_${trimmed.substring(0, 2)}****${trimmed.substring(trimmed.length - 2)}';
}

String _currentSemester([DateTime? now]) {
  final date = now ?? DateTime.now();
  final year = date.year;
  final month = date.month;
  if (month >= 8) return '$year-${year + 1}-1';
  if (month == 1) return '${year - 1}-$year-1';
  return '${year - 1}-$year-2';
}

List<String> _recentSemesters({DateTime? now, int count = 8}) {
  final current = _currentSemester(now).split('-');
  if (current.length != 3) return const [];

  final parsedStartYear = int.tryParse(current[0]);
  final parsedEndYear = int.tryParse(current[1]);
  final parsedTerm = int.tryParse(current[2]);
  if (parsedStartYear == null || parsedEndYear == null || parsedTerm == null) {
    return const [];
  }
  var startYear = parsedStartYear;
  var endYear = parsedEndYear;
  var term = parsedTerm;

  final semesters = <String>[];
  for (var i = 0; i < count; i++) {
    semesters.add('$startYear-$endYear-$term');
    if (term == 2) {
      term = 1;
    } else {
      term = 2;
      startYear -= 1;
      endYear -= 1;
    }
  }
  return semesters;
}

/// The single User-Agent every campus request must present.
///
/// The 瑞数 WAF binds its access cookie to the User-Agent that solved the
/// challenge. A WebView that mints the cookie under one UA and a Dart client
/// that replays it under another will be re-challenged, so the WebViews and
/// [_SchoolHttpClient] have to agree on exactly this string.
const String campusWebUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/120.0.0.0 Safari/537.36';

// ---------------------------------------------------------------------------
// School system URL configuration
// ---------------------------------------------------------------------------

/// Configurable base URLs for the school's backend systems.
///
/// Defaults point to CQJTU (Chongqing Jiaotong University) systems.
/// Override via constructor to target a different school.
class SchoolSystemConfig {
  final String casLoginUrl;
  final String scheduleUrl;
  final String gradesUrl;
  final String gradeDetailUrl;
  final String studentHomeUrl;
  final String studyProgressUrl;
  final String studentExecutionPlanUrl;
  final String examsUrl;
  final String ecardPayeleUrl;
  final String ecardEleresultUrl;
  final String ecardElepaybillUrl;
  final String ecardPayconfirmUrl;
  final String ecardIndexUrl;
  final String ecardV5qrcodeUrl;
  final String ecardDodikechargeUrl;

  const SchoolSystemConfig({
    this.casLoginUrl =
        'https://ids.cqjtu.edu.cn/authserver/login?service=https%3A%2F%2Fjwgln.cqjtu.edu.cn%2Fjsxsd%2Fsso.jsp',
    this.scheduleUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/xskb/xskb_list.do',
    this.gradesUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/kscj/cjcx_list',
    this.gradeDetailUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/kscj/pscj_list.do',
    this.studentHomeUrl =
        'https://jwgln.cqjtu.edu.cn/jsxsd/framework/xsdPerson_cqjtdx.jsp',
    this.studyProgressUrl =
        'https://jwgln.cqjtu.edu.cn/jsxsd/xxwcqk/xxwcqk_idxOntx.do',
    this.studentExecutionPlanUrl =
        'https://jwgln.cqjtu.edu.cn/jsxsd/xxwcqk/xxwcqkOnkctx.do',
    this.examsUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/xsks/xsksap_list',
    this.ecardPayeleUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/payele',
    this.ecardEleresultUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/eleresult',
    this.ecardElepaybillUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/elepaybill',
    this.ecardPayconfirmUrl =
        'https://ecard.cqjtu.edu.cn/epay/h5/payconfirm.json',
    this.ecardIndexUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/index',
    this.ecardV5qrcodeUrl =
        'https://ecard.cqjtu.edu.cn/epay/h5/v5qrcode?codetype=O5',
    this.ecardDodikechargeUrl =
        'https://ecard.cqjtu.edu.cn/epay/h5/dodikecharge',
  });
}

// ---------------------------------------------------------------------------
// Manual Cookie Jar — per-domain cookie isolation
// ---------------------------------------------------------------------------

/// A cookie entry stored in [ManualCookieJar].
class _CookieEntry {
  final Cookie cookie;
  final String domain;
  final String path;
  final bool hostOnly;

  _CookieEntry(this.cookie, this.domain, this.path, this.hostOnly);
}

/// Per-domain cookie jar that properly isolates cookies by host.
///
/// [HttpClient]'s built-in jar leaks cookies across cross-domain redirects
/// during CAS login. This jar ensures each domain only gets its own cookies.
class ManualCookieJar {
  final Map<String, _CookieEntry> _store = {};

  void saveFromResponse(Uri uri, List<Cookie> cookies) {
    for (final cookie in cookies) {
      final rawDomain = cookie.domain;
      final hostOnly = rawDomain == null || rawDomain.isEmpty;
      final domain = (hostOnly ? uri.host : rawDomain)
          .replaceFirst(RegExp(r'^\.'), '')
          .toLowerCase();
      final path =
          (cookie.path == null || cookie.path!.isEmpty) ? '/' : cookie.path!;
      final key = '$domain|$path|${cookie.name}';

      if (cookie.expires != null && cookie.expires!.isBefore(DateTime.now())) {
        _store.remove(key);
      } else {
        _store[key] = _CookieEntry(cookie, domain, path, hostOnly);
      }
    }
  }

  List<Cookie> loadForRequest(Uri uri) {
    final host = uri.host.toLowerCase();
    final path = uri.path.isEmpty ? '/' : uri.path;
    final isHttps = uri.scheme == 'https';
    final now = DateTime.now();

    return _store.values
        .where((entry) {
          final cookie = entry.cookie;
          if (cookie.secure && !isHttps) return false;
          if (cookie.expires != null && cookie.expires!.isBefore(now))
            return false;

          final domainMatches = entry.hostOnly
              ? host == entry.domain
              : host == entry.domain || host.endsWith('.${entry.domain}');
          if (!domainMatches) return false;
          if (!path.startsWith(entry.path)) return false;

          return true;
        })
        .map((entry) => entry.cookie)
        .toList();
  }

  void saveFromCookieHeader(Uri uri, String cookieHeader) {
    final cookies = <Cookie>[];
    for (final part in cookieHeader.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final separator = trimmed.indexOf('=');
      if (separator <= 0) continue;

      final name = trimmed.substring(0, separator).trim();
      final value = trimmed.substring(separator + 1).trim();
      if (name.isEmpty || _isCookieAttribute(name)) continue;

      // `Cookie()` validates characters and throws on illegal ones. Without
      // this guard a single malformed pair would abort the whole import and
      // silently drop every remaining cookie — including JSESSIONID and the
      // WAF cookie, which only a WebView can mint.
      try {
        cookies.add(Cookie(name, value)..path = '/');
      } on FormatException {
        continue;
      }
    }
    saveFromResponse(uri, cookies);
  }

  String cookieHeaderFor(Uri uri) {
    return loadForRequest(
      uri,
    ).map((cookie) => '${cookie.name}=${cookie.value}').join('; ');
  }

  bool hasCookieForHost(String host, String name) {
    host = host.toLowerCase();
    final lowerName = name.toLowerCase();
    final now = DateTime.now();
    return _store.values.any(
      (entry) =>
          (entry.cookie.expires == null ||
              entry.cookie.expires!.isAfter(now)) &&
          entry.cookie.name.toLowerCase() == lowerName &&
          (host == entry.domain || host.endsWith('.${entry.domain}')),
    );
  }

  /// Whether the jar holds any non-expired cookie matching [host] (exact or subdomain).
  bool hasAnyCookieForHost(String host) {
    host = host.toLowerCase();
    final now = DateTime.now();
    return _store.values.any(
      (entry) =>
          (entry.cookie.expires == null ||
              entry.cookie.expires!.isAfter(now)) &&
          (host == entry.domain || host.endsWith('.${entry.domain}')),
    );
  }

  /// Whether the jar holds a valid academic system session cookie for [host].
  ///
  /// CQJTU uses Qingguo Educational Administration (青果系统) which sets
  /// `bzb_jsxsd` and `bzb_njw` as session cookies instead of standard `JSESSIONID`.
  bool hasJwgSessionCookieForHost(String host) {
    host = host.toLowerCase();
    return _store.values.any(
      (entry) =>
          _isJwgSessionCookieName(entry.cookie.name) &&
          (host == entry.domain || host.endsWith('.${entry.domain}')),
    );
  }

  void clear() => _store.clear();

  /// Clears only the academic system session cookies (e.g. JSESSIONID, bzb_jsxsd)
  /// while preserving CASTGC and WAF cookies.
  void clearJwgSessionCookies() {
    _store.removeWhere(
      (_, entry) => _isJwgSessionCookieName(entry.cookie.name),
    );
  }

  /// Drop the session/ticket-granting cookies that make CAS skip its login
  /// form, while keeping everything else.
  ///
  /// A leftover `CASTGC` makes `GET /authserver/login` single-sign-on straight
  /// through to the service instead of rendering the form, so no `execution`
  /// token is ever issued. Clearing the whole jar instead would also throw away
  /// the 瑞数 WAF cookie, which only a WebView can mint — so this is surgical.
  void clearAuthArtifacts() {
    const authCookieNames = {
      'castgc',
      'jsessionid',
      'session',
      'bzb_jsxsd',
      'bzb_njw',
      'route',
      'happyvoyage',
      'platformmultilingual',
    };
    _store.removeWhere(
      (_, entry) =>
          authCookieNames.contains(entry.cookie.name.toLowerCase()) ||
          entry.cookie.name.toLowerCase().startsWith('bzb_'),
    );
  }

  bool _isCookieAttribute(String name) {
    switch (name.toLowerCase()) {
      case 'path':
      case 'domain':
      case 'expires':
      case 'max-age':
      case 'samesite':
      case 'secure':
      case 'httponly':
        return true;
      default:
        return false;
    }
  }
}

/// Whether [name] identifies an academic-system session cookie.
///
/// Traditional Tomcat backends issue `JSESSIONID` or `SESSION`. CQJTU's
/// Qingguo Kingosoft system (青果教务系统) issues `bzb_jsxsd` and `bzb_njw`.
bool _isJwgSessionCookieName(String name) {
  final lower = name.toLowerCase();
  return lower == 'jsessionid' ||
      lower == 'session' ||
      lower.startsWith('bzb_') ||
      lower.contains('jsxsd');
}

// ---------------------------------------------------------------------------
// HTTP client wrapper with manual cookie + redirect handling
// ---------------------------------------------------------------------------

/// Statuses the 瑞数 WAF uses to serve its challenge instead of content.
const Set<int> _botChallengeStatuses = {412, 202};

/// Recognizes a 瑞数 (Ruishu) dynamic anti-bot challenge response.
///
/// The school placed `jwgln.cqjtu.edu.cn` behind this WAF. Every request —
/// even with no session — is answered with `412 Precondition Failed` and a
/// tiny HTML page whose obfuscated JavaScript must run in a real browser to
/// mint the access cookie. A plain HTTP client can never satisfy it, so the
/// challenge must be reported as itself instead of being parsed as if it were
/// real content.
///
/// Detection rests on the body markers, which were measured to be invariant
/// across deployments. The `server` header is NOT a reliable test: it is
/// deployment-configurable and observed as `rums/b`, `******`, and a
/// site-specific string on different installations, so it only ever acts as a
/// hint that strengthens an already anomalous status.
bool _isBotChallengeResponse(
  int statusCode,
  Map<String, String> headers,
  String body,
) {
  // Real school system content or large HTML is NEVER a bot challenge.
  if (body.contains('timetable') ||
      body.contains('kbcontent') ||
      body.contains('kbtable') ||
      body.contains('dataList') ||
      body.contains('xsMain') ||
      body.contains('framework') ||
      body.contains('所修门数') ||
      body.contains('平均学分绩点') ||
      body.contains('casLoginForm') ||
      body.length > 20000) {
    return false;
  }

  // Invariant across every observed deployment.
  final hasTsObject = body.contains(r'$_ts');
  final hasObfuscatedTag = body.contains("r='m'") || body.contains('r="m"');
  // Per-deployment random symbol names — extra weight only, never required.
  final hasSelfCall = body.contains(r'_$oK');
  final hasWindowIndex = body.contains(r'window[');

  final markers = (hasTsObject ? 1 : 0) +
      (hasObfuscatedTag ? 1 : 0) +
      (hasSelfCall ? 1 : 0) +
      (hasWindowIndex ? 1 : 0);

  final isChallengeStatus = _botChallengeStatuses.contains(statusCode);

  // Primary test: the challenge status paired with an invariant marker.
  if (isChallengeStatus && (hasTsObject || hasObfuscatedTag)) return true;

  // 412 is also a legitimate HTTP answer to a failed precondition, and 202 is
  // nominally a success. Beyond the marker test above, only a small HTML body
  // may be treated as a challenge.
  final looksLikeChallengePage = body.length < 10000 &&
      (headers['content-type']?.toLowerCase().contains('text/html') ?? false);

  // A bodyless challenge status (e.g. the WAF's answer to HEAD) plus the
  // vendor's default Server header is still decisive enough to act on.
  final serverHint = (headers['server']?.toLowerCase() ?? '').startsWith(
    'rums',
  );
  if (isChallengeStatus && serverHint) return true;

  // Some deployments answer 200 with the same challenge payload.
  if (serverHint && markers > 0 && looksLikeChallengePage) return true;

  // Both invariants together are decisive at any status.
  if (hasTsObject && hasObfuscatedTag && looksLikeChallengePage) return true;

  // Weakest path: only the per-deployment symbol names matched, so also require
  // the response to have the shape of a challenge page.
  return markers >= 3 && looksLikeChallengePage;
}

/// A raw HTTP response produced by [_SchoolHttpClient] or a fake transport.
///
/// Header names are normalized to lowercase so lookups are case-insensitive.
class SchoolHttpResponse {
  const SchoolHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
    this.cookies = const [],
  });

  final int statusCode;
  final Map<String, String> headers;
  final String body;
  final List<Cookie> cookies;

  String? headerValue(String name) => headers[name.toLowerCase()];
}

/// Pluggable transport for [_SchoolHttpClient].
///
/// Tests inject a fake to drive CAS/redirect/cookie flows offline; production
/// uses the default dart:io client.
typedef SchoolHttpTransport = Future<SchoolHttpResponse?> Function(
  String method,
  Uri uri, {
  Map<String, String>? headers,
  List<int>? body,
});

/// Wraps [HttpClient] with [ManualCookieJar] and manual redirect following.
///
/// CAS login involves cross-domain redirects (ids → jwgln). The built-in
/// auto-follow strips sensitive headers (Cookie) on cross-domain hops, so
/// we disable it and manage cookies + redirects ourselves.
class _SchoolHttpClient {
  _SchoolHttpClient({Duration? readTimeout, SchoolHttpTransport? transport})
      : _readTimeout = readTimeout ?? const Duration(seconds: 20),
        _transport = transport;

  final Duration _readTimeout;
  final SchoolHttpTransport? _transport;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15);
  final ManualCookieJar _jar = ManualCookieJar();

  /// Must stay identical to the WebViews' UA — see [campusWebUserAgent].
  static const String _ua = campusWebUserAgent;

  static String _redactUri(Uri uri) {
    const sensitiveKeys = {
      'password',
      'ticket',
      'token',
      'sessionid',
      'jsessionid',
      'cookies',
      'h-zove-token',
      'username',
      'account',
      'user',
      'xh',
    };
    if (!uri.hasQuery) return uri.toString();

    final redacted = <String, String>{};
    uri.queryParameters.forEach((key, value) {
      redacted[key] =
          sensitiveKeys.contains(key.toLowerCase()) ? '<redacted>' : value;
    });
    return uri.replace(queryParameters: redacted).toString();
  }

  static String _redactLocation(Uri currentUri, String? location) {
    if (location == null || location.isEmpty) return '';
    try {
      return _redactUri(currentUri.resolve(location));
    } catch (_) {
      return '<invalid-location>';
    }
  }

  /// Send a request with manual cookie attachment. Does NOT follow redirects.
  Future<SchoolHttpResponse> _send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    List<int>? body,
  }) async {
    final transport = _transport;
    if (transport != null) {
      final response = await transport(
        method,
        uri,
        headers: headers,
        body: body,
      );
      if (response != null) {
        _jar.saveFromResponse(uri, response.cookies);
        return response;
      }
    }

    final req = await _client.openUrl(method, uri);
    req.followRedirects = false;

    req.headers.set(HttpHeaders.userAgentHeader, _ua);
    req.headers.set(
      HttpHeaders.acceptHeader,
      'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    );
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'zh-CN,zh;q=0.9');

    headers?.forEach(req.headers.set);

    // Attach cookies for this domain only
    req.cookies.addAll(_jar.loadForRequest(uri));

    if (body != null) {
      req.add(body);
    }

    final res = await req.close().timeout(_readTimeout);
    _jar.saveFromResponse(uri, res.cookies);
    final bodyText =
        await res.transform(utf8.decoder).join().timeout(_readTimeout);
    final headerMap = <String, String>{};
    res.headers.forEach((name, values) {
      headerMap[name.toLowerCase()] = values.join(', ');
    });
    return SchoolHttpResponse(
      statusCode: res.statusCode,
      headers: headerMap,
      body: bodyText,
      cookies: res.cookies,
    );
  }

  /// GET with manual redirect following.
  ///
  /// Throws [BotChallengeFailure] when the WAF answers with its JS challenge,
  /// so callers can never parse a challenge page as if it were real content.
  /// Auth probes that classify the challenge themselves pass
  /// `allowChallenge: true`.
  Future<_HttpResponse> get(
    String url, {
    Map<String, String>? queryParams,
    int maxRedirects = 10,
    bool allowChallenge = false,
  }) async {
    final uri = _buildUri(url, queryParams);
    final res = await _followRedirects('GET', uri, maxRedirects: maxRedirects);
    final response = _HttpResponse(
      statusCode: res.statusCode,
      body: res.body,
      headers: res.headers,
    );
    if (!allowChallenge) _guardBotChallenge(uri, response);
    return response;
  }

  /// Raise [BotChallengeFailure] instead of returning challenge HTML.
  void _guardBotChallenge(Uri uri, _HttpResponse response) {
    if (!response.isBotChallenge) return;
    dev.log(
      '[HTTP] Bot challenge from ${uri.host}${uri.path} '
      '(status=${response.statusCode})',
      name: 'DirectSchool',
    );
    throw const BotChallengeFailure();
  }

  /// POST with manual redirect following.
  ///
  /// Throws [BotChallengeFailure] on a WAF challenge unless
  /// `allowChallenge: true`.
  Future<_HttpResponse> post(
    String url, {
    Map<String, String>? formBody,
    Map<String, String>? queryParams,
    Map<String, String>? extraHeaders,
    int maxRedirects = 10,
    bool allowChallenge = false,
  }) async {
    final uri = _buildUri(url, queryParams);
    final encoded = formBody?.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final bodyBytes = encoded != null ? utf8.encode(encoded) : null;

    final origin = '${uri.scheme}://${uri.host}${_portSegment(uri)}';
    final headers = <String, String>{
      HttpHeaders.contentTypeHeader: 'application/x-www-form-urlencoded',
      'Origin': origin,
      HttpHeaders.refererHeader: uri.toString(),
      ...?extraHeaders,
    };

    final res = await _followRedirects(
      'POST',
      uri,
      headers: headers,
      body: bodyBytes,
      maxRedirects: maxRedirects,
    );
    final response = _HttpResponse(
      statusCode: res.statusCode,
      body: res.body,
      headers: res.headers,
    );
    if (!allowChallenge) _guardBotChallenge(uri, response);
    return response;
  }

  /// Follow redirects manually, switching POST → GET on 301/302/303.
  Future<SchoolHttpResponse> _followRedirects(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    List<int>? body,
    int maxRedirects = 10,
  }) async {
    var currentMethod = method;
    var currentUri = uri;
    var currentBody = body;
    var currentHeaders = headers;

    for (var i = 0; i < maxRedirects; i++) {
      final res = await _send(
        currentMethod,
        currentUri,
        headers: currentHeaders,
        body: currentBody,
      );

      final status = res.statusCode;
      final location = res.headerValue('location');
      final isRedirect = status == 301 ||
          status == 302 ||
          status == 303 ||
          status == 307 ||
          status == 308;

      dev.log(
        '[HTTP] $currentMethod ${_redactUri(currentUri)} -> $status '
        'location=${_redactLocation(currentUri, location)} '
        'cookieCount=${_jar.loadForRequest(currentUri).length}',
        name: 'DirectSchool',
      );

      if (!isRedirect || location == null) {
        return res;
      }

      final nextUri = currentUri.resolve(location);

      // 301/302/303 → switch to GET and drop body
      if (status == 301 || status == 302 || status == 303) {
        currentMethod = 'GET';
        currentBody = null;
        currentHeaders = null;
      }

      currentUri = nextUri;
    }

    throw Exception('Too many redirects');
  }

  void clearCookies() => _jar.clear();

  /// Drop CAS session/ticket cookies but keep the WAF cookie.
  void clearAuthArtifacts() => _jar.clearAuthArtifacts();

  /// Drop academic system session cookies but keep CASTGC and WAF cookies.
  void clearJwgSessionCookies() => _jar.clearJwgSessionCookies();

  void importCookieHeader(String url, String cookieHeader) {
    final trimmed = cookieHeader.trim();
    if (trimmed.isEmpty) return;
    _jar.saveFromCookieHeader(Uri.parse(url), trimmed);
  }

  String exportCookieHeader(String url) {
    return _jar.cookieHeaderFor(Uri.parse(url));
  }

  /// Exposed for login success checking.
  ManualCookieJar get cookieJar => _jar;

  Uri _buildUri(String url, Map<String, String>? queryParams) {
    final uri = Uri.parse(url);
    if (queryParams == null || queryParams.isEmpty) return uri;
    final params = Map<String, String>.from(uri.queryParameters);
    params.addAll(queryParams);
    return uri.replace(queryParameters: params);
  }

  String _portSegment(Uri uri) {
    if (!uri.hasPort) return '';
    final isDefaultHttp = uri.scheme == 'http' && uri.port == 80;
    final isDefaultHttps = uri.scheme == 'https' && uri.port == 443;
    if (isDefaultHttp || isDefaultHttps) return '';
    return ':${uri.port}';
  }
}

class _HttpResponse {
  final int statusCode;
  final String body;
  final Map<String, String> headers;

  const _HttpResponse({
    required this.statusCode,
    required this.body,
    this.headers = const {},
  });

  /// True when this response is a 瑞数 anti-bot challenge rather than content.
  bool get isBotChallenge => _isBotChallengeResponse(statusCode, headers, body);
}

// ---------------------------------------------------------------------------
// AES/CBC/PKCS7 encryption for CAS password
// ---------------------------------------------------------------------------

/// Mirrors the Java PasswordEncryptor used by the Spring Boot backend.
///
/// The CAS login page provides a `pwdEncryptSalt` (16-char AES key).
/// The password is prefixed with 64 random characters, then encrypted
/// with AES/CBC/PKCS7 (Java's PKCS5Padding is equivalent to PKCS7).
class _CasPasswordEncryptor {
  static const String _chars =
      'ABCDEFGHJKMNPQRSTWXYZabcdefhijkmnprstwxyz2345678';

  static final Random _rng = Random.secure();

  /// Encrypt the plaintext password using the salt as AES key.
  static String encrypt(String password, String salt) {
    // 1. Prefix with 64 random chars
    final prefix = List.generate(
      64,
      (_) => _chars[_rng.nextInt(_chars.length)],
    ).join();
    final plaintext = prefix + password;

    // 2. Generate random 16-char IV (same charset as Java's PasswordEncryptor)
    final ivString = List.generate(
      16,
      (_) => _chars[_rng.nextInt(_chars.length)],
    ).join();
    final iv = utf8.encode(ivString);

    // 3. Convert salt to key bytes (must be exactly 16 bytes)
    final key = utf8.encode(salt);
    if (key.length != 16) {
      throw ArgumentError(
        'Salt must be exactly 16 characters, got ${key.length}',
      );
    }

    // 4. Encrypt with AES/CBC/PKCS7 using PaddedBlockCipherImpl
    final cipher = PaddedBlockCipherImpl(
      PKCS7Padding(),
      CBCBlockCipher(AESEngine()),
    );
    cipher.init(
      true,
      PaddedBlockCipherParameters(
        ParametersWithIV(
          KeyParameter(Uint8List.fromList(key)),
          Uint8List.fromList(iv),
        ),
        null,
      ),
    );

    final plainBytes = Uint8List.fromList(utf8.encode(plaintext));
    final encrypted = cipher.process(plainBytes);

    // 5. Return base64-encoded ciphertext
    return base64.encode(encrypted);
  }
}

// ---------------------------------------------------------------------------
// CAS authenticator
// ---------------------------------------------------------------------------

/// Handles the full CAS login flow against the school's IDP.
class _CasAuthenticator {
  _CasAuthenticator(this._httpClient, this._config);

  final _SchoolHttpClient _httpClient;
  final SchoolSystemConfig _config;

  /// Whether a password has been cached for re-login.
  String? _cachedPassword;

  /// Cache the password for operations that don't receive it (recharge, etc.).
  void cachePassword(String password) {
    _cachedPassword = password;
  }

  /// Try to renew the session using a live CASTGC ticket-granting cookie.
  ///
  /// Instead of wiping the session and performing a full password login,
  /// this visits CAS login with service URL. If the CASTGC cookie is valid,
  /// CAS will issue a new service ticket and redirect to the service, establishing
  /// a new session without user credentials or hitting rate limits.
  Future<bool> trySsoSessionRenewal() async {
    final hasCastgc =
        _httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC');
    if (!hasCastgc) return false;

    try {
      dev.log(
        '[_CasAuth] Attempting silent SSO session renewal via CASTGC',
        name: 'DirectSchool',
      );
      _httpClient.clearJwgSessionCookies();
      final res = await _httpClient.get(
        _config.casLoginUrl,
        allowChallenge: true,
      );
      if (res.isBotChallenge) return false;

      final hasServiceSession =
          _httpClient._jar.hasJwgSessionCookieForHost('jwgln.cqjtu.edu.cn');
      if ((hasServiceSession || _isAcademicSystemBody(res.body)) &&
          !res.body.contains('authserver/login') &&
          !_looksLikeCasLoginForm(res.body)) {
        dev.log(
          '[_CasAuth] Silent SSO session renewal succeeded',
          name: 'DirectSchool',
        );
        return true;
      }
    } catch (e) {
      dev.log(
        '[_CasAuth] Silent SSO session renewal failed: $e',
        name: 'DirectSchool',
      );
    }
    return false;
  }

  /// Query CAS whether [username] currently requires a slider or image captcha.
  Future<bool> checkNeedCaptcha(String username) async {
    try {
      final checkUri = Uri.parse(_config.casLoginUrl).resolve(
        'checkNeedCaptcha.htl',
      );
      final res = await _httpClient.get(
        checkUri.toString(),
        queryParams: {
          'username': username,
          '_': DateTime.now().millisecondsSinceEpoch.toString(),
        },
        allowChallenge: true,
      );
      if (res.statusCode != 200) return false;
      final trimmed = res.body.trim();
      if (trimmed.toLowerCase() == 'true') return true;
      if (trimmed.isEmpty) return false;
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final isNeed = decoded['isNeed'];
        if (isNeed == true ||
            isNeed == 1 ||
            isNeed?.toString().toLowerCase() == 'true') {
          return true;
        }
      }
      return false;
    } catch (e) {
      dev.log(
        '[_CasAuth] checkNeedCaptcha probe failed: $e',
        name: 'DirectSchool',
      );
      return false;
    }
  }

  /// Perform full CAS login. Returns the username on success.
  Future<String> login(String username, String password) async {
    dev.log(
      '[_CasAuth] Starting CAS login for ${_redactIdentifier(username)}',
      name: 'DirectSchool',
    );

    // Step 1: GET the CAS login page (preserving CASTGC in the jar)
    var loginPage = await _httpClient.get(
      _config.casLoginUrl,
      allowChallenge: true,
    );
    var html = loginPage.body;

    // Check if live CASTGC single-signed-on immediately to the academic system
    if (_isAcademicSystemBody(html)) {
      _cachedPassword = password;
      dev.log(
        '[_CasAuth] Instant SSO login successful for ${_redactIdentifier(username)} via live CASTGC',
        name: 'DirectSchool',
      );
      return username;
    }

    // Step 2: A WAF challenge means we never reached the IDP at all.
    if (loginPage.isBotChallenge) {
      dev.log(
        '[_CasAuth] Bot challenge served instead of the login page '
        '(status=${loginPage.statusCode})',
        name: 'DirectSchool',
      );
      throw const BotChallengeFailure();
    }

    // Step 3: Check for CAPTCHA requirement (only if server explicitly says so)
    if (_containsCaptcha(html)) {
      throw const CaptchaRequiredFailure();
    }

    // Step 4: Extract execution token and encryption salt
    var execution = _extractInputValue(html, 'execution');
    if (execution == null || execution.isEmpty) {
      // If live/stale cookies prevented the form from rendering, clear auth artifacts and retry once
      dev.log(
        '[_CasAuth] Form missing execution token, clearing auth artifacts and retrying GET',
        name: 'DirectSchool',
      );
      _httpClient.clearAuthArtifacts();
      loginPage = await _httpClient.get(
        _config.casLoginUrl,
        allowChallenge: true,
      );
      html = loginPage.body;
      execution = _extractInputValue(html, 'execution');
    }

    if (execution == null || execution.isEmpty) {
      dev.log(
        '[_CasAuth] No execution token found in login page '
        '(status=${loginPage.statusCode}, length=${html.length})',
        name: 'DirectSchool',
      );
      // Distinguish "the IDP changed its form" from "we were redirected away
      // from the form", which is a session problem, not a schema problem.
      if (!_looksLikeCasLoginForm(html)) {
        throw const SessionExpiredFailure(
          '未能取得统一认证登录表单，请重新登录',
        );
      }
      throw const SchoolSystemChangedFailure('登录页面缺少 execution 参数');
    }

    final salt = _extractPwdEncryptSalt(html);
    if (salt == null || salt.isEmpty) {
      dev.log(
        '[_CasAuth] No pwdEncryptSalt found in login page',
        name: 'DirectSchool',
      );
      throw const SchoolSystemChangedFailure('登录页面缺少加密盐值');
    }

    // Step 4.5: Check server-side slider/image captcha requirement before POSTing credentials
    if (await checkNeedCaptcha(username)) {
      dev.log(
        '[_CasAuth] checkNeedCaptcha reported verification required for ${_redactIdentifier(username)}',
        name: 'DirectSchool',
      );
      throw const CaptchaRequiredFailure('统一认证当前需要滑块或图形验证，请使用网页登录完成验证');
    }

    // Step 5: Encrypt password
    final encryptedPwd = _CasPasswordEncryptor.encrypt(password, salt);

    // Step 6: POST login form (allowChallenge so CASTGC minted before a 412 callback is preserved)
    final loginResult = await _httpClient.post(
      _config.casLoginUrl,
      formBody: {
        'username': username,
        'password': encryptedPwd,
        'execution': execution,
        '_eventId': 'submit',
        'cllt': 'userNameLogin',
        'dllt': 'generalLogin',
        'rememberMe': 'true',
        'rmShown': '1',
        'lt': '',
      },
      allowChallenge: true,
    );

    final resultBody = loginResult.body;

    // Step 7: Evaluate result — check for login error / password invalid
    if (_containsCaptcha(resultBody)) {
      throw const CaptchaRequiredFailure();
    }

    final extractedError = _extractLoginErrorMessage(resultBody);
    if (extractedError != null && extractedError.isNotEmpty) {
      dev.log(
        '[_CasAuth] Extracted login error: $extractedError',
        name: 'DirectSchool',
      );
      if (extractedError.contains('验证码') ||
          extractedError.contains('滑块') ||
          extractedError.contains('安全验证') ||
          extractedError.toLowerCase().contains('captcha')) {
        throw CaptchaRequiredFailure(extractedError);
      }
      throw AuthInvalidFailure(extractedError);
    }

    if (_isLoginError(resultBody)) {
      throw const AuthInvalidFailure('账号或密码错误，请重新输入');
    }

    final hasServiceSession =
        _httpClient._jar.hasJwgSessionCookieForHost('jwgln.cqjtu.edu.cn');

    // Credentials were accepted (CAS issued a ticket-granting cookie) but the
    // academic system never handed out a session, because the WAF intercepted
    // the SSO callback. Report the real cause: the password is fine, the
    // challenge is what blocks us, and only a WebView can clear it.
    if (loginResult.isBotChallenge) {
      final casAccepted =
          _httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC');
      dev.log(
        '[_CasAuth] Bot challenge on the SSO callback '
        '(status=${loginResult.statusCode}, casAccepted=$casAccepted)',
        name: 'DirectSchool',
      );
      if (casAccepted) {
        _cachedPassword = password;
      }
      throw const BotChallengeFailure();
    }

    // Check if we got a real academic-system session.
    //
    // A CASTGC on the IDP host alone is NOT success: it only proves CAS
    // accepted the credentials, not that the academic system issued a session.
    // Treating it as success used to mask a blocked SSO callback and surface
    // later as a bogus "missing execution parameter" error.
    if (hasServiceSession) {
      _cachedPassword = password;
      dev.log(
        '[_CasAuth] Login successful for ${_redactIdentifier(username)} '
        '(service session cookie found)',
        name: 'DirectSchool',
      );
      return username;
    }

    // Still on CAS page
    if (resultBody.contains('authserver/login') ||
        resultBody.contains('casLoginForm') ||
        _looksLikeCasLoginForm(resultBody)) {
      if (_containsCaptcha(resultBody)) {
        throw const CaptchaRequiredFailure();
      }
      throw const AuthInvalidFailure('账号或密码错误，请检查学号与密码');
    }

    // Fallback: check body for academic system content
    if (_isAcademicSystemBody(resultBody)) {
      _cachedPassword = password;
      dev.log(
        '[_CasAuth] Login successful for ${_redactIdentifier(username)} '
        '(body match)',
        name: 'DirectSchool',
      );
      return username;
    }

    if (_httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC')) {
      _cachedPassword = password;
      throw const SessionExpiredFailure(
        '统一认证已通过，但教务系统未下发会话，请使用网页登录完成验证',
      );
    }

    throw const NetworkFailure('登录失败，未能获取教务系统会话');
  }

  /// Login using a CAS ticket obtained from WebView SSO.
  /// The ticket is submitted to the CAS server's login endpoint
  /// with the service parameter to validate and create a session.
  Future<String> loginWithTicket(String username, String ticket) async {
    dev.log(
      '[_CasAuth] Logging in with ticket for ${_redactIdentifier(username)}',
      name: 'DirectSchool',
    );

    final result = await _httpClient.get(
      _config.casLoginUrl,
      queryParams: {'ticket': ticket},
      allowChallenge: true,
    );
    final resultBody = result.body;

    if (result.isBotChallenge) {
      dev.log(
        '[_CasAuth] Bot challenge during ticket login '
        '(status=${result.statusCode})',
        name: 'DirectSchool',
      );
      throw const BotChallengeFailure();
    }

    if (_httpClient._jar.hasJwgSessionCookieForHost('jwgln.cqjtu.edu.cn') ||
        _isAcademicSystemBody(resultBody)) {
      _cachedPassword = null; // No password cached for ticket login.
      dev.log(
        '[_CasAuth] Ticket login successful for ${_redactIdentifier(username)}',
        name: 'DirectSchool',
      );
      return username;
    }

    if (resultBody.contains('authserver/login') ||
        resultBody.contains('casLoginForm') ||
        _looksLikeCasLoginForm(resultBody)) {
      if (_containsCaptcha(resultBody)) {
        throw const CaptchaRequiredFailure();
      }
      if (_isLoginError(resultBody)) {
        throw const AuthInvalidFailure();
      }
      throw const AuthInvalidFailure('ticket 无效或已过期');
    }

    throw const NetworkFailure('ticket 登录失败，未能获取教务系统会话');
  }

  /// Re-login using cached password. Returns true on success.
  Future<bool> relogin(String username) async {
    if (_cachedPassword == null) return false;
    try {
      await login(username, _cachedPassword!);
      return true;
    } catch (e) {
      dev.log('[_CasAuth] Re-login failed: $e', name: 'DirectSchool');
      return false;
    }
  }

  /// Check if the current session is still valid by probing the schedule page.
  Future<bool> isSessionValid() async {
    try {
      final resp = await _httpClient.post(
        _config.scheduleUrl,
        formBody: {'xnxq01id': ''},
      );
      final body = resp.body;
      // A WAF challenge is not a session verdict — we never reached the app.
      if (resp.isBotChallenge) return false;
      // If we see valid academic schedule content, session is valid!
      if (body.contains('timetable') ||
          body.contains('kbcontent') ||
          body.contains('kbtable')) {
        return true;
      }
      if (body.length > 5000 &&
          (body.contains('jsxsd') || body.contains('教学管理系统'))) {
        return true;
      }
      // If we see the CAS login form, session is expired
      if (body.contains('casLoginForm') ||
          body.contains('pwdFromId') ||
          body.contains('pwdEncryptSalt')) {
        return false;
      }
      // If we see the CAS login page, session is expired
      if (body.contains('authserver/login')) return false;
      if (body.contains('jsxsd') || body.contains('timetable')) return true;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Ensure a valid session exists, performing login if needed.
  Future<void> ensureSession(String username, String password) async {
    if (await isSessionValid()) {
      _cachedPassword = password;
      return;
    }
    await login(username, password);
  }

  /// E-card SSO authorization: probe the e-card payele endpoint.
  /// Returns true if authorized.
  Future<bool> authEcard() async {
    try {
      final resp = await _httpClient.get(_config.ecardPayeleUrl);
      // If we land on the CAS IDP host, session is expired
      if (resp.body.contains('authserver/login') ||
          resp.body.contains('ids.cqjtu')) {
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// E-card authorization with retry.
  Future<bool> ensureEcardAuth(String username) async {
    for (int attempt = 0; attempt < 3; attempt++) {
      if (await authEcard()) return true;
      if (attempt < 2) {
        await Future.delayed(Duration(milliseconds: 500 + attempt * 500));
      }
    }
    return false;
  }

  // ---- HTML extraction helpers ----

  /// Extract the value of a hidden input by name or id.
  String? _extractInputValue(String html, String name) {
    final document = html_parser.parse(html);
    final element = document.querySelector('input[name="$name"]') ??
        document.querySelector('input#$name');
    return element?.attributes['value']?.trim();
  }

  /// Extract the pwdEncryptSalt from the login page.
  /// Can be in a hidden input or a JavaScript variable.
  String? _extractPwdEncryptSalt(String html) {
    // Pattern 1: Hidden input with id="pwdEncryptSalt"
    final inputPattern = RegExp(
      r"""<input[^>]*\s+id=["']pwdEncryptSalt["'][^>]*\s+value=["']([^"']+)["']""",
      caseSensitive: false,
    );
    final inputMatch = inputPattern.firstMatch(html);
    if (inputMatch != null) return inputMatch.group(1);

    // Pattern 2: var pwdEncryptSalt = "xxxx";
    final varPattern = RegExp(
      r"""pwdEncryptSalt\s*=\s*["']([^"']{16})["']""",
      caseSensitive: false,
    );
    final varMatch = varPattern.firstMatch(html);
    if (varMatch != null) return varMatch.group(1);

    return null;
  }

  /// Check if the login page requires a CAPTCHA by calling the check API.
  /// Returns true only if the server explicitly requires one.
  bool _containsCaptcha(String html) {
    if (html.contains('needCaptcha') &&
        (html.contains('needCaptcha = "1"') ||
            html.contains("needCaptcha = '1'") ||
            html.contains('needCaptcha=1') ||
            html.contains('"needCaptcha":true') ||
            html.contains('needCaptcha: true'))) {
      return true;
    }
    if (html.contains('captchaResponse') ||
        html.contains('captcha_code') ||
        html.contains('caja-captcha') ||
        html.contains('geetest') ||
        html.contains('aliyunCaptcha') ||
        html.contains('图形动态码') ||
        html.contains('图形验证码')) {
      return true;
    }
    return false;
  }

  bool _isLoginError(String html) {
    final lower = html.toLowerCase();
    return lower.contains('账号或密码错误') ||
        lower.contains('用户名或密码错误') ||
        lower.contains('密码不正确') ||
        lower.contains('密码错误') ||
        lower.contains('密码不匹配') ||
        lower.contains('账号不存在') ||
        lower.contains('用户不存在') ||
        lower.contains('无效凭据') ||
        lower.contains('无效的凭据') ||
        lower.contains('身份认证失败') ||
        lower.contains('password error') ||
        lower.contains('bad credentials') ||
        lower.contains('invalid credentials') ||
        lower.contains('锁定') ||
        lower.contains('冻结') ||
        lower.contains('已被禁用') ||
        lower.contains('account locked') ||
        lower.contains('account disabled');
  }

  String? _extractLoginErrorMessage(String html) {
    final document = html_parser.parse(html);
    final candidates = document.querySelectorAll(
      '#showErrorTip, #msg, #error, .error_tip, .err_msg, .error-message',
    );
    for (final element in candidates) {
      final text = element.text.trim();
      if (text.isNotEmpty) {
        return text;
      }
    }

    final matches = RegExp(
      'id=["\']showErrorTip["\'][^>]*>(.*?)</span>',
      caseSensitive: false,
      dotAll: true,
    ).allMatches(html);
    for (final match in matches) {
      final raw = match.group(1)?.replaceAll(RegExp(r'<[^>]*>'), '').trim();
      if (raw != null && raw.isNotEmpty) return raw;
    }

    return null;
  }

  bool _isAcademicSystemBody(String html) {
    if (html.contains('authserver/login') ||
        html.contains('casLoginForm') ||
        html.contains('pwdFromId') ||
        html.contains('pwdEncryptSalt') ||
        _looksLikeCasLoginForm(html)) {
      return false;
    }
    return html.contains('timetable') ||
        html.contains('kbcontent') ||
        html.contains('xsMain') ||
        html.contains('framework') ||
        (html.contains('jsxsd') && html.contains('教学管理系统'));
  }

  /// Whether this body really is the IDP's credential form.
  ///
  /// Used to tell a genuine schema change ("the form is here but the token
  /// field is gone") apart from being redirected away from the form entirely.
  bool _looksLikeCasLoginForm(String html) {
    return html.contains('casLoginForm') ||
        html.contains('pwdFromId') ||
        html.contains('pwdEncryptSalt') ||
        html.contains('passwordEncrypt') ||
        html.contains('name="username"');
  }
}

// ---------------------------------------------------------------------------
// HTML parsers
// ---------------------------------------------------------------------------

typedef _ScheduleParser = ScheduleParser;

/// Parses the timetable HTML from the 强智 educational administration system.
class ScheduleParser {
  /// Parse the timetable HTML and return courses + remark.

  static ({List<Course> courses, String remark}) parse(String html) {
    final courses = <Course>[];
    final document = html_parser.parse(html);
    final remark = _parseRemark(document);

    dev.log(
      '[_ScheduleParser] HTML len=${html.length} '
      'timetable=${html.contains('timetable')} '
      'kbcontent=${html.contains('kbcontent')} '
      'authserver=${html.contains('authserver/login')}',
      name: 'DirectSchool',
    );

    final table = document.getElementById('timetable');
    if (table == null) {
      dev.log('[_ScheduleParser] No #timetable found', name: 'DirectSchool');
      if (html.contains(r'$_ts') ||
          html.contains("r='m'") ||
          html.contains('r="m"') ||
          _isBotChallengeResponse(200, const <String, String>{}, html)) {
        throw const BotChallengeFailure('教务系统开启了人机验证，请使用网页登录完成验证');
      }
      if (html.contains('authserver/login') ||
          html.contains('casLoginForm') ||
          html.contains('请重新登录') ||
          html.contains('会话超时') ||
          html.contains('未登录') ||
          html.contains('pwdEncryptSalt')) {
        throw const SessionExpiredFailure('教务会话已过期，请重新登录');
      }
      if (html.contains('验证码') || html.contains('captcha')) {
        throw const CaptchaRequiredFailure('教务系统需要安全验证');
      }
      throw const SchoolSystemChangedFailure('未在响应中找到课程表结构(#timetable)');
    }

    final rows = table.querySelectorAll('tr');
    for (int r = 1; r < rows.length; r++) {
      final cells = rows[r].querySelectorAll('td');

      for (int c = 0; c < cells.length; c++) {
        final kbContent = cells[c].querySelector('div.kbcontent');
        if (kbContent == null) continue;

        Course? currentCourse;
        for (final font in kbContent.querySelectorAll('font')) {
          final fontText = font.text.trim();
          if (fontText.isEmpty) continue;

          if (!font.attributes.containsKey('title') &&
              !font.attributes.containsKey('name')) {
            if (currentCourse != null && currentCourse.name.isNotEmpty) {
              courses.add(currentCourse);
            }
            currentCourse = Course(
              name: fontText,
              teacher: '',
              timeStr: '',
              classroom: '',
              dayOfWeek: c + 1,
              timeSlot: r,
              weekList: [],
            );
          } else {
            if (currentCourse == null) continue;

            final title = font.attributes['title'] ?? '';
            switch (title) {
              case '教师':
                currentCourse = currentCourse.copyWith(teacher: fontText);
                break;
              case '周次(节次)':
                currentCourse = currentCourse.copyWith(timeStr: fontText);
                // Parse week list and slots from timeStr
                final parsed = _parseTimeStr(fontText);
                currentCourse = currentCourse.copyWith(
                  weekList: parsed.weekList,
                  timeSlot: parsed.startSlot,
                  endTimeSlot: parsed.endSlot,
                );
                break;
              case '教室':
                currentCourse = currentCourse.copyWith(classroom: fontText);
                break;
            }
          }
        }

        // Finalize the last course in this cell
        if (currentCourse != null && currentCourse.name.isNotEmpty) {
          courses.add(currentCourse);
        }
      }
    }

    final deduplicated = deduplicateCourses(courses);

    dev.log(
      '[_ScheduleParser] Parsed ${deduplicated.length} courses '
      '(raw=${courses.length}), remark length=${remark.length}',
      name: 'DirectSchool',
    );
    return (courses: deduplicated, remark: remark);
  }

  /// Parse the remark row from the timetable.
  static String _parseRemark(dom.Document document) {
    final table = document.getElementById('timetable');
    if (table == null) return '';

    for (final row in table.querySelectorAll('tr')) {
      final th = row.querySelector('th');
      if (th == null || !th.text.contains('备注')) continue;
      return row.querySelector('td')?.text.trim() ?? '';
    }

    return '';
  }

  /// Parse a time string like "5(周)[09-10节]" or "10-16(单周)[09-10节]".
  static _ParsedTimeStr _parseTimeStr(String timeStr) {
    if (timeStr.isEmpty) {
      return _ParsedTimeStr(weekList: [], startSlot: 1, endSlot: 1);
    }

    // Extract slot info, tolerating any number of segments inside the
    // brackets. 教务 uses at least three shapes in the wild:
    //   [05节]          一节课
    //   [09-10节]       两节连堂
    //   [03-04-05节]    三节连堂（机房/实验课常见）
    //   [06-07-08-09节] 四节连堂
    // Older code only matched the first two, so 3+ segment blocks silently
    // collapsed to slot 1 (a 19:00 三连堂 showed up as an 08:20 single class).
    var startSlot = 1;
    var endSlot = 1;

    final bracketMatch = RegExp(r'\[([\d\s-]+)节\]').firstMatch(timeStr);
    if (bracketMatch != null) {
      final slots = (bracketMatch.group(1) ?? '')
          .split('-')
          .map((part) => int.tryParse(part.trim()))
          .whereType<int>()
          .toList();
      if (slots.isNotEmpty) {
        startSlot = slots.first.clamp(1, 13);
        endSlot = slots.last.clamp(startSlot, 13);
      }
    }

    // Extract week info
    final weekList = <int>[];

    // Split on '(' to separate week portion from type portion
    final parenIndex = timeStr.indexOf('(');
    if (parenIndex < 0)
      return _ParsedTimeStr(
        weekList: weekList,
        startSlot: startSlot,
        endSlot: endSlot,
      );

    final weekPart = timeStr.substring(0, parenIndex).trim();
    final typePart = timeStr.substring(parenIndex + 1);

    // Determine odd/even filter
    bool? oddOnly;
    bool? evenOnly;
    if (typePart.contains('单周')) oddOnly = true;
    if (typePart.contains('双周')) evenOnly = true;

    // Parse week segments (comma-separated)
    final segments = weekPart.split(',');
    for (final segment in segments) {
      final trimmed = segment.trim();
      if (trimmed.isEmpty) continue;

      final rangeParts = trimmed.split('-');
      if (rangeParts.length == 2) {
        final start = int.tryParse(rangeParts[0].trim());
        final end = int.tryParse(rangeParts[1].trim());
        if (start != null && end != null && start <= end) {
          for (var w = start; w <= end; w++) {
            if (oddOnly == true && w % 2 == 0) continue;
            if (evenOnly == true && w % 2 != 0) continue;
            weekList.add(w);
          }
        }
      } else {
        final week = int.tryParse(trimmed);
        if (week != null) {
          if (oddOnly == true && week % 2 == 0) continue;
          if (evenOnly == true && week % 2 != 0) continue;
          weekList.add(week);
        }
      }
    }

    final uniqueWeeks = weekList.toSet().toList()..sort();
    return _ParsedTimeStr(
      weekList: uniqueWeeks,
      startSlot: startSlot,
      endSlot: endSlot,
    );
  }
}

class _ParsedTimeStr {
  final List<int> weekList;
  final int startSlot;
  final int endSlot;

  const _ParsedTimeStr({
    required this.weekList,
    required this.startSlot,
    required this.endSlot,
  });
}

// ---------------------------------------------------------------------------
// Grade parser
// ---------------------------------------------------------------------------

/// Parses the grade page HTML from the 强智 system.
class _GradeParser {
  static ({Map<String, String> summary, List<Grade> grades}) parse(
    String html,
  ) {
    final summary = _parseSummary(html);
    final grades = _parseGradeList(html);
    return (summary: summary, grades: grades);
  }

  /// Extract summary fields from page text via regex.
  static Map<String, String> _parseSummary(String html) {
    final document = html_parser.parse(html);
    final text = document.documentElement?.text ?? document.body?.text ?? '';

    return {
      'totalCourses': _extractMatch(text, r'所修门数[：:](\d+)'),
      'totalCredits': _extractMatch(text, r'所修总学分[：:]([\d.]+)'),
      'gpa': _extractMatch(text, r'平均学分绩点[：:]([\d.]+)'),
      'avgScore': _extractMatch(text, r'平均成绩[：:]([\d.]+)'),
      'classRank': _extractMatch(text, r'绩点班级排名[：:](\d+)'),
      'majorRank': _extractMatch(text, r'绩点专业排名[：:](\d+)'),
    };
  }

  /// Extract the grade list from <table id="dataList">.
  static List<Grade> _parseGradeList(String html) {
    final grades = <Grade>[];
    final document = html_parser.parse(html);
    final table =
        document.getElementById('dataList') ?? document.querySelector('table');

    if (table == null) return grades;

    final rows = table.querySelectorAll('tr');
    if (rows.length < 2) return grades;

    final headerCells =
        rows.first.querySelectorAll('th,td').map((c) => c.text.trim()).toList();
    final attrIdx = headerCells.indexOf('课程属性');
    final natureIdx = headerCells.indexOf('课程性质');
    final nameIdx = headerCells.indexOf('课程名称');
    final codeIdx = headerCells.indexOf('课程编号');
    final scoreIdx = headerCells.indexOf('成绩');
    final creditIdx = headerCells.indexOf('学分');
    final pointIdx = headerCells.indexOf('绩点');
    final semIdx = headerCells.indexOf('开课学期');

    for (int i = 1; i < rows.length; i++) {
      final cellElements = rows[i].querySelectorAll('td');
      final cells = cellElements.map((cell) => cell.text.trim()).toList();
      if (cells.length < 5) continue;
      final detailParams = _parseDetailParams(
        cellElements.length > 4 ? cellElements[4] : null,
      );

      final semester = semIdx >= 0 && semIdx < cells.length
          ? cells[semIdx]
          : (cells.length > 1 ? cells[1] : '');
      final courseCode = codeIdx >= 0 && codeIdx < cells.length
          ? cells[codeIdx]
          : (cells.length > 2 ? cells[2] : '');
      final courseName = nameIdx >= 0 && nameIdx < cells.length
          ? cells[nameIdx]
          : (cells.length > 3 ? cells[3] : '');
      final score = scoreIdx >= 0 && scoreIdx < cells.length
          ? cells[scoreIdx]
          : (cells.length > 4 ? cells[4] : '-');
      final credits = creditIdx >= 0 && creditIdx < cells.length
          ? cells[creditIdx]
          : (cells.length > 6 ? cells[6] : '-');
      final gradePoint = pointIdx >= 0 && pointIdx < cells.length
          ? cells[pointIdx]
          : (cells.length > 8 ? cells[8] : '-');
      final courseAttribute = attrIdx >= 0 && attrIdx < cells.length
          ? cells[attrIdx]
          : (cells.length > 12 ? cells[12] : '');
      final courseNature = natureIdx >= 0 && natureIdx < cells.length
          ? cells[natureIdx]
          : (cells.length > 13 ? cells[13] : '');

      grades.add(
        Grade(
          semester: semester,
          courseCode: courseCode,
          courseName: courseName,
          score: score,
          credits: credits,
          gradePoint: gradePoint,
          courseAttribute: courseAttribute,
          courseNature: courseNature,
          studentId: detailParams?['xs0101id'] ?? '',
          teachingClassId: detailParams?['jx0404id'] ?? '',
          gradeRecordId: detailParams?['cj0708id'] ?? '',
        ),
      );
    }

    return grades;
  }

  static Map<String, String>? _parseDetailParams(dom.Element? scoreCell) {
    if (scoreCell == null) return null;
    final href = scoreCell.querySelector('a[href]')?.attributes['href'];
    if (href == null || href.trim().isEmpty) return null;
    final raw = href.trim().replaceAll('&amp;', '&');

    final uri = Uri.tryParse(raw);
    if (uri != null && uri.query.isNotEmpty) {
      return uri.queryParameters;
    }

    final match = RegExp(
      r"""pscj_list\.do\?([^'")\s]+)""",
      caseSensitive: false,
    ).firstMatch(raw);
    final query = match?.group(1);
    if (query == null || query.isEmpty) return null;
    return Uri.splitQueryString(query);
  }

  static GradeDetail parseDetail(String html) {
    final document = html_parser.parse(html);
    final table =
        document.getElementById('dataList') ?? document.querySelector('table');
    if (table == null) return const GradeDetail(items: [], totalScore: '');

    final rows = table.querySelectorAll('tr');
    if (rows.length < 2) return const GradeDetail(items: [], totalScore: '');

    final headers = rows.first
        .querySelectorAll('th,td')
        .map((cell) => cell.text.trim())
        .toList();
    final values =
        rows[1].querySelectorAll('td').map((cell) => cell.text.trim()).toList();
    if (headers.isEmpty || values.isEmpty) {
      return const GradeDetail(items: [], totalScore: '');
    }

    final valueByHeader = <String, String>{};
    for (var i = 0; i < headers.length && i < values.length; i++) {
      valueByHeader[headers[i]] = values[i];
    }

    final items = <GradeDetailItem>[];
    for (var i = 0; i < headers.length; i++) {
      final header = headers[i];
      if (header.isEmpty || header == '序号' || header == '总成绩') continue;
      if (header.contains('比例')) continue;

      final score = valueByHeader[header]?.trim() ?? '';
      final ratio = valueByHeader['$header比例']?.trim() ?? '';
      if (score.isEmpty && ratio.isEmpty) continue;
      items.add(GradeDetailItem(name: header, score: score, ratio: ratio));
    }

    return GradeDetail(
      items: items,
      totalScore: valueByHeader['总成绩']?.trim() ?? '',
    );
  }

  static String _extractMatch(String text, String pattern) {
    final re = RegExp(pattern);
    final match = re.firstMatch(text);
    return match?.group(1) ?? '-';
  }
}

/// Parses the required-credit ledger displayed on the academic system home.
///
/// The home page is the authoritative source for a student's graduation
/// requirements. The execution-plan report can omit school-elective rules for
/// some programmes, so it remains only as a per-category fallback.
class StudyProgressDashboardParser {
  static const _labelsByCategory = <String, String>{
    'compulsory': '应修必修',
    'elective': '应修选修',
    'schoolElective': '应修校选',
  };

  static Map<String, double> parseRequiredCredits(String html) {
    if (html.trim().isEmpty) return const {};

    final document = html_parser.parse(html);
    final result = <String, double>{};
    for (final entry in _labelsByCategory.entries) {
      final credit = _findCredit(document, entry.value);
      if (credit != null) result[entry.key] = credit;
    }
    return result;
  }

  static double? _findCredit(dom.Document document, String label) {
    final candidates = document
        .querySelectorAll('*')
        .where((element) => _normalize(element.text).contains(label))
        .toList()
      ..sort(
        (left, right) => _normalize(
          left.text,
        ).length.compareTo(_normalize(right.text).length),
      );

    for (final element in candidates) {
      var container = element;
      for (var depth = 0; depth < 4; depth++) {
        final text = _normalize(container.text);
        if (!_containsOtherRequiredCreditLabel(text, label)) {
          final credit = _creditAfterLabel(text, label);
          if (credit != null) return credit;
        }

        final parent = container.parent;
        if (parent == null) break;
        container = parent;
      }
    }

    return null;
  }

  static bool _containsOtherRequiredCreditLabel(String text, String label) =>
      _labelsByCategory.values.any(
        (otherLabel) => otherLabel != label && text.contains(otherLabel),
      );

  static String _normalize(String value) =>
      value.replaceAll(RegExp(r'\s+'), ' ').trim();

  static double? _creditAfterLabel(String text, String label) {
    final labelIndex = text.indexOf(label);
    if (labelIndex < 0) return null;

    final valueStart = labelIndex + label.length;
    var valueEnd = text.length;
    for (final otherLabel in _labelsByCategory.values) {
      if (otherLabel == label) continue;
      final nextIndex = text.indexOf(otherLabel, valueStart);
      if (nextIndex >= 0 && nextIndex < valueEnd) valueEnd = nextIndex;
    }

    final numbers = RegExp(r'\d+(?:\.\d+)?')
        .allMatches(text.substring(valueStart, valueEnd))
        .map((match) => double.tryParse(match.group(0)!))
        .whereType<double>()
        .toList(growable: false);
    if (numbers.isEmpty) return null;

    // The home card renders, for example, "应修必修 49% 157.5分".
    return numbers.last;
  }
}

class _StudyProgressParser {
  static Map<String, String> parseIndexForm(String html) {
    final document = html_parser.parse(html);
    final form = document.querySelector('form');
    if (form == null) return const {};

    final values = <String, String>{};
    for (final input in form.querySelectorAll('input[name]')) {
      final name = input.attributes['name']?.trim() ?? '';
      if (name.isEmpty) continue;
      values[name] = input.attributes['value']?.trim() ?? '';
    }
    return values;
  }

  static StudyProgressData parseReportHtml(
    String html, {
    required String currentSemester,
    Map<String, double> requiredCreditsByCategory = const {},
  }) {
    final document = html_parser.parse(html);
    final summaryTable = _findStudyProgressTable(document, '课程体系');
    final courseTable = _findStudyProgressTable(document, '修读学期');
    if (summaryTable == null || courseTable == null) {
      return StudyProgressData(
        groups: const [],
        currentSemester: currentSemester,
        currentSemesterCourses: const [],
        requiredCreditsByCategory: requiredCreditsByCategory,
      );
    }

    final summaryByKey = _parseSummaryTable(summaryTable);
    final coursesByKey = _parseCourseTable(courseTable);
    final groups = <StudyProgressGroup>[];

    final orderedKeys = <String>[
      ...summaryByKey.keys,
      ...coursesByKey.keys.where((key) => !summaryByKey.containsKey(key)),
    ];

    for (final key in orderedKeys) {
      final summary = summaryByKey[key];
      final courses =
          coursesByKey[key]?.courses ?? const <StudyProgressCourse>[];
      final meta = summary?.meta ??
          coursesByKey[key]?.meta ??
          _StudyProgressGroupMeta.empty();
      groups.add(
        StudyProgressGroup(
          id: key,
          title: meta.displayTitle,
          creditCategory: meta.creditCategory,
          requiredCredits: summary?.requiredCredits ?? '',
          earnedCredits: summary?.earnedCredits ?? '',
          remainingCredits: summary?.remainingCredits ?? '',
          completionRate: '',
          courses: courses,
        ),
      );
    }

    return StudyProgressData(
      groups: groups,
      currentSemester: currentSemester,
      currentSemesterCourses: const [],
      requiredCreditsByCategory: requiredCreditsByCategory,
    );
  }

  static dom.Element? _findStudyProgressTable(
    dom.Document document,
    String marker,
  ) {
    for (final table in document.querySelectorAll('table')) {
      final text = table.text.replaceAll(RegExp(r'\s+'), '');
      if (text.contains(marker)) return table;
    }
    return null;
  }

  static Map<String, _StudyProgressSummary> _parseSummaryTable(
    dom.Element table,
  ) {
    final result = <String, _StudyProgressSummary>{};
    final rows = table.querySelectorAll('tr');

    for (var i = 1; i < rows.length; i++) {
      final cells = rows[i].querySelectorAll('td,th');
      if (cells.length < 5) continue;
      final rawTitle = cells[0].text.trim();
      if (rawTitle.isEmpty || rawTitle == '总计') continue;
      final meta = _parseStudyGroupMeta(rawTitle);
      if (meta.key.isEmpty) continue;

      final current = result[meta.key];
      result[meta.key] = _StudyProgressSummary(
        meta: meta,
        requiredCredits: _sumTexts(current?.requiredCredits, cells[1].text),
        earnedCredits: _sumTexts(current?.earnedCredits, cells[2].text),
        remainingCredits: _sumTexts(current?.remainingCredits, cells[4].text),
      );
    }

    return result;
  }

  static Map<String, _StudyProgressCourseBucket> _parseCourseTable(
    dom.Element table,
  ) {
    final result = <String, _StudyProgressCourseBucket>{};
    var currentGroup = _StudyProgressGroupMeta.empty();
    final rows = table.querySelectorAll('tr');

    for (var i = 1; i < rows.length; i++) {
      final cells = rows[i].querySelectorAll('td,th');
      if (cells.isEmpty) continue;

      final texts = cells.map((cell) => cell.text.trim()).toList();
      final nonEmpty = texts.where((text) => text.isNotEmpty).toList();
      if (nonEmpty.isEmpty) continue;

      if (cells.length == 1 || (cells.length > 1 && nonEmpty.length == 1)) {
        currentGroup = _parseStudyGroupMeta(nonEmpty.first);
        result.putIfAbsent(
          currentGroup.key,
          () => _StudyProgressCourseBucket(meta: currentGroup),
        );
        continue;
      }

      if (cells.length < 10 || currentGroup.key.isEmpty) continue;

      result
          .putIfAbsent(
            currentGroup.key,
            () => _StudyProgressCourseBucket(meta: currentGroup),
          )
          .courses
          .add(
            StudyProgressCourse(
              semester: texts[0],
              code: texts[1],
              name: texts[2],
              credits: texts[3],
              attribute: texts[4],
              nature: texts[5],
              status: texts[6],
              score: texts[7],
              remark: texts[8],
              isDegreeCourse: texts[9],
            ),
          );
    }

    return result;
  }

  static _StudyProgressGroupMeta _parseStudyGroupMeta(String rawTitle) {
    final text = rawTitle.trim();
    if (text.isEmpty) return _StudyProgressGroupMeta.empty();

    final right = text.contains('_') ? text.split('_').last.trim() : text;
    final match = RegExp(r'^(.*?)(?:\((必修|选修|校选)\))?$').firstMatch(right);
    final baseTitle = (match?.group(1) ?? right).trim().replaceAll(
          RegExp(r'\s+'),
          ' ',
        );
    final creditCategory = (match?.group(2) ?? '').trim();
    final displayTitle =
        creditCategory.isEmpty ? baseTitle : '$baseTitle（$creditCategory）';
    final key =
        creditCategory.isEmpty ? baseTitle : '$baseTitle::$creditCategory';

    return _StudyProgressGroupMeta(
      key: key,
      baseTitle: baseTitle,
      displayTitle: displayTitle,
      creditCategory: creditCategory,
    );
  }

  static String _sumTexts(String? current, String next) {
    final currentValue = double.tryParse((current ?? '').trim());
    final nextValue = double.tryParse(next.trim());
    if (currentValue == null && nextValue == null) return next.trim();
    if (currentValue == null) return nextValue!.toStringAsFixed(1);
    if (nextValue == null) return current!;
    return (currentValue + nextValue).toStringAsFixed(1);
  }
}

class _StudyProgressSummary {
  const _StudyProgressSummary({
    required this.meta,
    required this.requiredCredits,
    required this.earnedCredits,
    required this.remainingCredits,
  });

  final _StudyProgressGroupMeta meta;
  final String requiredCredits;
  final String earnedCredits;
  final String remainingCredits;
}

class _StudyProgressGroupMeta {
  const _StudyProgressGroupMeta({
    required this.key,
    required this.baseTitle,
    required this.displayTitle,
    required this.creditCategory,
  });

  const _StudyProgressGroupMeta.empty()
      : key = '',
        baseTitle = '',
        displayTitle = '',
        creditCategory = '';

  final String key;
  final String baseTitle;
  final String displayTitle;
  final String creditCategory;
}

class _StudyProgressCourseBucket {
  _StudyProgressCourseBucket({
    required this.meta,
    List<StudyProgressCourse>? courses,
  }) : courses = courses ?? <StudyProgressCourse>[];

  final _StudyProgressGroupMeta meta;
  final List<StudyProgressCourse> courses;
}

// ---------------------------------------------------------------------------
// Exam parser
// ---------------------------------------------------------------------------

/// Parses the exam page HTML from the 强智 system.
class _ExamParser {
  static List<Exam> parse(String html) {
    final exams = <Exam>[];
    final document = html_parser.parse(html);
    final table = document.getElementById('dataList');

    if (table == null) return exams;

    final rows = table.querySelectorAll('tr');
    for (int i = 1; i < rows.length; i++) {
      final cells = rows[i]
          .querySelectorAll('td')
          .map((cell) => cell.text.trim())
          .toList();
      if (cells.length == 1 && cells.first.contains('未查询到数据')) break;
      if (cells.length < 12) continue;

      exams.add(
        Exam(
          campus: cells.length > 2 ? cells[2] : '',
          courseName: cells.length > 5 ? cells[5] : '',
          teacher: cells.length > 6 ? cells[6] : '',
          examTime: cells.length > 7 ? cells[7] : '',
          examRoom: cells.length > 8 ? cells[8] : '',
          seatNumber: cells.length > 9 ? cells[9] : '-',
          ticketNumber: cells.length > 10 ? cells[10] : '-',
        ),
      );
    }

    return exams;
  }
}

// ---------------------------------------------------------------------------
// E-card page parsers
// ---------------------------------------------------------------------------

/// Parses e-card system HTML pages.
class _EcardParser {
  /// Extract electricity balance from the eleresult page.
  /// Looks for a label with text "剩余电量" and reads the sibling value.
  static String parseElecBalance(String html) {
    final document = html_parser.parse(html);
    dom.Element? label;
    for (final item in document.querySelectorAll('label.weui-label')) {
      if (item.text.contains('剩余电量')) {
        label = item;
        break;
      }
    }
    if (label == null) return '查询失败';

    final siblingValue = label.parent?.nextElementSibling?.text.trim();
    final siblingNumber = _numbersOnly(siblingValue ?? '');
    if (siblingNumber.isNotEmpty) return siblingNumber;

    final fallback = _extractNumberNearAnyKeyword(html, const ['剩余电量', '电量']);
    return fallback ?? '查询失败';
  }

  /// Extract campus card balance from the index page.
  /// Looks for <p> containing "账户余额" and reads the sibling value.
  static String parseCampusCardBalance(String html) {
    final document = html_parser.parse(html);
    for (final p in document.querySelectorAll('p')) {
      if (!p.text.contains('账户余额')) continue;
      final siblingValue = _numbersOnly(
        p.parent?.nextElementSibling?.text.trim() ?? '',
      );
      if (siblingValue.isNotEmpty) return siblingValue;
    }

    final fallback = _extractNumberNearAnyKeyword(html, const ['账户余额', '余额']);
    return fallback ?? '查询失败';
  }

  static String _numbersOnly(String value) {
    final normalized = value.replaceAll('－', '-');
    final match = RegExp(r'(-?)\s*(\d+(?:\.\d+)?)').firstMatch(normalized);
    if (match == null) return '';
    final sign = match.group(1) ?? '';
    final number = match.group(2) ?? '';
    return '$sign$number';
  }

  static String? _extractNumberNearAnyKeyword(
    String html,
    List<String> keywords,
  ) {
    for (final keyword in keywords) {
      final index = html.indexOf(keyword);
      if (index < 0) continue;
      final end = (index + 900).clamp(0, html.length);
      final window = html.substring(index, end);
      final text =
          _stripTags(_decodeBasicHtmlEntities(window)).replaceAll('－', '-');
      final match = RegExp(
        r'(-?)\s*(\d+(?:\.\d+)?)',
      ).firstMatch(text);
      if (match != null) {
        final sign = match.group(1) ?? '';
        final number = match.group(2) ?? '';
        return '$sign$number';
      }
    }
    return null;
  }

  static String _stripTags(String html) {
    return html.replaceAll(RegExp(r'<[^>]*>', dotAll: true), ' ');
  }

  static String _decodeBasicHtmlEntities(String html) {
    return html
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'");
  }

  /// Extract billno and refno from the elepaybill page.
  static ({String billno, String refno, String csrfToken, String csrfHeader})?
      parseRechargePage(String html) {
    final billno = _extractInputValue(html, 'billno');
    final refno = _extractInputValue(html, 'refno');
    if (billno == null || refno == null) return null;

    final csrfToken = _extractMetaContent(html, '_csrf');
    final csrfHeader = _extractMetaContent(html, '_csrf_header');

    return (
      billno: billno,
      refno: refno,
      csrfToken: csrfToken ?? 'X-CSRF-TOKEN',
      csrfHeader: csrfHeader ?? 'X-CSRF-TOKEN',
    );
  }

  /// Extract the pay code token from the v5qrcode page.
  static String? parsePayCodeToken(String html) {
    final pattern = RegExp(
      r"""<input[^>]*\s+id=["']myText["'][^>]*\s+value=["']([^"']*)["']""",
      caseSensitive: false,
    );
    final match = pattern.firstMatch(html);
    return match?.group(1);
  }

  static String? _extractInputValue(String html, String id) {
    final pattern = RegExp(
      r"""<input[^>]*\s+id=["']""" +
          RegExp.escape(id) +
          r"""["'][^>]*\s+value=["']([^"']*)["']""",
      caseSensitive: false,
    );
    final match = pattern.firstMatch(html);
    return match?.group(1);
  }

  static String? _extractMetaContent(String html, String name) {
    final pattern = RegExp(
      r"""<meta[^>]*\s+name=["']""" +
          RegExp.escape(name) +
          r"""["'][^>]*\s+content=["']([^"']*)["']""",
      caseSensitive: false,
    );
    final match = pattern.firstMatch(html);
    return match?.group(1);
  }
}

// ---------------------------------------------------------------------------
// DirectSchoolCampusGateway — main implementation
// ---------------------------------------------------------------------------

/// Local direct-connect campus gateway.
///
/// Makes HTTP requests directly to the school's educational administration
/// system and e-card system, parsing HTML responses to extract data.
///
/// Implements the full CAS authentication flow, cookie/session management,
/// and all [CampusGateway] methods. Designed for [CampusRuntimeMode.localAndroid].
class DirectSchoolCampusGateway implements CampusGateway {
  /// Create a gateway with the given URL configuration.
  ///
  /// Defaults to CQJTU (Chongqing Jiaotong University) endpoints.
  /// Pass a custom [config] to target a different school system.
  DirectSchoolCampusGateway({
    SchoolSystemConfig? config,
    SelfHostedSessionStore? sessionStore,
    SchoolHttpTransport? transport,
    bool allowSilentPasswordLogin = true,
  })  : _config = config ?? const SchoolSystemConfig(),
        _sessionStore = sessionStore,
        _transport = transport,
        _allowSilentPasswordLogin = allowSilentPasswordLogin;

  final SchoolSystemConfig _config;
  final SelfHostedSessionStore? _sessionStore;
  final SchoolHttpTransport? _transport;
  final bool _allowSilentPasswordLogin;

  // Lazy-initialized per-user state
  final Map<String, _UserSession> _sessions = {};
  final Set<String> _inMemoryBrokenAccounts = {};

  Future<bool> isAuthCircuitBroken(String username) async {
    final session = _sessions[username];
    final wasBrokenInMemory = _inMemoryBrokenAccounts.contains(username) ||
        (session != null && session.isInMemoryCircuitBroken);
    final store = _sessionStore;
    if (store != null) {
      try {
        final broken = await store.isAuthCircuitBroken(username);
        if (!broken) {
          if (wasBrokenInMemory) {
            _inMemoryBrokenAccounts.remove(username);
            session?.resetSilentLoginState();
          }
          return false;
        }
        return true;
      } catch (_) {
        // Fallback to in-memory state on store read exception
      }
    }
    if (_inMemoryBrokenAccounts.contains(username)) return true;
    if (session != null && session.isInMemoryCircuitBroken) return true;
    return false;
  }

  Future<void> markAuthCircuitBroken(String username) async {
    _inMemoryBrokenAccounts.add(username);
    final session = _sessions[username];
    if (session != null) {
      session.isInMemoryCircuitBroken = true;
    }
    await _sessionStore?.markAuthCircuitBroken(username);
  }

  Future<void> resetAuthCircuitBreaker(String username) async {
    _inMemoryBrokenAccounts.remove(username);
    final session = _sessions[username];
    if (session != null) {
      session.resetSilentLoginState();
    }
    await _sessionStore?.resetAuthCircuitBreaker(username);
  }

  _UserSession _session(String username) {
    return _sessions.putIfAbsent(
      username,
      () => _UserSession(
        _config,
        _sessionStore,
        _transport,
        allowSilentPasswordLogin: _allowSilentPasswordLogin,
        isCircuitBroken: isAuthCircuitBroken,
        markCircuitBroken: markAuthCircuitBroken,
        resetCircuitBreaker: resetAuthCircuitBreaker,
      ),
    );
  }

  /// Bind a CAS ticket captured by WebView into the local direct session.
  ///
  /// This keeps manual security verification local to the device. It must not
  /// call the self-hosted backend because localAndroid is the default product
  /// path for ordinary users.
  Future<void> loginWithTicket(String username, String ticket) async {
    if (ticket.trim().isEmpty) {
      throw const AuthInvalidFailure('ticket 为空，请重新完成网页登录');
    }
    final session = _session(username);
    await session.loginWithTicket(username, ticket);
    await resetAuthCircuitBreaker(username);
    await _sessionStore?.clearManualLoginAttempts(username);
    await _sessionStore?.resetSecurityFailures(username);
  }

  /// Starts an explicit credential login from a clean, per-account session.
  ///
  /// This intentionally retains resource caches and saved credentials. It only
  /// removes volatile authentication artifacts that can otherwise cause CAS to
  /// redirect away from the login form before an `execution` token is issued.
  Future<void> resetLoginSession(String username) async {
    _inMemoryBrokenAccounts.remove(username);
    final session = _sessions.remove(username);
    if (session != null) {
      session.resetSilentLoginState();
    }
    await _sessionStore?.clearLoginArtifacts(username);
    await _sessionStore?.resetAuthCircuitBreaker(username);
  }

  /// Authenticates credentials with CAS without making a schedule request part
  /// of the login gate.
  Future<void> loginWithPassword(String username, String password) async {
    final canAttempt =
        await _sessionStore?.canAttemptManualLogin(username) ?? true;
    if (!canAttempt) {
      throw const ManualLoginRateLimitedFailure(
        '密码错误次数过多，请稍后再试或使用网页登录',
      );
    }
    try {
      await _session(username)
          .forceRelogin(username, password, isSilent: false);
      await resetAuthCircuitBreaker(username);
      await _sessionStore?.clearManualLoginAttempts(username);
      await _sessionStore?.resetSecurityFailures(username);
    } on AuthInvalidFailure {
      await _sessionStore?.recordManualLoginAttempt(username);
      rethrow;
    }
  }

  /// Confirms that WebView artifacts were imported without making a schedule
  /// request part of the login gate.
  Future<void> verifyImportedSession(String username) async {
    final session = _sessions[username];
    if (session == null || !session.isAuthenticated) {
      throw const AuthInvalidFailure('网页登录会话未建立，请重新完成网页登录');
    }
    final hasJwg = session.httpClient._jar
        .hasJwgSessionCookieForHost('jwgln.cqjtu.edu.cn');
    if (!hasJwg) {
      throw const AuthInvalidFailure('未获取到教务系统会话，请重新完成网页登录');
    }
  }

  Future<void> loginWithCookies(
    String username, {
    String? casCookies,
    String? jwgCookies,
    String? ecardCookies,
  }) async {
    final session = _session(username);
    await session.loginWithCookies(
      username,
      casCookies: casCookies,
      jwgCookies: jwgCookies,
      ecardCookies: ecardCookies,
    );
    await resetAuthCircuitBreaker(username);
    await _sessionStore?.clearManualLoginAttempts(username);
    await _sessionStore?.resetSecurityFailures(username);
  }

  @override
  Future<({List<Course> courses, String remark})> getSchedule(
    String username,
    String password, {
    String? semester,
    bool forceRefresh = false,
  }) async {
    final session = _session(username);
    if (forceRefresh) {
      session.resetSilentLoginState();
    }
    await session.ensureAuth(username, password);

    // POST to schedule URL with semester parameter
    final targetSemester = semester == null || semester.trim().isEmpty
        ? _currentSemester()
        : semester;
    final formBody = <String, String>{'xnxq01id': targetSemester};

    final resp = await session.httpClient.post(
      _config.scheduleUrl,
      formBody: formBody,
    );

    if (_isSessionExpired(resp.body) || !resp.body.contains('timetable')) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.post(
        _config.scheduleUrl,
        formBody: formBody,
      );
      return _ScheduleParser.parse(retryResp.body);
    }

    return _ScheduleParser.parse(resp.body);
  }

  @override
  Future<({Map<String, String> summary, List<Grade> grades})> getGrades(
    String username,
    String password, {
    String semester = '',
    bool forceRefresh = false,
  }) async {
    final session = _session(username);
    await session.ensureAuth(username, password);

    final normalizedSemester = semester.trim();
    if (normalizedSemester.isEmpty) {
      // "All semesters" needs the summary page plus one page per recent
      // semester. These were fetched strictly serially, so the wall time was
      // the sum of 9 round trips — on the campus network (measured ~5.4s TTFB,
      // dominated by TLS handshake) that is roughly 48s of staring at a
      // spinner. The requests are independent reads, so fan them out.
      //
      // The summary request goes first and alone: it is the one that may
      // trigger a re-login, and letting it settle means the per-semester
      // requests start from an established session instead of 8 of them
      // discovering the expiry at once.
      final summaryHtml = await _fetchGradesHtml(
        session,
        username,
        password,
        semester: '',
      );
      final summary = _GradeParser.parse(summaryHtml).summary;

      final semesters = _recentSemesters();
      final pages = await Future.wait(
        semesters.map((item) async {
          // A single unreachable semester must not discard the other eight:
          // the serial loop would have thrown and lost everything, so this is
          // strictly more robust. Failures degrade to "no rows for that term".
          try {
            return await _fetchGradesHtml(
              session,
              username,
              password,
              semester: item,
            );
          } catch (error, stackTrace) {
            dev.log(
              'Grades fetch failed for semester $item',
              name: 'DirectSchool',
              error: error,
              stackTrace: stackTrace,
            );
            return '';
          }
        }),
      );

      // Future.wait preserves input order, so dedupe sees the same sequence the
      // serial loop produced and keeps picking the same winner per key.
      final grades = <Grade>[
        for (final html in pages)
          if (html.isNotEmpty) ..._GradeParser.parse(html).grades,
      ];

      return (summary: summary, grades: _dedupeGrades(grades));
    }

    final html = await _fetchGradesHtml(
      session,
      username,
      password,
      semester: normalizedSemester,
    );
    return _GradeParser.parse(html);
  }

  @override
  Future<GradeDetail> getGradeDetail(
    String username,
    String password, {
    required Grade grade,
    bool forceRefresh = false,
  }) async {
    final params = grade.detailQueryParameters;
    if (params == null) return const GradeDetail(items: [], totalScore: '');

    final session = _session(username);
    await session.ensureAuth(username, password);

    final resp = await session.httpClient.get(
      _config.gradeDetailUrl,
      queryParams: params,
    );

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.get(
        _config.gradeDetailUrl,
        queryParams: params,
      );
      return _GradeParser.parseDetail(retryResp.body);
    }

    return _GradeParser.parseDetail(resp.body);
  }

  @override
  Future<StudyProgressData> getStudyProgress(
    String username,
    String password, {
    bool forceRefresh = false,
  }) async {
    final session = _session(username);
    await session.ensureAuth(username, password);

    Map<String, double> dashboardRequiredCredits = const {};
    try {
      final homeBody = await _fetchStudentHomeBody(session, username, password);
      dashboardRequiredCredits =
          StudyProgressDashboardParser.parseRequiredCredits(homeBody);
    } catch (error, stackTrace) {
      dev.log(
        'Could not read required-credit dashboard; using plan report fallback.',
        name: 'DirectSchool',
        error: error,
        stackTrace: stackTrace,
      );
    }

    final indexBody = await _fetchStudyProgressIndexBody(
      session,
      username,
      password,
    );
    final formBody = _StudyProgressParser.parseIndexForm(indexBody);
    final reportBody = await _fetchStudyProgressReportBody(
      session,
      username,
      password,
      formBody: formBody,
    );
    return _StudyProgressParser.parseReportHtml(
      reportBody,
      currentSemester: _currentSemester(),
      requiredCreditsByCategory: dashboardRequiredCredits,
    );
  }

  Future<String> _fetchGradesHtml(
    _UserSession session,
    String username,
    String password, {
    required String semester,
  }) async {
    final resp = await session.httpClient.get(
      _config.gradesUrl,
      queryParams: {'kksj': semester, 'zylx': '0'},
    );

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.get(
        _config.gradesUrl,
        queryParams: {'kksj': semester, 'zylx': '0'},
      );
      return retryResp.body;
    }

    return resp.body;
  }

  List<Grade> _dedupeGrades(List<Grade> grades) {
    final seen = <String>{};
    final result = <Grade>[];

    for (final grade in grades) {
      final key = [
        grade.semester,
        grade.courseCode,
        grade.courseName,
        grade.score,
      ].join('|');
      if (!seen.add(key)) continue;
      result.add(grade);
    }

    return result;
  }

  Future<String> _fetchStudyProgressIndexBody(
    _UserSession session,
    String username,
    String password,
  ) async {
    final resp = await session.httpClient.get(_config.studyProgressUrl);

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.get(_config.studyProgressUrl);
      return retryResp.body;
    }

    return resp.body;
  }

  Future<String> _fetchStudentHomeBody(
    _UserSession session,
    String username,
    String password,
  ) async {
    final resp = await session.httpClient.get(_config.studentHomeUrl);

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.get(_config.studentHomeUrl);
      return retryResp.body;
    }

    return resp.body;
  }

  Future<String> _fetchStudyProgressReportBody(
    _UserSession session,
    String username,
    String password, {
    required Map<String, String> formBody,
  }) async {
    final resp = await session.httpClient.post(
      _config.studentExecutionPlanUrl,
      formBody: formBody,
    );

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.post(
        _config.studentExecutionPlanUrl,
        formBody: formBody,
      );
      return retryResp.body;
    }

    return resp.body;
  }

  @override
  Future<List<Exam>> getExams(
    String username,
    String password, {
    String? semester,
    bool forceRefresh = false,
  }) async {
    final session = _session(username);
    await session.ensureAuth(username, password);

    final targetSemester = semester == null || semester.trim().isEmpty
        ? _currentSemester()
        : semester;
    final formBody = <String, String>{'xnxqid': targetSemester, 'xqlb': ''};

    final resp = await session.httpClient.post(
      _config.examsUrl,
      formBody: formBody,
    );

    if (_isSessionExpired(resp.body)) {
      await session.forceRelogin(username, password);
      final retryResp = await session.httpClient.post(
        _config.examsUrl,
        formBody: formBody,
      );
      return _ExamParser.parse(retryResp.body);
    }

    return _ExamParser.parse(resp.body);
  }

  @override
  Future<String> getElecBalance(
    String username,
    String password, {
    bool forceRefresh = false,
    Map<String, String>? dormParams,
  }) async {
    final session = _session(username);
    if (forceRefresh) {
      session.resetSilentLoginState();
    }
    final ecardReady = await session.ensureEcardSession(username, password);

    if (dormParams == null ||
        dormParams['roomid'] == null ||
        dormParams['buildid'] == null) {
      throw const DormNotConfiguredFailure();
    }

    // Ensure e-card SSO authorization only if ensureEcardSession did not already verify it
    if (!ecardReady) {
      final ecardOk = await session.ensureEcardAuth(username);
      if (!ecardOk) {
        return '查询失败';
      }
    }

    try {
      final resp = await session.httpClient.get(
        _config.ecardEleresultUrl,
        queryParams: dormParams,
      );
      return _EcardParser.parseElecBalance(resp.body);
    } catch (e) {
      dev.log('[_Elec] Balance query failed: $e', name: 'DirectSchool');
      // Retry with re-auth
      await session.ensureEcardAuth(username);
      try {
        final resp = await session.httpClient.get(
          _config.ecardEleresultUrl,
          queryParams: dormParams,
        );
        return _EcardParser.parseElecBalance(resp.body);
      } catch (e2) {
        dev.log('[_Elec] Retry also failed: $e2', name: 'DirectSchool');
        return '查询失败';
      }
    }
  }

  @override
  Future<String> getCampusCardBalance(
    String username,
    String password, {
    bool forceRefresh = false,
  }) async {
    final session = _session(username);
    if (forceRefresh) {
      session.resetSilentLoginState();
    }
    final ecardReady = await session.ensureEcardSession(username, password);

    if (!ecardReady) {
      final ecardOk = await session.ensureEcardAuth(username);
      if (!ecardOk) {
        return '一卡通授权失败，请检查登录状态';
      }
    }

    try {
      final resp = await session.httpClient.get(_config.ecardIndexUrl);
      return _EcardParser.parseCampusCardBalance(resp.body);
    } catch (e) {
      dev.log('[_Card] Balance query failed: $e', name: 'DirectSchool');
      return '查询失败：网络异常或页面结构变化';
    }
  }

  @override
  Future<String> rechargeElec(
    String username,
    double amount, {
    String? password,
    Map<String, String>? dormParams,
  }) async {
    final session = _session(username);
    var ecardReady = false;
    if (password != null && password.isNotEmpty) {
      ecardReady = await session.ensureEcardSession(username, password);
    }
    // Password should have been cached from a prior login
    if (!ecardReady && !session.isAuthenticated) {
      throw const AuthInvalidFailure('请先登录后再充值');
    }

    if (dormParams == null ||
        dormParams['roomid'] == null ||
        dormParams['buildid'] == null) {
      throw const DormNotConfiguredFailure();
    }

    if (!ecardReady) {
      final ecardOk = await session.ensureEcardAuth(username);
      if (!ecardOk) {
        return '一卡通授权失败，无法充值';
      }
    }

    try {
      // Step 1: GET the order page to obtain billno, refno, CSRF token
      final orderParams = Map<String, String>.from(dormParams)
        ..['amount'] = amount.toStringAsFixed(2)
        ..['rest'] = amount.toStringAsFixed(2);

      final orderResp = await session.httpClient.get(
        _config.ecardElepaybillUrl,
        queryParams: orderParams,
      );

      final orderInfo = _EcardParser.parseRechargePage(orderResp.body);
      if (orderInfo == null) {
        return '未能找到订单号或 CSRF Token';
      }

      // Step 2: POST to confirm payment
      final confirmResp = await session.httpClient.post(
        _config.ecardPayconfirmUrl,
        formBody: {'billno': orderInfo.billno, 'refno': orderInfo.refno},
      );

      return confirmResp.body;
    } catch (e) {
      dev.log('[_Elec] Recharge failed: $e', name: 'DirectSchool');
      return '网络异常';
    }
  }

  @override
  Future<String> getPayCodeToken(String username, {String? password}) async {
    final session = _session(username);
    var ecardReady = false;
    if (password != null && password.isNotEmpty) {
      ecardReady = await session.ensureEcardSession(username, password);
    }
    if (!ecardReady && !session.isAuthenticated) {
      throw const AuthInvalidFailure('请先登录后再获取付款码');
    }

    if (!ecardReady) {
      final ecardOk = await session.ensureEcardAuth(username);
      if (!ecardOk) {
        throw const SessionExpiredFailure('一卡通授权失效，请重试');
      }
    }

    try {
      final resp = await session.httpClient.get(_config.ecardV5qrcodeUrl);
      final token = _EcardParser.parsePayCodeToken(resp.body);
      if (token == null || token.isEmpty) {
        throw const SchoolSystemChangedFailure('未能获取到有效的消费二维码');
      }
      return token;
    } catch (e) {
      dev.log('[_Card] Pay code token failed: $e', name: 'DirectSchool');
      if (e is CampusFailure) rethrow;
      throw NetworkFailure('获取付款码失败：$e');
    }
  }

  @override
  Future<String> getCampusCardAlipayUrl(
    String username,
    double amount, {
    String? password,
  }) async {
    final session = _session(username);
    var ecardReady = false;
    if (password != null && password.isNotEmpty) {
      ecardReady = await session.ensureEcardSession(username, password);
    }
    if (!ecardReady && !session.isAuthenticated) {
      throw const AuthInvalidFailure('请先登录后再充值');
    }

    if (!ecardReady) {
      final ecardOk = await session.ensureEcardAuth(username);
      if (!ecardOk) return '';
    }

    try {
      final url =
          '${_config.ecardDodikechargeUrl}?amount=${amount.toStringAsFixed(2)}&paytype=dike_alipay';
      final resp = await session.httpClient.get(url);

      // If we got a redirect (302), the Location header contains the alipay URL
      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        // The body contains the Location URL when followRedirects=false
        if (resp.body.startsWith('alipays://') ||
            resp.body.startsWith('alipay')) {
          return resp.body;
        }
        return resp.body;
      }

      return resp.body;
    } catch (e) {
      dev.log('[_Card] Alipay URL failed: $e', name: 'DirectSchool');
      return '';
    }
  }

  // ---- helpers ----

  bool _isSessionExpired(String body) {
    if (body.contains('timetable') ||
        body.contains('kbcontent') ||
        body.contains('kbtable') ||
        body.contains('dataList') ||
        body.contains('所修门数') ||
        body.contains('平均学分绩点') ||
        body.contains('学籍') ||
        body.contains('培养方案') ||
        body.contains('xsMain') ||
        body.contains('framework') ||
        body.contains('Nsb_r_list')) {
      return false;
    }

    if (body.length > 5000 &&
        (body.contains('jsxsd') || body.contains('教学管理系统'))) {
      return false;
    }

    if (body.contains('casLoginForm') ||
        body.contains('pwdFromId') ||
        body.contains('pwdEncryptSalt') ||
        body.contains('passwordEncrypt')) {
      return true;
    }

    if (body.contains('authserver/login') ||
        body.contains('请重新登录') ||
        body.contains('会话超时') ||
        body.contains('未登录')) {
      return true;
    }

    return false;
  }
}

// ---------------------------------------------------------------------------
// Per-user session state
// ---------------------------------------------------------------------------

/// Holds the HTTP client, authenticator, and auth state for one user.
class _UserSession {
  _UserSession(
    this._config,
    this._sessionStore,
    this._transport, {
    required this.isCircuitBroken,
    required this.markCircuitBroken,
    required this.resetCircuitBreaker,
    bool allowSilentPasswordLogin = true,
  }) : _allowSilentPasswordLogin = allowSilentPasswordLogin {
    _httpClient = _SchoolHttpClient(transport: _transport);
    _authenticator = _CasAuthenticator(_httpClient, _config);
  }

  final SchoolSystemConfig _config;
  final SelfHostedSessionStore? _sessionStore;
  final SchoolHttpTransport? _transport;
  final bool _allowSilentPasswordLogin;
  final Future<bool> Function(String username) isCircuitBroken;
  final Future<void> Function(String username) markCircuitBroken;
  final Future<void> Function(String username) resetCircuitBreaker;
  bool isInMemoryCircuitBroken = false;
  bool _silentLoginAttemptedInSession = false;
  Object? _lastSilentLoginFailure;
  late final _SchoolHttpClient _httpClient;
  late final _CasAuthenticator _authenticator;
  bool _authenticated = false;

  void resetSilentLoginState() {
    isInMemoryCircuitBroken = false;
    _silentLoginAttemptedInSession = false;
    _lastSilentLoginFailure = null;
  }

  /// Shared by concurrent [forceRelogin] / [ensureAuth] callers so they never race
  /// each other through CAS login.
  Future<void>? _reloginInFlight;

  static const _casCookieUrl = 'https://ids.cqjtu.edu.cn/authserver/';
  static const _jwgCookieUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/';
  static const _ecardCookieUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/';

  bool get isAuthenticated => _authenticated;

  _SchoolHttpClient get httpClient => _httpClient;

  Future<bool> isSessionValid() => _authenticator.isSessionValid();

  /// Ensure e-card/electricity session without probing `jwgln.cqjtu.edu.cn`.
  ///
  /// Returns `true` when e-card authorization was already verified using stored
  /// e-card cookies or a live CASTGC ticket-granting cookie. Returns `false` if
  /// it fell back to [ensureAuth] (only when [_allowSilentPasswordLogin] is true).
  Future<bool> ensureEcardSession(String username, String password) async {
    _authenticator.cachePassword(password);

    final isBroken = await isCircuitBroken(username);
    if (isBroken) {
      dev.log(
        '[_Session] Auth circuit breaker is active for ${_redactIdentifier(username)}, blocking e-card session',
        name: 'DirectSchool',
      );
      throw const AuthInvalidFailure(
        '账号或密码错误（已熔断保护），请在应用中重新登录',
      );
    }

    if (_silentLoginAttemptedInSession && !_authenticated) {
      dev.log(
        '[_Session] Silent login already attempted in this session, short-circuiting e-card for ${_redactIdentifier(username)}',
        name: 'DirectSchool',
      );
      if (_lastSilentLoginFailure is CampusFailure) {
        throw _lastSilentLoginFailure!;
      }
      throw const SessionExpiredFailure('单次会话内已尝试过自动登录，跳过重试');
    }

    await _restoreStoredCookies(username);

    if (_httpClient._jar.hasAnyCookieForHost('ecard.cqjtu.edu.cn') ||
        _httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC')) {
      if (await _authenticator.authEcard()) {
        _authenticated = true;
        await _persistCookies(username);
        dev.log(
          '[_Session] E-card session ready via stored cookies/CASTGC for ${_redactIdentifier(username)}',
          name: 'DirectSchool',
        );
        return true;
      }
    }

    if (!_allowSilentPasswordLogin) {
      dev.log(
        '[_Session] No valid e-card/CASTGC session and silent password login disabled for ${_redactIdentifier(username)}',
        name: 'DirectSchool',
      );
      throw const SessionExpiredFailure('后台无有效一卡通会话，已跳过自动密码登录');
    }

    await ensureAuth(username, password);
    return false;
  }

  /// Ensure the user is authenticated, performing login if needed.
  Future<void> ensureAuth(String username, String password) {
    final pending = _reloginInFlight;
    if (pending != null) return pending;

    final attempt = Future<void>(() async {
      _authenticator.cachePassword(password);

      final isBroken = await isCircuitBroken(username);
      if (isBroken) {
        dev.log(
          '[_Session] Auth circuit breaker is active for ${_redactIdentifier(username)}, blocking silent login',
          name: 'DirectSchool',
        );
        throw const AuthInvalidFailure(
          '账号或密码错误（已熔断保护），请在应用中重新登录',
        );
      }

      if (_silentLoginAttemptedInSession && !_authenticated) {
        dev.log(
          '[_Session] Silent login already attempted in this session, short-circuiting for ${_redactIdentifier(username)}',
          name: 'DirectSchool',
        );
        if (_lastSilentLoginFailure is CampusFailure) {
          throw _lastSilentLoginFailure!;
        }
        throw const SessionExpiredFailure('单次会话内已尝试过自动登录，跳过重试');
      }

      if (_authenticated) {
        // Quick session validity check
        if (await _authenticator.isSessionValid()) return;
        _authenticated = false;
        dev.log(
          '[_Session] Session expired, re-logging in',
          name: 'DirectSchool',
        );
      }

      if (await _restoreStoredCookies(username)) {
        if (await _authenticator.isSessionValid()) {
          _authenticated = true;
          await _persistCookies(username);
          dev.log(
            '[_Session] Restored stored cookies for ${_redactIdentifier(username)}',
            name: 'DirectSchool',
          );
          return;
        }

        // Try silent SSO session renewal via live CASTGC before burning an auto-login attempt
        if (await _authenticator.trySsoSessionRenewal()) {
          _authenticated = true;
          await _persistCookies(username);
          dev.log(
            '[_Session] Renewed session via CASTGC for ${_redactIdentifier(username)}',
            name: 'DirectSchool',
          );
          return;
        }
      }

      if (await _sessionStore?.isInSecurityCooldown(username) ?? false) {
        _silentLoginAttemptedInSession = true;
        throw const SessionExpiredFailure('触发安全防护，请稍后手动登录');
      }

      if (!_allowSilentPasswordLogin) {
        dev.log(
          '[_Session] Silent password login disabled for ${_redactIdentifier(username)}, skipping CAS POST',
          name: 'DirectSchool',
        );
        throw const SessionExpiredFailure('后台会话已失效，已跳过自动密码登录');
      }

      final canAttempt =
          await _sessionStore?.canAttemptAutoLogin(username) ?? true;
      if (!canAttempt) {
        final isHourlyLimit =
            await _sessionStore?.isAutoLoginHourlyLimitReached(username) ??
                false;
        if (isHourlyLimit) {
          throw const SessionExpiredFailure(
            '自动登录已达每小时上限（2次），请稍后重试或手动登录',
          );
        }
        // 15分钟防抖冷却等内部节流：保持隐性，不向用户展示每小时上限误导文案
        throw const SessionExpiredFailure('会话已失效，请重新登录');
      }
      await _sessionStore?.recordAutoLoginAttempt(username);
      _silentLoginAttemptedInSession = true;

      try {
        await _authenticator.login(username, password);
        _authenticated = true;
        _lastSilentLoginFailure = null;
        await _persistCookies(username);
        await resetCircuitBreaker(username);
        await _sessionStore?.resetSecurityFailures(username);
      } on AuthInvalidFailure catch (e) {
        _authenticated = false;
        isInMemoryCircuitBroken = true;
        _lastSilentLoginFailure = e;
        await markCircuitBroken(username);
        rethrow;
      } on BotChallengeFailure catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        if (_httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC')) {
          await _persistCookies(username);
        }
        rethrow;
      } on CaptchaRequiredFailure catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        await _sessionStore?.recordSecurityFailure(username);
        if (await _sessionStore?.isInSecurityCooldown(username) ?? false) {
          _silentLoginAttemptedInSession = true;
        }
        rethrow;
      } catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        rethrow;
      }
    });

    _reloginInFlight = attempt;
    return attempt.whenComplete(() {
      if (identical(_reloginInFlight, attempt)) _reloginInFlight = null;
    });
  }

  Future<void> loginWithTicket(String username, String ticket) async {
    _silentLoginAttemptedInSession = false;
    _lastSilentLoginFailure = null;
    // Keep the 瑞数 WAF cookie: redeeming a ticket is itself an HTTP request to
    // the protected host, so wiping the whole jar here would guarantee a 412.
    _httpClient.clearAuthArtifacts();
    _authenticated = false;
    await _authenticator.loginWithTicket(username, ticket);
    _authenticated = true;
    await _persistCookies(username);
  }

  Future<void> loginWithCookies(
    String username, {
    String? casCookies,
    String? jwgCookies,
    String? ecardCookies,
  }) async {
    _silentLoginAttemptedInSession = false;
    _lastSilentLoginFailure = null;
    _httpClient.clearCookies();
    _authenticated = false;
    if (casCookies != null && casCookies.trim().isNotEmpty) {
      _httpClient.importCookieHeader(_casCookieUrl, casCookies);
    }
    if (jwgCookies != null && jwgCookies.trim().isNotEmpty) {
      _httpClient.importCookieHeader(_jwgCookieUrl, jwgCookies);
    }
    if (ecardCookies != null && ecardCookies.trim().isNotEmpty) {
      _httpClient.importCookieHeader(_ecardCookieUrl, ecardCookies);
    }

    _authenticated = true;
    await _persistCookies(username);
    dev.log(
      '[_Session] Logged in via imported cookies for ${_redactIdentifier(username)}',
      name: 'DirectSchool',
    );
  }

  /// Force a full re-login.
  ///
  /// Concurrent callers share one login. Without this, parallel requests that
  /// all observe an expired session would each call `clearCookies()` and log in
  /// again, wiping the jar another attempt had just populated — a relogin storm
  /// that leaves every request unauthenticated. `getGrades` fans out across
  /// semesters, so this is reachable in normal use.
  Future<void> forceRelogin(
    String username,
    String password, {
    bool isSilent = true,
  }) {
    final pending = _reloginInFlight;
    if (pending != null) return pending;

    final attempt = Future<void>(() async {
      _authenticated = false;
      if (isSilent) {
        final isBroken = await isCircuitBroken(username);
        if (isBroken) {
          dev.log(
            '[_Session] Auth circuit breaker is active for ${_redactIdentifier(username)}, blocking silent relogin',
            name: 'DirectSchool',
          );
          throw const AuthInvalidFailure(
            '账号或密码错误（已熔断保护），请在应用中重新登录',
          );
        }

        if (await _sessionStore?.isInSecurityCooldown(username) ?? false) {
          _silentLoginAttemptedInSession = true;
          throw const SessionExpiredFailure('触发安全防护，请稍后手动登录');
        }

        if (!_allowSilentPasswordLogin) {
          dev.log(
            '[_Session] Silent password relogin disabled for ${_redactIdentifier(username)}, skipping CAS POST',
            name: 'DirectSchool',
          );
          throw const SessionExpiredFailure('后台会话已失效，已跳过自动密码登录');
        }

        if (_silentLoginAttemptedInSession && !_authenticated) {
          dev.log(
            '[_Session] Silent relogin already attempted in this session, short-circuiting for ${_redactIdentifier(username)}',
            name: 'DirectSchool',
          );
          if (_lastSilentLoginFailure is CampusFailure) {
            throw _lastSilentLoginFailure!;
          }
          throw const SessionExpiredFailure('单次会话内已尝试过自动登录，跳过重试');
        }

        final canAttempt =
            await _sessionStore?.canAttemptAutoLogin(username) ?? true;
        if (!canAttempt) {
          final isHourlyLimit =
              await _sessionStore?.isAutoLoginHourlyLimitReached(username) ??
                  false;
          if (isHourlyLimit) {
            throw const SessionExpiredFailure(
              '自动登录已达每小时上限（2次），请稍后重试或手动登录',
            );
          }
          // 15分钟防抖冷却等内部节流：保持隐性，不向用户展示每小时上限误导文案
          throw const SessionExpiredFailure('会话已失效，请重新登录');
        }
        await _sessionStore?.recordAutoLoginAttempt(username);
        _silentLoginAttemptedInSession = true;
      } else {
        _silentLoginAttemptedInSession = false;
        _lastSilentLoginFailure = null;
        // In explicit manual login, drop previous auth artifacts so CAS renders a clean form
        _httpClient.clearAuthArtifacts();
      }

      try {
        await _authenticator.login(username, password);
        _authenticated = true;
        _lastSilentLoginFailure = null;
        await _persistCookies(username);
        await resetCircuitBreaker(username);
        await _sessionStore?.resetSecurityFailures(username);
      } on AuthInvalidFailure catch (e) {
        _authenticated = false;
        isInMemoryCircuitBroken = true;
        _lastSilentLoginFailure = e;
        await markCircuitBroken(username);
        rethrow;
      } on BotChallengeFailure catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        if (_httpClient._jar.hasCookieForHost('ids.cqjtu.edu.cn', 'CASTGC')) {
          await _persistCookies(username);
        }
        rethrow;
      } on CaptchaRequiredFailure catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        await _sessionStore?.recordSecurityFailure(username);
        if (await _sessionStore?.isInSecurityCooldown(username) ?? false) {
          _silentLoginAttemptedInSession = true;
        }
        rethrow;
      } catch (e) {
        _authenticated = false;
        _lastSilentLoginFailure = e;
        rethrow;
      }
    });

    _reloginInFlight = attempt;
    return attempt.whenComplete(() {
      if (identical(_reloginInFlight, attempt)) _reloginInFlight = null;
    });
  }

  /// Ensure e-card SSO authorization.
  Future<bool> ensureEcardAuth(String username) async {
    var ok = await _authenticator.ensureEcardAuth(username);
    if (!ok && await _restoreStoredCookies(username)) {
      ok = await _authenticator.ensureEcardAuth(username);
    }
    if (ok) {
      await _persistCookies(username);
    }
    return ok;
  }

  Future<bool> _restoreStoredCookies(String username) async {
    final store = _sessionStore;
    if (store == null) return false;

    var restored = false;
    restored =
        await _restoreCookie(username, store.loadCasCookies, _casCookieUrl) ||
            restored;
    restored =
        await _restoreCookie(username, store.loadJwgCookies, _jwgCookieUrl) ||
            restored;
    restored = await _restoreCookie(
          username,
          store.loadEcardCookies,
          _ecardCookieUrl,
        ) ||
        restored;
    return restored;
  }

  Future<bool> _restoreCookie(
    String username,
    Future<String?> Function(String username) load,
    String url,
  ) async {
    final cookies = (await load(username))?.trim() ?? '';
    if (cookies.isEmpty) return false;
    _httpClient.importCookieHeader(url, cookies);
    return true;
  }

  Future<void> _persistCookies(String username) async {
    final store = _sessionStore;
    if (store == null) return;

    await _persistCookie(store.saveCasCookies, username, _casCookieUrl);
    await _persistCookie(store.saveJwgCookies, username, _jwgCookieUrl);
    await _persistCookie(store.saveEcardCookies, username, _ecardCookieUrl);
  }

  Future<void> _persistCookie(
    Future<void> Function(String username, String cookies) save,
    String username,
    String url,
  ) async {
    final cookies = _httpClient.exportCookieHeader(url).trim();
    if (cookies.isEmpty) return;
    await save(username, cookies);
  }
}
