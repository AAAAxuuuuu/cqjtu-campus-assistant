import 'dart:async';
import 'dart:convert';

import 'package:campus_platform/services/session_service.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../utils/providers.dart';
import '../utils/campus_error_message.dart';
import '../services/academic_web_bridge.dart';

String _redactUsername(String value) {
  final trimmed = value.trim();
  if (trimmed.length <= 4) return 'user_****';
  return 'user_${trimmed.substring(0, 2)}****${trimmed.substring(trimmed.length - 2)}';
}

/// Silently warms up h-zove-token in background after user login.
/// It stays hidden in widget tree and does not block entering main pages.
class SilentZoveTokenBootstrapper extends ConsumerStatefulWidget {
  const SilentZoveTokenBootstrapper({super.key});

  @override
  ConsumerState<SilentZoveTokenBootstrapper> createState() =>
      _SilentZoveTokenBootstrapperState();
}

class _SilentZoveTokenBootstrapperState
    extends ConsumerState<SilentZoveTokenBootstrapper> {
  static const _loginUrl =
      'https://ids.cqjtu.edu.cn/authserver/login?service=https%3A%2F%2Fjwgln.cqjtu.edu.cn%2Fjsxsd%2Fsso.jsp';
  static const _ecardEntryUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/payele';
  static const _studentIndexUrl =
      'https://zhxg.cqjtu.edu.cn/mobile/stuhall/studentindex';
  static const _casCookieUrl = 'https://ids.cqjtu.edu.cn/authserver/';
  static const _jwgCookieUrl = 'https://jwgln.cqjtu.edu.cn/jsxsd/';
  static const _ecardCookieUrl = 'https://ecard.cqjtu.edu.cn/epay/h5/';
  static const _cookieChannel = MethodChannel('campus_app/cookie_manager');

  late final WebViewController _controller;
  Completer<void>? _pageLoadCompleter;
  Completer<void>? _casRedirectCompleter;
  Completer<String>? _tokenCompleter;
  String? _capturedZoveToken;

  bool _running = false;
  bool _hasSubmittedCasThisRun = false;
  DateTime? _lastFailureCooldown;

  @override
  void initState() {
    super.initState();
    ref.listenManual<int>(zoveTokenRefreshProvider, (_, next) {
      unawaited(_maybeStart(force: true));
    });
    _controller = WebViewController()
      // Without this the WAF cookie would be minted under Android's default
      // mobile UA while the Dart client replays it as desktop Chrome, and 瑞数
      // binds its cookie to the solving UA — every silent refresh would be
      // re-challenged.
      ..setUserAgent(campusWebUserAgent)
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'ZoveToken',
        onMessageReceived: (msg) {
          final token = msg.message.trim();
          if (token.isEmpty) return;
          _capturedZoveToken = token;
          if (!(_tokenCompleter?.isCompleted ?? true)) {
            _tokenCompleter?.complete(token);
          }
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {},
          onPageFinished: (url) async {
            if (!(_pageLoadCompleter?.isCompleted ?? true)) {
              _pageLoadCompleter?.complete();
            }
            if (!(_casRedirectCompleter?.isCompleted ?? true)) {
              _casRedirectCompleter?.complete();
            }
            await _controller.runJavaScript(_hookScript);
            if (url.contains('ids.cqjtu.edu.cn/authserver/login')) {
              final creds = ref.read(credentialsProvider);
              if (creds != null) {
                await _handleCasLoginPage(creds.username, creds.password);
              }
            }
            if (Uri.tryParse(url)?.host.toLowerCase() == 'zhxg.cqjtu.edu.cn') {
              final creds = ref.read(credentialsProvider);
              if (creds != null) {
                await _autofillZhxgAndSubmit(creds.username, creds.password);
              }
            }
          },
        ),
      );
  }

  Future<void> _maybeStart({bool force = false}) async {
    if (_running) return;
    if (_lastFailureCooldown != null &&
        DateTime.now().isBefore(_lastFailureCooldown!)) {
      return;
    }
    final creds = ref.read(credentialsProvider);
    if (creds == null) return;

    final sessionService = ref.read(sessionServiceProvider);
    if (!force) {
      final shouldRefresh = await _shouldRefreshArtifacts(
        creds.username,
        sessionService,
      );
      if (!shouldRefresh) return;
    }

    _running = true;
    _hasSubmittedCasThisRun = false;
    unawaited(_bootstrap(creds.username, sessionService));
  }

  Future<bool> _shouldRefreshArtifacts(
    String username,
    SessionService sessionService,
  ) async {
    if (await _isArtifactMissingOrStale(
      valueLoader: () => sessionService.loadTicket(username),
      updatedAtLoader: () => sessionService.loadTicketUpdatedAt(username),
      maxAge: SystemDomain.schedule.freshness,
    )) {
      return true;
    }

    if (await _isArtifactMissingOrStale(
      valueLoader: () => sessionService.loadCasCookies(username),
      updatedAtLoader: () => sessionService.loadCasCookiesUpdatedAt(username),
      maxAge: SystemDomain.schedule.freshness,
    )) {
      return true;
    }

    if (await _isArtifactMissingOrStale(
      valueLoader: () => sessionService.loadJwgCookies(username),
      updatedAtLoader: () => sessionService.loadJwgCookiesUpdatedAt(username),
      maxAge: SystemDomain.schedule.freshness,
    )) {
      return true;
    }

    if (await _isArtifactMissingOrStale(
      valueLoader: () => sessionService.loadEcardCookies(username),
      updatedAtLoader: () => sessionService.loadEcardCookiesUpdatedAt(username),
      maxAge: SystemDomain.oneCard.freshness,
    )) {
      return true;
    }

    return _isArtifactMissingOrStale(
      valueLoader: () => sessionService.loadZoveToken(username),
      updatedAtLoader: () => sessionService.loadZoveTokenUpdatedAt(username),
      maxAge: SystemDomain.leave.freshness,
    );
  }

  Future<bool> _isArtifactMissingOrStale({
    required Future<String?> Function() valueLoader,
    required Future<int?> Function() updatedAtLoader,
    required Duration maxAge,
  }) async {
    final value = (await valueLoader())?.trim() ?? '';
    if (value.isEmpty) return true;

    final updatedAt = await updatedAtLoader();
    if (updatedAt == null) return true;

    final age = DateTime.now().millisecondsSinceEpoch - updatedAt;
    return age >= maxAge.inMilliseconds;
  }

  Future<void> _bootstrap(
    String username,
    SessionService sessionService,
  ) async {
    var updated = false;
    try {
      updated = await _refreshCookieArtifacts(username, sessionService);

      _capturedZoveToken = null;
      _tokenCompleter = Completer<String>();
      await _loadAndWait(_studentIndexUrl);
      await _controller.runJavaScript(_hookScript);
      await _loadAndWait(_studentIndexUrl);

      final token = await _waitForToken(timeout: const Duration(seconds: 8));
      if (token != null && token.isNotEmpty) {
        await sessionService.saveZoveToken(username, token);
        debugPrint(
          '[SilentZoveToken] refreshed token for ${_redactUsername(username)} '
          '(length=${token.length})',
        );
        updated = true;
      }
    } catch (error) {
      debugPrint(
        '[SilentZoveToken] bootstrap failed: ${formatCampusError(error)}',
      );
    } finally {
      _running = false;
      if (mounted && updated) {
        unawaited(ref.read(academicWebBridgeProvider).reloadWithNewSession());
        ref.read(sessionUpdateProvider.notifier).triggerRefresh();
      }
    }
  }

  Future<bool> _refreshCookieArtifacts(
    String username,
    SessionService sessionService,
  ) async {
    var updated = false;
    try {
      await _loadAndWait(_loginUrl);

      final casCookies = await _readCookies(_casCookieUrl);
      if (casCookies.isNotEmpty) {
        await sessionService.saveCasCookies(username, casCookies);
        updated = true;
      }

      final jwgCookies = await _readCookies(_jwgCookieUrl);
      if (jwgCookies.isNotEmpty && _hasServiceSession(jwgCookies)) {
        await sessionService.saveJwgCookies(username, jwgCookies);
        updated = true;
      } else if (jwgCookies.isNotEmpty) {
        debugPrint(
          '[SilentZoveToken] skip saving jwgCookies: no service session in cookies',
        );
      }

      await _loadAndWait(_ecardEntryUrl);
      final ecardCookies = await _readCookies(_ecardCookieUrl);
      if (ecardCookies.isNotEmpty) {
        await sessionService.saveEcardCookies(username, ecardCookies);
        updated = true;
      }
    } catch (error) {
      debugPrint(
        '[SilentZoveToken] cookie refresh failed: ${formatCampusError(error)}',
      );
    }
    return updated;
  }

  Future<String> _readCookies(String url) async {
    final cookies = await _cookieChannel.invokeMethod<String>('getCookies', {
      'url': url,
    });
    return cookies?.trim() ?? '';
  }

  bool _hasServiceSession(String cookieHeader) {
    final names = cookieHeader
        .split(';')
        .map((pair) {
          final separator = pair.indexOf('=');
          return separator <= 0 ? '' : pair.substring(0, separator).trim();
        })
        .where((name) => name.isNotEmpty)
        .map((name) => name.toLowerCase())
        .toSet();
    return names.any(
      (name) =>
          name == 'jsessionid' ||
          name == 'session' ||
          name.startsWith('bzb_') ||
          name.contains('jsxsd'),
    );
  }

  Future<void> _handleCasLoginPage(String username, String password) async {
    if (_hasSubmittedCasThisRun) {
      debugPrint(
        '[SilentZoveToken] CAS login already attempted in this run; setting 30-min cooldown to prevent loops',
      );
      _lastFailureCooldown = DateTime.now().add(const Duration(minutes: 30));
      _running = false;
      return;
    }

    // 1. 检查页面中是否有图形验证码或显式错误提示
    final pageCheckResult = await _checkCasPageSecurity();
    if (pageCheckResult.hasCaptcha) {
      debugPrint(
        '[SilentZoveToken] CAS page requires CAPTCHA; aborting silent login to avoid lockout',
      );
      _lastFailureCooldown = DateTime.now().add(const Duration(minutes: 15));
      _running = false;
      return;
    }

    if (pageCheckResult.hasFatalError) {
      debugPrint(
        '[SilentZoveToken] CAS page shows error: ${pageCheckResult.errorMessage}; aborting',
      );
      _lastFailureCooldown = DateTime.now().add(const Duration(minutes: 30));
      _running = false;
      return;
    }

    // 2. 检查 1 小时内自动登录频控（最多 2 次，间隔 15 分钟）
    final sessionService = ref.read(sessionServiceProvider);
    final canAttempt = await sessionService.canAttemptAutoLogin(username);
    if (!canAttempt) {
      debugPrint(
        '[SilentZoveToken] 1-hour auto-login limit (2/hr, 15-min interval) exceeded for ${_redactUsername(username)}; '
        'aborting silent background attempt',
      );
      _lastFailureCooldown = DateTime.now().add(const Duration(minutes: 30));
      _running = false;
      return;
    }

    // 3. 记录一次尝试并自动填表提交，等待重定向结果
    _hasSubmittedCasThisRun = true;
    await sessionService.recordAutoLoginAttempt(username);
    debugPrint(
      '[SilentZoveToken] Submitting credentials on CAS login page for ${_redactUsername(username)}',
    );
    _casRedirectCompleter = Completer<void>();
    await _autofillAndSubmit(username, password);
    try {
      await _casRedirectCompleter!.future.timeout(const Duration(seconds: 15));
    } catch (_) {
      debugPrint('[SilentZoveToken] CAS login redirection wait timed out');
    } finally {
      _casRedirectCompleter = null;
    }
  }

  Future<({bool hasCaptcha, bool hasFatalError, String errorMessage})>
  _checkCasPageSecurity() async {
    try {
      final jsResult = await _controller.runJavaScriptReturningResult(r'''
        (function() {
          var isNeedCaptcha = false;
          if (typeof window.needCaptcha !== 'undefined' && (window.needCaptcha === true || window.needCaptcha === '1' || window.needCaptcha === 1)) {
            isNeedCaptcha = true;
          }
          var captchaDiv = document.getElementById('captchaDiv') || document.getElementById('cAuthCode') || document.getElementById('sliderCaptchaDiv');
          if (captchaDiv) {
            var style = window.getComputedStyle(captchaDiv);
            var isVisible = style.display !== 'none' && style.visibility !== 'hidden' && !captchaDiv.classList.contains('hide');
            var captchaImg = document.getElementById('captchaImg');
            var hasImgSrc = captchaImg && captchaImg.getAttribute('src') && captchaImg.getAttribute('src').length > 0;
            if (isVisible && (hasImgSrc || isNeedCaptcha)) {
              isNeedCaptcha = true;
            }
          }
          var errText = '';
          var errSelectors = [
            '.login-main #showErrorTip',
            '#showErrorTip',
            '#msg',
            '.auth_error',
            '.show_error',
            '#showErrorMsg',
            '.errors'
          ];
          for (var i = 0; i < errSelectors.length; i++) {
            var nodes = document.querySelectorAll(errSelectors[i]);
            for (var j = 0; j < nodes.length; j++) {
              var text = (nodes[j].textContent || '').trim();
              if (text.length > 0) {
                errText = text;
                break;
              }
            }
            if (errText.length > 0) break;
          }
          var isFatal = errText.indexOf('锁定') !== -1 ||
            errText.indexOf('冻结') !== -1 ||
            errText.indexOf('错误') !== -1 ||
            errText.indexOf('无效') !== -1;
          return JSON.stringify({
            hasCaptcha: Boolean(isNeedCaptcha),
            hasFatalError: Boolean(isFatal),
            errorMessage: errText
          });
        })()
      ''');
      final normalized = _normalizeJsString(jsResult);
      if (normalized != null && normalized.isNotEmpty) {
        final data = jsonDecode(normalized) as Map<String, dynamic>;
        return (
          hasCaptcha: data['hasCaptcha'] as bool? ?? false,
          hasFatalError: data['hasFatalError'] as bool? ?? false,
          errorMessage: data['errorMessage'] as String? ?? '',
        );
      }
    } catch (e) {
      debugPrint('[SilentZoveToken] security check error: $e');
    }
    return (hasCaptcha: false, hasFatalError: false, errorMessage: '');
  }

  Future<void> _autofillAndSubmit(String username, String password) async {
    final encodedUsername = jsonEncode(username);
    final encodedPassword = jsonEncode(password);
    await _controller.runJavaScript('''
      (function () {
        var username = $encodedUsername;
        var password = $encodedPassword;
        var attempts = 0;

        function findUsername() {
          return document.getElementById('username') ||
            document.querySelector('input[name="username"], input[name="account"], input[name="userName"], input[name="userNo"], input[autocomplete="username"], input[placeholder*="账号"], input[placeholder*="学号"]');
        }

        function findPassword() {
          return document.getElementById('password') ||
            document.querySelector('input[name="password"], input[type="password"], input[autocomplete="current-password"], input[placeholder*="密码"]');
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
          var rem = document.getElementById('rememberMe') || document.querySelector('input[name="rememberMe"]');
          if (rem && !rem.checked) {
            rem.click();
            if (!rem.checked) {
              rem.checked = true;
              rem.dispatchEvent(new Event('change', { bubbles: true }));
            }
          }
          var button = document.querySelector('#login_submit') ||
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
  }

  Future<void> _autofillZhxgAndSubmit(String username, String password) async {
    final encodedUsername = jsonEncode(username);
    final encodedPassword = jsonEncode(password);
    await _controller.runJavaScript('''
      (function () {
        var username = $encodedUsername;
        var password = $encodedPassword;
        var attempts = 0;

        function findUsername() {
          return document.getElementById('username') ||
            document.querySelector('input[name="username"], input[name="account"], input[name="userName"], input[name="userNo"], input[autocomplete="username"], input[placeholder*="账号"], input[placeholder*="学号"]');
        }

        function findPassword() {
          return document.getElementById('password') ||
            document.querySelector('input[name="password"], input[type="password"], input[autocomplete="current-password"], input[placeholder*="密码"]');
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
          var rem = document.getElementById('rememberMe') || document.querySelector('input[name="rememberMe"]');
          if (rem && !rem.checked) {
            rem.click();
            if (!rem.checked) {
              rem.checked = true;
              rem.dispatchEvent(new Event('change', { bubbles: true }));
            }
          }
          var button = document.querySelector('#login_submit') ||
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
  }

  Future<void> _loadAndWait(String url) async {
    _pageLoadCompleter = Completer<void>();
    await _controller.loadRequest(Uri.parse(url));
    await _pageLoadCompleter!.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
  }

  Future<String?> _waitForToken({required Duration timeout}) async {
    final completer = _tokenCompleter;
    if (completer != null) {
      final token = await completer.future.timeout(
        timeout,
        onTimeout: () => '',
      );
      if (token.isNotEmpty) return token;
    }
    return _capturedZoveToken ?? _readToken();
  }

  Future<String?> _readToken() async {
    final jsResult = await _controller.runJavaScriptReturningResult('''
      (function() {
        try {
          return localStorage.getItem("zoveToken") || window.__zoveToken || "";
        } catch (e) {
          return "";
        }
      })();
    ''');
    return _normalizeJsString(jsResult);
  }

  String? _normalizeJsString(Object? value) {
    if (value == null) return null;
    var text = value.toString().trim();
    if (text == 'null' || text == 'undefined') return null;
    if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
      text = text.substring(1, text.length - 1);
    }
    text = text.replaceAll(r'\"', '"').replaceAll(r'\n', '\n').trim();
    return text.isEmpty ? null : text;
  }

  @override
  Widget build(BuildContext context) {
    return Offstage(
      offstage: true,
      child: SizedBox(
        width: 1,
        height: 1,
        child: WebViewWidget(controller: _controller),
      ),
    );
  }
}

const String _hookScript = r'''
(() => {
  if (window.__zove_hooked__) return;
  window.__zove_hooked__ = true;

  function report(t) {
    if (!t) return;
    localStorage.setItem("zoveToken", t);
    window.__zoveToken = t;
    try { ZoveToken.postMessage(t); } catch (_) {}
  }

  const oldFetch = window.fetch;
  const oldSetHeader = XMLHttpRequest.prototype.setRequestHeader;

  window.fetch = function (input, init) {
    try {
      const req = input instanceof Request ? input : new Request(input, init);
      report(req.headers.get("h-zove-token"));
    } catch (_) {}
    return oldFetch.apply(this, arguments);
  };

  XMLHttpRequest.prototype.setRequestHeader = function (k, v) {
    if (String(k).toLowerCase() === "h-zove-token") report(v);
    return oldSetHeader.apply(this, arguments);
  };
})();
''';
