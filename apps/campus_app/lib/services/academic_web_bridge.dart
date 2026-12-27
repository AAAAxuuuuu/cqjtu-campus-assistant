import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:campus_platform/services/session_service.dart';
import 'package:data/data.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../features/auth/auth_providers.dart';

final academicWebBridgeProvider = Provider<AcademicWebBridge>((ref) {
  final bridge = AcademicWebBridge(
    getCredentials: () => ref.read(credentialsProvider),
    sessionService: ref.read(sessionServiceProvider),
  );
  ref.onDispose(bridge.dispose);
  return bridge;
});

/// Background WebView bridge that proxies HTTP requests destined for
/// `jwgln.cqjtu.edu.cn` through a real Chromium JavaScript runtime.
///
/// This transparently satisfies the school's 瑞数 (Ruishu) 6 dynamic anti-bot WAF
/// by allowing the WAF's client-side scripts to dynamically compute and attach
/// valid request signatures (`mGW1fXiL4aFHT`) to every outgoing academic request.
class AcademicWebBridge {
  AcademicWebBridge({
    ({String username, String password})? Function()? getCredentials,
    SessionService? sessionService,
  }) : _getCredentials = getCredentials,
       _sessionService = sessionService {
    _controller = WebViewController()
      ..setUserAgent(campusWebUserAgent)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'AcademicBridgeChannel',
        onMessageReceived: _onMessageReceived,
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            debugPrint('[AcademicBridge] page started: $url');
          },
          onPageFinished: (url) async {
            debugPrint('[AcademicBridge] page finished: $url');
            if (url.contains('jwgln.cqjtu.edu.cn')) {
              if (url.contains('authserver/login')) {
                await _handleCasRedirect(url);
              } else {
                // If this is the initial Ruishu challenge page (very short body with $_ts),
                // Chromium is about to auto-reload. Delay marking ready until the real page settles.
                try {
                  final checkResult = await _controller
                      .runJavaScriptReturningResult(
                        '(function() { return Boolean(document.body && document.body.innerHTML.length > 500); })()',
                      );
                  final isRealPage =
                      checkResult == true || checkResult.toString() == 'true';
                  if (isRealPage) {
                    debugPrint(
                      '[AcademicBridge] jwgln page loaded & confirmed real content',
                    );
                    _markReady();
                  } else {
                    debugPrint(
                      '[AcademicBridge] jwgln page seems to be challenge interim, awaiting reload',
                    );
                  }
                } catch (_) {
                  _markReady();
                }
              }
            } else if (url.contains('ids.cqjtu.edu.cn')) {
              debugPrint('[AcademicBridge] redirected to CAS login ($url)');
              await _handleCasRedirect(url);
            }
          },
          onWebResourceError: (error) {
            debugPrint('[AcademicBridge] error: ${error.description}');
          },
        ),
      );
  }

  static const _cookieChannel = MethodChannel('campus_app/cookie_manager');

  final ({String username, String password})? Function()? _getCredentials;
  final SessionService? _sessionService;
  bool _isSubmittingCas = false;
  bool _casAttemptBlockedInRun = false;
  CampusFailure? _lastCasFailure;
  final Map<String, Completer<Map<String, dynamic>>> _pendingCasChecks = {};
  int _checkSeq = 0;

  void _completeReady() {
    if (!(_readyCompleter?.isCompleted ?? true)) {
      _readyCompleter?.complete();
    }
  }

  bool _isCaptchaErrorText(String errText) {
    final lower = errText.toLowerCase();
    return errText.contains('验证码') ||
        errText.contains('滑块') ||
        errText.contains('安全验证') ||
        lower.contains('captcha');
  }

  bool _isFatalAuthErrorText(String errText) {
    if (errText.isEmpty || _isCaptchaErrorText(errText)) return false;
    return errText.contains('密码') ||
        errText.contains('账号') ||
        errText.contains('用户名') ||
        errText.contains('用户') ||
        errText.contains('锁定') ||
        errText.contains('冻结') ||
        errText.contains('禁用') ||
        errText.contains('无效');
  }

  Future<Map<String, dynamic>?> _inspectCasPage(
    String username, {
    required bool includeRemoteCheck,
  }) async {
    final id = 'chk_${++_checkSeq}';
    final completer = Completer<Map<String, dynamic>>();
    _pendingCasChecks[id] = completer;
    final encodedUsername = jsonEncode(username);
    final checkFlag = includeRemoteCheck ? 'true' : 'false';

    final script =
        '''
(function() {
  var id = "$id";
  var username = $encodedUsername;
  var includeRemoteCheck = $checkFlag;

  function firstErrorText() {
    var selectors = [
      '.login-main #showErrorTip',
      '#showErrorTip',
      '#msg',
      '.auth_error',
      '.show_error',
      '#showErrorMsg',
      '.errors'
    ];
    for (var i = 0; i < selectors.length; i++) {
      var nodes = document.querySelectorAll(selectors[i]);
      for (var j = 0; j < nodes.length; j++) {
        var text = (nodes[j].textContent || '').trim();
        if (text.length > 0) return text;
      }
    }
    return '';
  }

  function detectCaptcha() {
    var isNeedCaptcha = false;
    if (typeof window.needCaptcha !== 'undefined' &&
        (window.needCaptcha === true || window.needCaptcha === '1' || window.needCaptcha === 1 || window.needCaptcha === 'true')) {
      isNeedCaptcha = true;
    }
    var captchaDiv = document.getElementById('captchaDiv') || document.getElementById('cAuthCode');
    if (captchaDiv) {
      var style = window.getComputedStyle(captchaDiv);
      var isVisible = style.display !== 'none' && style.visibility !== 'hidden' && !captchaDiv.classList.contains('hide');
      var captchaImg = document.getElementById('captchaImg');
      var hasImgSrc = captchaImg && captchaImg.getAttribute('src') && captchaImg.getAttribute('src').length > 0;
      if (isVisible && (hasImgSrc || isNeedCaptcha)) {
        isNeedCaptcha = true;
      }
    }
    var sliderDiv = document.getElementById('sliderCaptchaDiv');
    if (sliderDiv && (sliderDiv.children.length > 0 || (sliderDiv.textContent || '').trim().length > 0)) {
      var sStyle = window.getComputedStyle(sliderDiv);
      if (sStyle.display !== 'none' && sStyle.visibility !== 'hidden') {
        isNeedCaptcha = true;
      }
    }
    return isNeedCaptcha;
  }

  function send(payload) {
    payload.type = 'cas_check';
    payload.id = id;
    AcademicBridgeChannel.postMessage(JSON.stringify(payload));
  }

  var errText = firstErrorText();
  var hasCaptcha = detectCaptcha();

  if (!includeRemoteCheck || hasCaptcha) {
    send({
      hasCaptcha: Boolean(hasCaptcha),
      isNeedCaptcha: false,
      remoteCheckFailed: false,
      errorMessage: errText
    });
    return;
  }

  var checkUrl = '/authserver/checkNeedCaptcha.htl?username=' +
    encodeURIComponent(username) + '&_=' + Date.now();
  fetch(checkUrl, { credentials: 'include', cache: 'no-store' })
    .then(function(res) {
      if (!res.ok) throw new Error('status ' + res.status);
      return res.text();
    })
    .then(function(raw) {
      var trimmed = (raw || '').trim();
      var isNeed = false;
      if (trimmed.toLowerCase() === 'true') {
        isNeed = true;
      } else if (trimmed.length > 0) {
        var parsed = JSON.parse(trimmed);
        if (parsed && (parsed.isNeed === true || parsed.isNeed === 1 || String(parsed.isNeed).toLowerCase() === 'true')) {
          isNeed = true;
        }
      }
      send({
        hasCaptcha: Boolean(hasCaptcha),
        isNeedCaptcha: Boolean(isNeed),
        remoteCheckFailed: false,
        errorMessage: errText
      });
    })
    .catch(function(err) {
      send({
        hasCaptcha: Boolean(hasCaptcha),
        isNeedCaptcha: false,
        remoteCheckFailed: true,
        errorMessage: errText || String(err)
      });
    });
})();
''';

    try {
      await _controller.runJavaScript(script);
      return await completer.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          _pendingCasChecks.remove(id);
          return <String, dynamic>{
            'remoteCheckFailed': true,
            'errorMessage': 'timeout',
          };
        },
      );
    } catch (e) {
      _pendingCasChecks.remove(id);
      debugPrint('[AcademicBridge] _inspectCasPage error: $e');
      return null;
    }
  }

  Future<void> _handleCasRedirect(String url) async {
    _isReady = false;
    final creds = _getCredentials?.call();
    if (creds == null) {
      debugPrint(
        '[AcademicBridge] landed on CAS login, but no credentials available',
      );
      _completeReady();
      return;
    }

    if (_casAttemptBlockedInRun) {
      debugPrint(
        '[AcademicBridge] CAS silent attempt already blocked in this run, skipping',
      );
      _completeReady();
      return;
    }

    // Bounced back to CAS login after an automatic submission -> submission failed!
    if (_isSubmittingCas) {
      _isSubmittingCas = false;
      _casAttemptBlockedInRun = true;
      final check = await _inspectCasPage(
        creds.username,
        includeRemoteCheck: false,
      );
      final errText = check?['errorMessage']?.toString().trim() ?? '';
      if (_isFatalAuthErrorText(errText)) {
        await _sessionService?.markAuthCircuitBroken(creds.username);
        _lastCasFailure = AuthInvalidFailure(
          errText.isEmpty ? '账号或密码错误，请在应用中重新登录' : errText,
        );
        debugPrint(
          '[AcademicBridge] CAS bounce-back fatal error: $errText; circuit breaker tripped',
        );
      } else {
        await _sessionService?.recordSecurityFailure(creds.username);
        _lastCasFailure = const CaptchaRequiredFailure(
          '统一认证当前需要安全验证，请使用网页登录完成验证',
        );
        debugPrint(
          '[AcademicBridge] CAS bounce-back without password error (err="$errText"); recorded security failure',
        );
      }
      _completeReady();
      return;
    }

    // Enforce global SessionService guards BEFORE inspecting or submitting credentials
    if (await _sessionService?.isAuthCircuitBroken(creds.username) ?? false) {
      _lastCasFailure = const AuthInvalidFailure('账号或密码错误（已熔断保护），请在应用中重新登录');
      _casAttemptBlockedInRun = true;
      debugPrint(
        '[AcademicBridge] auth circuit breaker active, aborting silent CAS login',
      );
      _completeReady();
      return;
    }

    if (await _sessionService?.isInSecurityCooldown(creds.username) ?? false) {
      _lastCasFailure = const CaptchaRequiredFailure(
        '统一认证当前需要安全验证，请使用网页登录完成验证',
      );
      _casAttemptBlockedInRun = true;
      debugPrint(
        '[AcademicBridge] security cooldown active, aborting silent CAS login',
      );
      _completeReady();
      return;
    }

    if (!(await _sessionService?.canAttemptAutoLogin(creds.username) ?? true)) {
      _lastCasFailure = const SessionExpiredFailure('自动登录频控冷却中，请手动网页登录');
      _casAttemptBlockedInRun = true;
      debugPrint(
        '[AcademicBridge] auto-login rate limit active, aborting silent CAS login',
      );
      _completeReady();
      return;
    }

    try {
      final data = await _inspectCasPage(
        creds.username,
        includeRemoteCheck: true,
      );
      if (data == null || data['remoteCheckFailed'] == true) {
        _casAttemptBlockedInRun = true;
        _lastCasFailure = const SessionExpiredFailure('无法确认统一认证验证状态，已跳过自动登录');
        debugPrint(
          '[AcademicBridge] remote captcha check failed/timed out; fail-safe abort',
        );
        _completeReady();
        return;
      }

      final errText = data['errorMessage']?.toString().trim() ?? '';
      if (data['isNeedCaptcha'] == true ||
          data['hasCaptcha'] == true ||
          _isCaptchaErrorText(errText)) {
        await _sessionService?.recordSecurityFailure(creds.username);
        _lastCasFailure = const CaptchaRequiredFailure(
          '统一认证当前需要滑块或图形验证，请使用网页登录完成验证',
        );
        _casAttemptBlockedInRun = true;
        debugPrint(
          '[AcademicBridge] CAS requires captcha/slider; recorded security failure and aborted silent login',
        );
        _completeReady();
        return;
      }

      if (_isFatalAuthErrorText(errText)) {
        await _sessionService?.markAuthCircuitBroken(creds.username);
        _lastCasFailure = AuthInvalidFailure(errText);
        _casAttemptBlockedInRun = true;
        debugPrint(
          '[AcademicBridge] CAS page shows fatal auth error: $errText; circuit breaker tripped',
        );
        _completeReady();
        return;
      }

      await _sessionService?.recordAutoLoginAttempt(creds.username);
      _isSubmittingCas = true;
      debugPrint(
        '[AcademicBridge] landed on CAS login, automatically filling and submitting credentials',
      );
      final encodedUsername = jsonEncode(creds.username);
      final encodedPassword = jsonEncode(creds.password);
      await _controller.runJavaScript('''
        (function () {
          var username = $encodedUsername;
          var password = $encodedPassword;
          var attempts = 0;

          function scopeRoot() {
            return document.querySelector('.login-main .m-account') ||
              document.querySelector('.login-main') ||
              document;
          }

          function findUsername() {
            var root = scopeRoot();
            return root.querySelector('#username, input[name="username"], input[name="account"], input[name="userName"], input[name="userNo"], input[autocomplete="username"], input[placeholder*="账号"], input[placeholder*="学号"]') ||
              document.getElementById('username');
          }

          function findPassword() {
            var root = scopeRoot();
            return root.querySelector('#password, input[name="password"], input[type="password"], input[autocomplete="current-password"], input[placeholder*="密码"]') ||
              document.getElementById('password');
          }

          function setValue(input, value) {
            input.removeAttribute('readonly');
            var setter = Object.getOwnPropertyDescriptor(
              HTMLInputElement.prototype,
              'value'
            ).set;
            setter.call(input, value);
            input.dispatchEvent(new Event('input', { bubbles: true }));
            input.dispatchEvent(new Event('change', { bubbles: true }));
            input.dispatchEvent(new Event('blur', { bubbles: true }));
            input.dispatchEvent(new FocusEvent('focusout', { bubbles: true }));
          }

          function fillAndSubmit() {
            var userInput = findUsername();
            var passwordInput = findPassword();
            if (!userInput || !passwordInput) return false;
            if (!userInput.value) setValue(userInput, username);
            if (!passwordInput.value) setValue(passwordInput, password);
            var root = scopeRoot();
            var rem = root.querySelector('#rememberMe, input[name="rememberMe"]') ||
              document.getElementById('rememberMe') ||
              document.querySelector('input[name="rememberMe"]');
            if (rem && !rem.checked) {
              rem.click();
              if (!rem.checked) {
                rem.checked = true;
                rem.dispatchEvent(new Event('change', { bubbles: true }));
              }
            }
            var loginRoot = document.querySelector('.login-main') || document;
            var button = loginRoot.querySelector('#login_submit') ||
              loginRoot.querySelector('button[type="submit"]') ||
              loginRoot.querySelector('input[type="submit"]') ||
              document.querySelector('#login_submit') ||
              document.querySelector('button[type="submit"]') ||
              document.querySelector('input[type="submit"]') ||
              Array.prototype.find.call(document.querySelectorAll('button'), function (item) {
                return item.textContent && item.textContent.trim() === '登录';
              });
            if (button && !button.disabled) button.click();
            return true;
          }

          function retry() {
            if (fillAndSubmit() || attempts++ >= 20) return;
            setTimeout(retry, 250);
          }
          retry();
        })();
      ''');
    } catch (e) {
      debugPrint('[AcademicBridge] CAS auto-submit error: $e');
      _isSubmittingCas = false;
      _casAttemptBlockedInRun = true;
      _completeReady();
    }
  }

  late final WebViewController _controller;
  WebViewController get controller => _controller;

  final Map<String, Completer<SchoolHttpResponse>> _pendingRequests = {};
  int _seq = 0;
  bool _isReady = false;
  Completer<void>? _readyCompleter;
  bool _disposed = false;

  bool get isReady => _isReady;

  void _markReady() {
    _isReady = true;
    _isSubmittingCas = false;
    _casAttemptBlockedInRun = false;
    _lastCasFailure = null;
    unawaited(_syncCookiesToStorage());
    _completeReady();
  }

  Future<void> _syncCookiesToStorage() async {
    final creds = _getCredentials?.call();
    final sessionService = _sessionService;
    if (creds == null || sessionService == null) return;
    try {
      final casCookies = await _cookieChannel.invokeMethod<String>(
        'getCookies',
        {'url': 'https://ids.cqjtu.edu.cn/authserver/'},
      );
      if (casCookies != null && casCookies.trim().isNotEmpty) {
        await sessionService.saveCasCookies(creds.username, casCookies.trim());
      }
      final jwgCookies = await _cookieChannel.invokeMethod<String>(
        'getCookies',
        {'url': 'https://jwgln.cqjtu.edu.cn/jsxsd/'},
      );
      if (jwgCookies != null && jwgCookies.trim().isNotEmpty) {
        await sessionService.saveJwgCookies(creds.username, jwgCookies.trim());
      }
    } catch (e) {
      debugPrint('[AcademicBridge] syncCookiesToStorage error: $e');
    }
  }

  Future<void> reloadWithNewSession({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (_disposed) return;
    debugPrint('[AcademicBridge] reloadWithNewSession triggered');
    _isReady = false;
    _isSubmittingCas = false;
    _casAttemptBlockedInRun = false;
    _lastCasFailure = null;
    _readyCompleter = Completer<void>();
    await _controller.loadRequest(
      Uri.parse('https://jwgln.cqjtu.edu.cn/jsxsd/framework/xsMain.jsp'),
    );
    try {
      await _readyCompleter!.future.timeout(timeout);
      debugPrint(
        '[AcademicBridge] reloadWithNewSession completed, isReady=$_isReady',
      );
    } catch (_) {
      debugPrint('[AcademicBridge] reloadWithNewSession timed out');
    } finally {
      _readyCompleter = null;
    }
  }

  Future<void> warmup({Duration timeout = const Duration(seconds: 25)}) async {
    if (_disposed) return;
    final currentUrl = await _controller.currentUrl();
    if (currentUrl != null &&
        currentUrl.contains('jwgln.cqjtu.edu.cn') &&
        !currentUrl.contains('authserver/login') &&
        _isReady) {
      return;
    }
    if (_readyCompleter == null) {
      _readyCompleter = Completer<void>();
      _isReady = false;
      debugPrint('[AcademicBridge] warming up by loading xsMain.jsp');
      await _controller.loadRequest(
        Uri.parse('https://jwgln.cqjtu.edu.cn/jsxsd/framework/xsMain.jsp'),
      );
    }
    try {
      await _readyCompleter!.future.timeout(timeout);
    } catch (_) {
      debugPrint('[AcademicBridge] warmup timed out, proceeding anyway');
    } finally {
      _readyCompleter = null;
    }
  }

  Future<SchoolHttpResponse?> dispatch(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    List<int>? body,
  }) async {
    if (uri.host != 'jwgln.cqjtu.edu.cn') {
      // Fall through to native HttpClient for non-jwgln hosts (CAS, E-card)
      return null;
    }

    final currentUrl = await _controller.currentUrl();
    final onJwgln =
        currentUrl != null &&
        currentUrl.contains('jwgln.cqjtu.edu.cn') &&
        !currentUrl.contains('authserver/login');

    if (!onJwgln || !_isReady) {
      await warmup();
    }

    var postWarmupUrl = await _controller.currentUrl();
    var canFetch =
        postWarmupUrl != null &&
        postWarmupUrl.contains('jwgln.cqjtu.edu.cn') &&
        !postWarmupUrl.contains('authserver/login');

    if (!canFetch) {
      if (_isSubmittingCas) {
        debugPrint(
          '[AcademicBridge] still submitting CAS credentials, waiting for redirect...',
        );
        for (var i = 0; i < 6; i++) {
          await Future.delayed(const Duration(milliseconds: 1000));
          postWarmupUrl = await _controller.currentUrl();
          if (postWarmupUrl != null &&
              postWarmupUrl.contains('jwgln.cqjtu.edu.cn') &&
              !postWarmupUrl.contains('authserver/login')) {
            canFetch = true;
            break;
          }
        }
      }
    }

    if (!canFetch) {
      debugPrint(
        '[AcademicBridge] not on jwgln origin (current: $postWarmupUrl); '
        'throwing ${_lastCasFailure?.runtimeType ?? BotChallengeFailure}',
      );
      throw _lastCasFailure ?? const BotChallengeFailure();
    }

    final id = 'req_${++_seq}';
    final completer = Completer<SchoolHttpResponse>();
    _pendingRequests[id] = completer;

    final bodyStr = body != null
        ? utf8.decode(body, allowMalformed: true)
        : null;
    final headersMap = <String, String>{...?headers};
    if (bodyStr != null &&
        !headersMap.containsKey('content-type') &&
        !headersMap.containsKey('Content-Type')) {
      headersMap['content-type'] = 'application/x-www-form-urlencoded';
    }

    debugPrint('[AcademicBridge] dispatching $method ${uri.path} (id=$id)');
    final script = _buildFetchScript(
      id,
      uri.toString(),
      method,
      headersMap,
      bodyStr,
    );

    try {
      await _controller.runJavaScript(script);
      final response = await completer.future.timeout(
        const Duration(seconds: 25),
        onTimeout: () {
          _pendingRequests.remove(id);
          throw TimeoutException('教务系统请求超时 (URL: ${uri.path})');
        },
      );

      // Sync active session cookies from Android CookieManager into SchoolHttpResponse
      // so DirectSchoolCampusGateway's ManualCookieJar and SessionStore are kept fresh.
      try {
        final cookieStr = await _cookieChannel.invokeMethod<String>(
          'getCookies',
          {'url': 'https://jwgln.cqjtu.edu.cn/jsxsd/'},
        );
        if (cookieStr != null && cookieStr.isNotEmpty) {
          final cookies = _parseCookies(cookieStr);
          if (cookies.isNotEmpty) {
            return SchoolHttpResponse(
              statusCode: response.statusCode,
              headers: response.headers,
              body: response.body,
              cookies: cookies,
            );
          }
        }
      } catch (e) {
        debugPrint('[AcademicBridge] cookie sync error: $e');
      }

      return response;
    } catch (e) {
      _pendingRequests.remove(id);
      rethrow;
    }
  }

  static List<Cookie> _parseCookies(String cookieStr) {
    final cookies = <Cookie>[];
    for (final part in cookieStr.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final eqIdx = trimmed.indexOf('=');
      if (eqIdx <= 0) continue;
      final name = trimmed.substring(0, eqIdx).trim();
      final value = trimmed.substring(eqIdx + 1).trim();
      if (name.isEmpty) continue;
      try {
        cookies.add(Cookie(name, value));
      } catch (_) {}
    }
    return cookies;
  }

  void _onMessageReceived(JavaScriptMessage message) {
    try {
      final data = jsonDecode(message.message) as Map<String, dynamic>;
      final id = data['id'] as String;
      if (data['type'] == 'cas_check') {
        final checkCompleter = _pendingCasChecks.remove(id);
        if (checkCompleter != null && !checkCompleter.isCompleted) {
          checkCompleter.complete(data);
        }
        return;
      }
      final completer = _pendingRequests.remove(id);
      if (completer == null) return;

      if (data.containsKey('error')) {
        final err = data['error'].toString();
        debugPrint('[AcademicBridge] request $id failed with JS error: $err');
        if (err.contains('Failed to fetch') ||
            err.contains('NetworkError') ||
            err.contains('TypeError')) {
          completer.completeError(const NetworkFailure('教务网络请求异常，请稍后重试'));
        } else {
          completer.completeError(Exception(err));
        }
      } else {
        final status = data['status'] as int;
        final headers =
            (data['headers'] as Map<String, dynamic>?)?.map(
              (k, v) => MapEntry(k.toLowerCase(), v.toString()),
            ) ??
            {};
        final body = data['body'] as String? ?? '';
        debugPrint(
          '[AcademicBridge] request $id completed with status=$status bodyLen=${body.length}',
        );
        completer.complete(
          SchoolHttpResponse(statusCode: status, headers: headers, body: body),
        );
      }
    } catch (e) {
      debugPrint('[AcademicBridge] failed to parse message: $e');
    }
  }

  String _buildFetchScript(
    String id,
    String url,
    String method,
    Map<String, String> headers,
    String? body,
  ) {
    final headersJson = jsonEncode(headers);
    final bodyJson = body != null ? jsonEncode(body) : 'null';
    return '''
(function() {
  var id = "$id";
  var url = "$url";
  var method = "$method";
  var headers = $headersJson;
  var body = $bodyJson;

  var options = {
    method: method,
    headers: headers,
    credentials: "include",
    redirect: "follow"
  };
  if (body !== null && method !== "GET" && method !== "HEAD") {
    options.body = body;
  }

  fetch(url, options)
    .then(function(res) {
      return res.text().then(function(text) {
        var h = {};
        try {
          res.headers.forEach(function(val, key) {
            h[key.toLowerCase()] = val;
          });
        } catch (_) {}
        AcademicBridgeChannel.postMessage(JSON.stringify({
          id: id,
          status: res.status,
          headers: h,
          body: text
        }));
      });
    })
    .catch(function(err) {
      AcademicBridgeChannel.postMessage(JSON.stringify({
        id: id,
        error: String(err)
      }));
    });
})();
''';
  }

  void dispose() {
    _disposed = true;
    for (final completer in _pendingRequests.values) {
      if (!completer.isCompleted) {
        completer.completeError(Exception('AcademicWebBridge disposed'));
      }
    }
    _pendingRequests.clear();
    for (final completer in _pendingCasChecks.values) {
      if (!completer.isCompleted) {
        completer.complete(<String, dynamic>{
          'remoteCheckFailed': true,
          'errorMessage': 'disposed',
        });
      }
    }
    _pendingCasChecks.clear();
  }
}
