import 'dart:async';
import 'dart:convert';

import 'package:campus_platform/services/session_service.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../widgets/error_view.dart';
import '../widgets/glass_surface.dart';
import '../widgets/spinning_refresh_button.dart';
import '../utils/providers.dart';
import '../services/webview_session_scope.dart';

class LeaveApplyPage extends ConsumerStatefulWidget {
  const LeaveApplyPage({super.key});

  @override
  ConsumerState<LeaveApplyPage> createState() => _LeaveApplyPageState();
}

class _LeaveApplyPageState extends ConsumerState<LeaveApplyPage> {
  static const _studentIndexUrl =
      'https://zhxg.cqjtu.edu.cn/mobile/stuhall/studentindex';
  static const _mobileLeaveUrl =
      'https://zhxg.cqjtu.edu.cn/mobile/leave/applyList';

  late final WebViewController _controller;
  Completer<void>? _pageLoadCompleter;
  String _lastUrl = '';
  Completer<String>? _tokenCompleter;
  String? _capturedZoveToken;

  bool _booting = true;
  bool _loadingPage = true;
  bool _canGoBack = false;

  /// 见 build() 中的说明：防止重定向链把用户困在页面里。
  int _backAttempts = 0;
  String? _urlAtLastBackAttempt;
  DateTime? _lastBackAttemptTime;
  static const _maxBackAttempts = 2;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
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
      ..addJavaScriptChannel(
        'LeaveAutofill',
        onMessageReceived: (msg) {
          debugPrint('[LeaveApply] credential fields filled: ${msg.message}');
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            _lastUrl = url;
            if (mounted) setState(() => _loadingPage = true);
          },
          onPageFinished: (url) async {
            _lastUrl = url;
            if (!(_pageLoadCompleter?.isCompleted ?? true)) {
              _pageLoadCompleter?.complete();
            }
            await _controller.runJavaScript(_tokenHookScript);
            if (_shouldAutofillKnownCredentials(url)) {
              await _autofillKnownCredentials();
            }
            final canGoBack = await _controller.canGoBack();
            if (mounted) {
              setState(() {
                _loadingPage = false;
                _canGoBack = canGoBack;
                // Reached a new page: restore the back budget so ordinary
                // navigation never spends it.
                if (url != _urlAtLastBackAttempt) {
                  _backAttempts = 0;
                  _urlAtLastBackAttempt = null;
                }
              });
            }
          },
        ),
      );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _openLeaveSite();
    });
  }

  Future<void> _openLeaveSite() async {
    if (mounted) {
      setState(() {
        _booting = true;
        _loadingPage = true;
        _error = null;
      });
    }

    try {
      final creds = ref.read(credentialsProvider);
      if (creds == null) throw Exception('Please login first.');

      final runtimeMode = ref.read(campusRuntimeModeProvider);
      final sessionService = ref.read(sessionServiceProvider);
      final username = creds.username;
      await WebViewSessionScope.resetForAccount(_controller, username);

      var zoveToken = await _resolveZoveToken(
        username: username,
        sessionService: sessionService,
        forceRefresh: false,
      );
      if (zoveToken == null || zoveToken.isEmpty) {
        await _loadAndWait(_studentIndexUrl);
        return;
      }

      var opened = await _tryOpenLeaveDirect(zoveToken);
      if (!opened) {
        zoveToken = await _resolveZoveToken(
          username: username,
          sessionService: sessionService,
          forceRefresh: true,
        );
        if (zoveToken != null && zoveToken.isNotEmpty) {
          opened = await _tryOpenLeaveDirect(zoveToken);
        }
      }
      if (opened) return;

      if (runtimeMode != CampusRuntimeMode.selfHosted) {
        await _loadAndWait(_studentIndexUrl);
        return;
      }

      final api = ref.read(apiServiceProvider);
      final sessionManager = ref.read(sessionManagerProvider);

      // Fallback: keep backend entry flow as a compatibility path.
      var result = await sessionManager.runWithRecovery(
        domain: SystemDomain.leave,
        username: username,
        request: (sessionId) => api.enterLeaveApplyList(
          username,
          sessionId: sessionId,
          zoveToken: zoveToken!,
        ),
      );

      if (result.tokenExpired) {
        zoveToken = await _resolveZoveToken(
          username: username,
          sessionService: sessionService,
          forceRefresh: true,
        );
        if (zoveToken == null || zoveToken.isEmpty) {
          await _loadAndWait(_studentIndexUrl);
          return;
        }

        result = await sessionManager.runWithRecovery(
          domain: SystemDomain.leave,
          username: username,
          forceRefresh: true,
          request: (sessionId) => api.enterLeaveApplyList(
            username,
            sessionId: sessionId,
            zoveToken: zoveToken!,
          ),
        );
      }

      if (!result.success) {
        throw Exception(
          result.msg.isEmpty ? 'Failed to enter leave module.' : result.msg,
        );
      }

      await _loadAndWait(
        _mobileLeaveUrl,
        headers: {'h-zove-token': zoveToken!},
      );
    } on ManualVerificationRequiredException catch (error) {
      _error =
          '${error.domain.displayName} requires manual verification before loading leave page.';
    } on ApiException catch (error) {
      _error = 'Request failed: ${error.message} (code=${error.code})';
    } catch (error) {
      _error = error.toString();
    } finally {
      if (mounted) {
        setState(() {
          _booting = false;
          if (_error != null) _loadingPage = false;
        });
      }
    }
  }

  Future<String?> _resolveZoveToken({
    required String username,
    required SessionService sessionService,
    required bool forceRefresh,
  }) async {
    if (!forceRefresh) {
      final cached = await sessionService.loadZoveToken(username);
      final token = cached?.trim() ?? '';
      if (token.isNotEmpty) {
        final updatedAt = await sessionService.loadZoveTokenUpdatedAt(username);
        if (updatedAt == null) return token;
        final ageMs = DateTime.now().millisecondsSinceEpoch - updatedAt;
        if (ageMs < SystemDomain.leave.freshness.inMilliseconds) {
          return token;
        }
      }
    }

    final token = await _extractZoveTokenFromWebView();
    if (token != null && token.isNotEmpty) {
      await sessionService.saveZoveToken(username, token);
      return token;
    }
    return null;
  }

  Future<String?> _extractZoveTokenFromWebView() async {
    _capturedZoveToken = null;
    _tokenCompleter = Completer<String>();

    await _loadAndWait(_studentIndexUrl);
    if (_capturedZoveToken != null && _capturedZoveToken!.isNotEmpty) {
      return _capturedZoveToken;
    }
    final cached = await _readTokenFromPage();
    if (cached != null && cached.isNotEmpty) return cached;

    await _installTokenHook();

    // Reload once to trigger gateway requests after hook installation.
    await _reloadAndWait();
    final captured = await _waitForToken(timeout: const Duration(seconds: 6));
    if (captured != null && captured.isNotEmpty) {
      return captured;
    }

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

  Future<bool> _tryOpenLeaveDirect(String zoveToken) async {
    await _loadAndWait(_mobileLeaveUrl, headers: {'h-zove-token': zoveToken});
    if (_isLeavePage(_lastUrl)) return true;
    if (_isAuthRedirect(_lastUrl)) return false;
    return _isLeavePage(_lastUrl);
  }

  bool _isLeavePage(String url) =>
      url.contains('zhxg.cqjtu.edu.cn/mobile/leave');

  bool _isAuthRedirect(String url) =>
      url.contains('ids.cqjtu.edu.cn/authserver/login') ||
      url.contains('zhxg.cqjtu.edu.cn/mobile/sso') ||
      _shouldAutofillKnownCredentials(url);

  bool _shouldAutofillKnownCredentials(String url) =>
      url.contains('ids.cqjtu.edu.cn/authserver/login') ||
      Uri.tryParse(url)?.host.toLowerCase() == 'zhxg.cqjtu.edu.cn';

  Future<void> _autofillKnownCredentials() async {
    final credentials = ref.read(credentialsProvider);
    if (credentials == null || credentials.password.trim().isEmpty) return;

    final username = jsonEncode(credentials.username);
    final password = jsonEncode(credentials.password);
    await _controller.runJavaScript('''
      (function () {
        var username = $username;
        var password = $password;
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

        function fill() {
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
          try { LeaveAutofill.postMessage('username,password'); } catch (_) {}
          return true;
        }

        function retry() {
          if (fill() || attempts++ >= 20) return;
          setTimeout(retry, 250);
        }
        retry();
      })();
    ''');
  }

  Future<void> _installTokenHook() async {
    final creds = ref.read(credentialsProvider);
    if (creds != null && _isAuthRedirect(_lastUrl)) {
      await _autofillKnownCredentials();
    }

    await _controller.runJavaScript(_tokenHookScript);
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
    return _capturedZoveToken ?? _readTokenFromPage();
  }

  Future<String?> _readTokenFromPage() async {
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

  Future<void> _loadAndWait(String url, {Map<String, String>? headers}) async {
    _pageLoadCompleter = Completer<void>();
    await _controller.loadRequest(
      Uri.parse(url),
      headers: headers ?? const <String, String>{},
    );
    await _pageLoadCompleter!.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
  }

  Future<void> _reloadAndWait() async {
    _pageLoadCompleter = Completer<void>();
    await _controller.runJavaScript('location.reload();');
    await _pageLoadCompleter!.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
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

  Future<void> _handleBackGesture() async {
    final now = DateTime.now();
    final isRapid =
        _lastBackAttemptTime != null &&
        now.difference(_lastBackAttemptTime!) <
            const Duration(milliseconds: 1500);
    _lastBackAttemptTime = now;

    final currentUrl = await _controller.currentUrl();
    if (isRapid ||
        (currentUrl != null && currentUrl == _urlAtLastBackAttempt)) {
      _backAttempts++;
    } else {
      _backAttempts = 1;
      _urlAtLastBackAttempt = currentUrl;
    }

    if (_backAttempts >= _maxBackAttempts) {
      // pop(), not maybePop(): maybePop would re-enter this same PopScope
      // callback before `canPop` rebuilds, recursing forever.
      if (mounted) Navigator.of(context).pop();
      return;
    }

    await _controller.goBack();
  }

  Widget _buildLeading(BuildContext context) {
    if (!_canGoBack) {
      return IconButton(
        icon: const Icon(Icons.arrow_back),
        tooltip: '退出',
        onPressed: () => Navigator.of(context).pop(),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: '后退',
          padding: const EdgeInsets.only(left: 12, right: 4),
          constraints: const BoxConstraints(minWidth: 36),
          onPressed: _handleBackGesture,
        ),
        IconButton(
          icon: const Icon(Icons.close),
          tooltip: '退出',
          padding: const EdgeInsets.only(left: 4, right: 8),
          constraints: const BoxConstraints(minWidth: 36),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // Let the back gesture walk the embedded site's own history first, so
    // navigating into a leave form and swiping back returns to the list
    // instead of leaving the feature entirely.
    //
    // The attempt budget is the escape hatch: this site is behind CAS, and a
    // redirect chain can bounce goBack() straight back to where it started,
    // which would otherwise make the page impossible to leave.
    return PopScope(
      canPop: !_canGoBack || _backAttempts >= _maxBackAttempts,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackGesture();
      },
      child: _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    return Scaffold(
      appBar: GlassAppBar(
        title: const Text('请假申请'),
        leading: _buildLeading(context),
        leadingWidth: _canGoBack ? 88.0 : null,
        actions: [
          SpinningRefreshButton(onPressed: _booting ? null : _openLeaveSite),
        ],
      ),
      body: Stack(
        children: [
          if (_error != null)
            ErrorView(message: _error!, onRetry: _openLeaveSite)
          else
            WebViewWidget(controller: _controller),
          if (_booting || _loadingPage)
            const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }
}

const String _tokenHookScript = r'''
(function () {
  if (window.__zove_hooked__) return;
  window.__zove_hooked__ = true;

  function report(t) {
    if (!t) return;
    localStorage.setItem("zoveToken", t);
    window.__zoveToken = t;
    try { ZoveToken.postMessage(t); } catch (_) {}
  }

  const oldFetch = window.fetch;
  window.fetch = function(input, init) {
    try {
      const req = input instanceof Request ? input : new Request(input, init);
      report(req.headers.get('h-zove-token'));
    } catch (_) {}
    return oldFetch.apply(this, arguments);
  };

  const oldSetHeader = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.setRequestHeader = function(k, v) {
    if (String(k).toLowerCase() === 'h-zove-token') report(v);
    return oldSetHeader.apply(this, arguments);
  };
})();
''';
