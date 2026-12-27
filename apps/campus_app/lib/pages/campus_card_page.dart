import 'dart:async';

import 'package:webview_flutter/webview_flutter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:data/data.dart';
import '../theme/app_theme.dart';
import '../utils/campus_error_message.dart';
import '../utils/providers.dart';
import '../widgets/app_button.dart';
import '../widgets/app_entrance.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/background_refresh_banner.dart';
import '../widgets/glass_surface.dart';
import 'webview_login_page.dart';

class CampusCardPage extends ConsumerStatefulWidget {
  const CampusCardPage({super.key, this.scrollToQr = false});

  final bool scrollToQr;

  @override
  ConsumerState<CampusCardPage> createState() => _CampusCardPageState();
}

class _CampusCardPageState extends ConsumerState<CampusCardPage> {
  final _controller = ScrollController();
  int _handledQrScrollSignal = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.scrollToQr) {
        _scrollToQr();
      }
      _autoRefreshCardData(refreshPayCode: true);
    });
  }

  void _autoRefreshCardData({bool refreshPayCode = true}) {
    final balanceState = ref.read(campusCardBalanceProvider);
    final updatedAt = balanceState.updatedAt;
    final shouldForceBalance =
        updatedAt == null ||
        DateTime.now().difference(updatedAt) >= const Duration(seconds: 30);
    unawaited(
      refreshCampusCardOnEntry(
        ref.read(campusCardBalanceProvider.notifier),
        ref.read(payCodeProvider.notifier),
        forceRefresh: false,
        forceBalanceRefresh: shouldForceBalance,
        refreshPayCode: refreshPayCode,
      ),
    );
  }

  Future<void> _doRefresh({bool refreshPayCode = true}) async {
    final creds = ref.read(credentialsProvider);
    if (creds == null) return;

    try {
      AppSnackBar.status(context, '正在同步校园卡数据...');

      await ref
          .read(campusCardBalanceProvider.notifier)
          .refresh(forceRefresh: true, throwOnError: true);
      if (refreshPayCode) {
        await ref
            .read(payCodeProvider.notifier)
            .refresh(forceRefresh: true, throwOnError: true);
      }

      if (mounted) {
        AppSnackBar.success(context, '校园卡数据已更新');
      }
    } catch (e) {
      final errorStr = e.toString();
      if (e is BotChallengeFailure ||
          e is SessionExpiredFailure ||
          e is CaptchaRequiredFailure ||
          errorStr.contains('449') ||
          errorStr.contains('验证码') ||
          errorStr.contains('HTML') ||
          errorStr.contains('CAS') ||
          errorStr.contains('过期') ||
          errorStr.contains('上限') ||
          errorStr.contains('未登录') ||
          errorStr.contains('失效')) {
        if (mounted) {
          final result = await Navigator.of(context).push<Map<String, dynamic>>(
            MaterialPageRoute(
              builder: (_) => WebViewLoginPage(
                username: creds.username,
                password: creds.password,
              ),
            ),
          );

          if (result != null && mounted) {
            try {
              await ref
                  .read(webLoginBinderProvider)
                  .bind(username: creds.username, result: result);
              await ref
                  .read(campusCardBalanceProvider.notifier)
                  .refresh(forceRefresh: true, throwOnError: true);
              if (refreshPayCode) {
                await ref
                    .read(payCodeProvider.notifier)
                    .refresh(forceRefresh: true, throwOnError: true);
              }
              if (mounted) {
                AppSnackBar.success(context, '验证通过，校园卡数据已更新');
              }
            } catch (injectErr) {
              if (mounted) {
                AppSnackBar.error(context, '会话恢复失败: $injectErr');
              }
            }
          }
        }
      } else {
        if (mounted) {
          AppSnackBar.error(context, '刷新失败：${formatCampusError(e)}');
        }
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(mainTabIndexProvider, (previous, next) {
      if (next == 1 && previous != 1) {
        _autoRefreshCardData(refreshPayCode: true);
      }
    });

    final qrScrollSignal = ref.watch(campusCardQrScrollSignalProvider);
    final balanceState = ref.watch(campusCardBalanceProvider);
    if (qrScrollSignal > _handledQrScrollSignal) {
      _handledQrScrollSignal = qrScrollSignal;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToQr();
        _autoRefreshCardData(refreshPayCode: true);
      });
    }

    return Scaffold(
      appBar: GlassAppBar(title: const Text('校园卡')),
      body: RefreshIndicator(
        onRefresh: () => _doRefresh(refreshPayCode: true),
        child: ListView(
          controller: _controller,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: AppInsets.withNavBarClearanceOf(
            context,
            const EdgeInsets.all(16),
          ),
          children: [
            if (balanceState.shouldOfferManualRefresh)
              BackgroundRefreshBanner(
                onRefresh: () => _doRefresh(refreshPayCode: true),
              ),
            AppEntrance(child: const _BalanceCard()),
            const SizedBox(height: 16),
            AppEntrance(
              index: 1,
              child: _QrCard(onRefresh: () => _doRefresh(refreshPayCode: true)),
            ),
          ],
        ),
      ),
    );
  }

  void _scrollToQr() {
    if (!_controller.hasClients) return;
    _controller.animateTo(
      170,
      duration: AppMotion.standard,
      curve: AppMotion.easeOutStrong,
    );
  }
}

// ── 校园卡余额 ───────────────────────────────────────────────
class _BalanceCard extends ConsumerWidget {
  const _BalanceCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final balanceAsync = ref.watch(campusCardBalanceProvider);
    final isUpdating = balanceAsync.isRefreshing && balanceAsync.hasValue;

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.xl),
        gradient: AppColors.primaryGradient,
        boxShadow: [
          BoxShadow(
            color: AppColors.primary.withValues(alpha: 0.35),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Stack(
        children: [
          Positioned(
            right: -20,
            top: -20,
            child: Container(
              width: 120,
              height: 120,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white.withValues(alpha: 0.08),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Icon(
                        Icons.credit_card,
                        color: Colors.white,
                        size: 18,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      '校园卡余额',
                      style: AppType.body.copyWith(
                        color: Colors.white70,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: balanceAsync.isLoading
                          ? const SizedBox(
                              height: 42,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: SizedBox(
                                  width: 24,
                                  height: 24,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            )
                          : balanceAsync.hasError && !balanceAsync.hasData
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '获取失败',
                                  style: AppType.metric.copyWith(
                                    fontSize: 24,
                                    letterSpacing: -0.5,
                                    color: Colors.white,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  balanceAsync.error.toString(),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.caption.copyWith(
                                    color: Colors.white60,
                                  ),
                                ),
                              ],
                            )
                          : Text(
                              balanceAsync.hasData ? balanceAsync.data : '--',
                              style: AppType.metric.copyWith(
                                color: Colors.white,
                              ),
                            ),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.icon(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const CampusCardRechargePage(),
                        ),
                      ),
                      icon: const Icon(Icons.add_card_outlined, size: 18),
                      label: const Text('充值'),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                        backgroundColor: Colors.white,
                        foregroundColor: AppColors.primary,
                        elevation: 4,
                        shadowColor: Colors.black.withValues(alpha: 0.15),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.md),
                        ),
                        textStyle: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ],
                ),
                if (isUpdating)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: Colors.white70,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '静默更新中...',
                          style: AppType.label.copyWith(
                            fontWeight: FontWeight.w400,
                            color: Colors.white70,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ── 消费二维码 ───────────────────────────────────────────────
class _QrCard extends ConsumerWidget {
  const _QrCard({this.onRefresh});

  final Future<void> Function()? onRefresh;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokenAsync = ref.watch(payCodeProvider);
    final creds = ref.watch(credentialsProvider);
    final isUpdating = tokenAsync.isRefreshing && tokenAsync.hasToken;

    // 关键自愈：只要当前尚未拿到码且不在拉取或报错中，凭据已加载，自动触发获取
    if (!tokenAsync.hasToken &&
        !tokenAsync.isRefreshing &&
        !tokenAsync.hasError &&
        creds != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(payCodeProvider.notifier).refresh(forceRefresh: false);
      });
    }

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.outline.withValues(alpha: 0.8)),
        boxShadow: [
          BoxShadow(
            color: AppColors.primary.withValues(alpha: 0.05),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AppColors.tint.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: const Icon(
                  Icons.qr_code_2,
                  color: AppColors.primary,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                '消费二维码',
                style: AppType.sectionTitle.copyWith(
                  color: AppColors.textPrimary,
                ),
              ),
              const Spacer(),
              if (isUpdating)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.secondary,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 20),
          tokenAsync.when(
            skipLoadingOnRefresh: true,
            skipLoadingOnReload: true,
            loading: () => const SizedBox(
              height: 200,
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 12),
                    Text(
                      '正在生成二维码...',
                      style: TextStyle(color: Colors.grey, fontSize: 13),
                    ),
                  ],
                ),
              ),
            ),
            error: (e, _) => Column(
              children: [
                const Icon(
                  Icons.error_outline,
                  size: 48,
                  color: AppColors.danger,
                ),
                const SizedBox(height: 8),
                Text(
                  formatCampusError(e),
                  style: AppType.subtitle.copyWith(color: AppColors.danger),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: onRefresh != null
                      ? () => onRefresh!()
                      : () => ref
                            .read(payCodeProvider.notifier)
                            .refresh(forceRefresh: true, throwOnError: false),
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重新获取'),
                ),
              ],
            ),
            data: (token) {
              if (token.isEmpty) {
                if (tokenAsync.isRefreshing) {
                  return const SizedBox(
                    height: 200,
                    child: Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          CircularProgressIndicator(),
                          SizedBox(height: 12),
                          Text(
                            '正在生成二维码...',
                            style: TextStyle(color: Colors.grey, fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                  );
                }
                return SizedBox(
                  height: 200,
                  child: Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.qr_code_2,
                          size: 48,
                          color: AppColors.textMuted,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '未获取到二维码',
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: onRefresh != null
                              ? () => onRefresh!()
                              : () => ref
                                    .read(payCodeProvider.notifier)
                                    .refresh(
                                      forceRefresh: true,
                                      throwOnError: false,
                                    ),
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('获取二维码'),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppColors.outline),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.04),
                          blurRadius: 10,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: QrImageView(
                      data: token,
                      size: 200,
                      backgroundColor: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.accent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.security,
                          size: 14,
                          color: AppColors.accent,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '二维码仅用于当次消费，请勿截图保存',
                          style: AppType.caption.copyWith(
                            color: AppColors.accentInk,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('刷新二维码'),
                    onPressed: tokenAsync.isRefreshing
                        ? null
                        : () => ref
                              .read(payCodeProvider.notifier)
                              .refresh(forceRefresh: true, throwOnError: false),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class CampusCardRechargePage extends StatelessWidget {
  const CampusCardRechargePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('校园卡充值')),
      body: const SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(16),
          child: _RechargeCard(),
        ),
      ),
    );
  }
}

// ── 支付宝充值 ───────────────────────────────────────────────
class _RechargeCard extends ConsumerStatefulWidget {
  const _RechargeCard();

  @override
  ConsumerState<_RechargeCard> createState() => _RechargeCardState();
}

class _RechargeCardState extends ConsumerState<_RechargeCard>
    with WidgetsBindingObserver {
  final _ctrl = TextEditingController();
  bool _loading = false;
  bool _waitingForReturn = false;
  static const _quickAmounts = [20.0, 50.0, 100.0, 200.0];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _waitingForReturn && mounted) {
      _waitingForReturn = false;
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          title: const Text('确认支付结果'),
          content: const Text('是否已完成支付宝付款？'),
          actions: [
            TextButton(
              onPressed: () async {
                // 1. 先关闭弹窗
                Navigator.pop(context);

                // 静默刷新余额。
                try {
                  await ref
                      .read(campusCardBalanceProvider.notifier)
                      .refresh(forceRefresh: true, throwOnError: true);

                  if (mounted) {
                    AppSnackBar.success(context, '余额已更新');
                  }
                } catch (e) {
                  if (mounted) {
                    AppSnackBar.error(context, '刷新余额失败，请稍后手动点击刷新图标');
                  }
                }
              },
              child: const Text('已完成付款'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('还未付款'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _pay() async {
    final amount = double.tryParse(_ctrl.text.trim());
    if (amount == null || amount < 0.01 || amount > 500) {
      AppSnackBar.warning(context, '请输入正确的金额');
      return;
    }

    setState(() => _loading = true);
    try {
      final creds = ref.read(credentialsProvider);
      if (creds == null) throw Exception('未登录');
      final responseData = await ref
          .read(campusGatewayProvider)
          .getCampusCardAlipayUrl(
            creds.username,
            amount,
            password: creds.password,
          );

      if (responseData.startsWith('alipays://') ||
          responseData.startsWith('alipay://')) {
        _waitingForReturn = true;
        await launchUrl(
          Uri.parse(responseData),
          mode: LaunchMode.externalApplication,
        );
      } else {
        if (mounted) {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => _AlipayBridgePage(
                htmlData: responseData,
                onRealUrlReady: (realUrl) async {
                  _waitingForReturn = true;
                  await launchUrl(
                    Uri.parse(realUrl),
                    mode: LaunchMode.externalApplication,
                  );
                },
              ),
            ),
          );
        }
      }
    } on ApiException catch (e) {
      if (mounted) {
        AppSnackBar.error(context, e.message);
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(
                  Icons.account_balance_wallet_outlined,
                  color: AppColors.success,
                ),
                SizedBox(width: 8),
                Text('校园卡充值（支付宝）', style: AppType.sectionTitle),
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              children: _quickAmounts
                  .map(
                    (a) => ActionChip(
                      label: Text('¥${a.toInt()}'),
                      onPressed: () => _ctrl.text = a.toStringAsFixed(0),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(
                labelText: '充值金额（元）',
                prefixText: '¥ ',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            // AppButton 自带 loading 态与按压反馈。
            AppButton(
              label: '跳转支付宝充值',
              icon: Icons.open_in_new,
              isLoading: _loading,
              width: double.infinity,
              onPressed: _pay,
            ),
          ],
        ),
      ),
    );
  }
}

// ── 隐形中转页：提交表单、拦截真实 URL、打开浏览器后自动关闭 ──────
class _AlipayBridgePage extends StatefulWidget {
  final String htmlData;
  final Future<void> Function(String realUrl) onRealUrlReady;

  const _AlipayBridgePage({
    required this.htmlData,
    required this.onRealUrlReady,
  });

  @override
  State<_AlipayBridgePage> createState() => _AlipayBridgePageState();
}

class _AlipayBridgePageState extends State<_AlipayBridgePage> {
  late final WebViewController controller;
  bool _handled = false;

  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) async {
            final url = request.url;

            if (url.startsWith('alipay') || url.startsWith('intent://')) {
              if (!_handled) {
                _handled = true;
                await widget.onRealUrlReady(url);
                if (mounted) Navigator.pop(context);
              }
              return NavigationDecision.prevent;
            }

            if (!url.contains('mapi.alipay.com') &&
                url.startsWith('https://') &&
                !_handled) {
              _handled = true;
              await widget.onRealUrlReady(url);
              if (mounted) Navigator.pop(context);
              return NavigationDecision.prevent;
            }

            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadHtmlString(widget.htmlData, baseUrl: 'https://ecard.cqjtu.edu.cn');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('正在跳转支付宝...')),
      body: Stack(
        children: [
          // WebView 必须在 widget 树中才能真正加载 HTML 并触发导航拦截
          Offstage(
            offstage: true,
            child: WebViewWidget(controller: controller),
          ),
          const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(),
                SizedBox(height: 16),
                Text('正在准备支付，请稍候...'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
