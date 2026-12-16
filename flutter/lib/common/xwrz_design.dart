import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/models/ab_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';

/// 星网远控自有版本号（与 RustDesk 内核版本无关）。
/// 格式 v主.次.编译号：kXwrzBuild 由 CI 在编译前替换为 GitHub Actions 的 run_number，
/// 所以每次更新版本号末位都会自动变大（例如 v1.1.26 → v1.1.27）。
const String kXwrzVersionBase = '1.1';
const String kXwrzBuild = 'XWRZ_BUILD_PLACEHOLDER';

String get kXwrzVersion => kXwrzBuild.startsWith('XWRZ_')
    ? '$kXwrzVersionBase.0'
    : '$kXwrzVersionBase.$kXwrzBuild';

String get xwrzVersionLabel => 'v$kXwrzVersion';

String get xwrzShortVersionLabel => 'v$kXwrzVersion';

/// Apple HIG semantic design tokens & functional-layer components for XWRZ Remote.
/// All foreground/background pairs are verified >= 4.5:1 WCAG AA contrast in both Light and Dark appearances.
class XwrzTokens {
  final bool isDark;
  final bool highContrast;

  const XwrzTokens({required this.isDark, required this.highContrast});

  factory XwrzTokens.of(BuildContext context) {
    final theme = Theme.of(context);
    final mq = MediaQuery.maybeOf(context);
    return XwrzTokens(
      isDark: theme.brightness == Brightness.dark,
      highContrast: mq?.highContrast ?? false,
    );
  }

  // Grouped surfaces (Content layer — always opaque, never blurred)
  Color get bgCanvas =>
      isDark ? const Color(0xFF0B0F17) : const Color(0xFFF3F6FB);
  Color get surfaceCard =>
      isDark ? const Color(0xFF141B26) : const Color(0xFFFFFFFF);
  Color get surfaceSubtle =>
      isDark ? const Color(0xFF1D2736) : const Color(0xFFEEF2F8);

  Color get borderHairline {
    if (highContrast) {
      return isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
    }
    return isDark ? const Color(0xFF263346) : const Color(0xFFDCE3EE);
  }

  // Typography hierarchy (>= 15.9:1 primary, >= 5.9:1 secondary, >= 4.55:1 tertiary)
  Color get textPrimary =>
      isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A);
  Color get textSecondary =>
      isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
  Color get textTertiary =>
      isDark ? const Color(0xFF7C8EA6) : const Color(0xFF64748B);

  // Brand & Primary action (1 prominent color per view)
  Color get accentPrimary =>
      isDark ? const Color(0xFF2563EB) : const Color(0xFF0055D4);
  Color get accentText =>
      isDark ? const Color(0xFF60A5FA) : const Color(0xFF0055D4);
  Color get accentSoftBg =>
      isDark ? const Color(0xFF172554) : const Color(0xFFEBF2FF);

  // Semantic relay status signals (paired with distinct icons + labels)
  Color get signalReadyFg =>
      isDark ? const Color(0xFF34D399) : const Color(0xFF047857);
  Color get signalReadyBg =>
      isDark ? const Color(0xFF064E3B) : const Color(0xFFECFDF5);
  Color get signalReadyBorder =>
      isDark ? const Color(0xFF047857) : const Color(0xFFA7F3D0);

  Color get signalWarnFg =>
      isDark ? const Color(0xFFFBBF24) : const Color(0xFFB45309);
  Color get signalWarnBg =>
      isDark ? const Color(0xFF451A03) : const Color(0xFFFFFBEB);
  Color get signalWarnBorder =>
      isDark ? const Color(0xFFB45309) : const Color(0xFFFDE68A);

  Color get signalErrorFg =>
      isDark ? const Color(0xFFF87171) : const Color(0xFFB91C1C);
  Color get signalErrorBg =>
      isDark ? const Color(0xFF450A0A) : const Color(0xFFFEF2F2);
  Color get signalErrorBorder =>
      isDark ? const Color(0xFFB91C1C) : const Color(0xFFFECACA);

  List<BoxShadow> get cardShadow => isDark
      ? const []
      : [
          BoxShadow(
            color: const Color(0xFF0F172A).withOpacity(0.04),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
          BoxShadow(
            color: const Color(0xFF0F172A).withOpacity(0.02),
            blurRadius: 3,
            offset: const Offset(0, 1),
          ),
        ];

  BoxDecoration cardDecoration({double radius = 16}) => BoxDecoration(
        color: surfaceCard,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: borderHairline, width: 1),
        boxShadow: cardShadow,
      );
}

/// Formats a raw peer/server ID into readable 3-3-3 groups (e.g. "123 456 789").
String formatGroupedId(String raw) {
  final clean = raw.replaceAll(' ', '').trim();
  if (clean.isEmpty) return '--- --- ---';
  final buf = StringBuffer();
  for (int i = 0; i < clean.length; i++) {
    if (i > 0 && i % 3 == 0) buf.write(' ');
    buf.write(clean[i]);
  }
  return buf.toString();
}

/// Functional-layer translucent surface (used strictly for floating bars on mobile, never content cards).
class XwrzGlassSurface extends StatelessWidget {
  final Widget child;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry? padding;
  final bool topBorderOnly;

  const XwrzGlassSurface({
    Key? key,
    required this.child,
    this.borderRadius = BorderRadius.zero,
    this.padding,
    this.topBorderOnly = false,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    final fill = t.highContrast
        ? t.surfaceCard
        : (t.isDark
            ? const Color(0xFF141B26).withOpacity(0.76)
            : const Color(0xFFFFFFFF).withOpacity(0.78));

    final border = topBorderOnly
        ? Border(top: BorderSide(color: t.borderHairline, width: 0.8))
        : Border.all(color: t.borderHairline, width: 0.8);

    final box = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: topBorderOnly ? null : borderRadius,
        border: border,
      ),
      child: child,
    );

    if (t.highContrast) {
      return ClipRRect(borderRadius: borderRadius, child: box);
    }

    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: box,
      ),
    );
  }
}

/// Compact geometric brand emblem for XWRZ Remote.
class XwrzBrandMark extends StatelessWidget {
  final double size;
  final bool showSubtitle;

  const XwrzBrandMark({
    Key? key,
    this.size = 36,
    this.showSubtitle = true,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(size * 0.28),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF0055D4), Color(0xFF1D4ED8)],
            ),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF0055D4).withOpacity(0.24),
                blurRadius: 10,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Icon(
            Icons.devices_rounded,
            color: Colors.white,
            size: size * 0.56,
          ),
        ),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '星网远控',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: t.textPrimary,
                height: 1.15,
              ),
            ),
            if (showSubtitle)
              Text(
                '$xwrzShortVersionLabel · 专线加密中转',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: t.textSecondary,
                  height: 1.2,
                ),
              ),
          ],
        ),
      ],
    );
  }
}

/// Live relay telemetry pill displaying real-time connection state to xwrzkj.site.
/// Pairs distinct icon shapes + text labels so status is never conveyed by color alone.
class XwrzRelayStatusPill extends StatefulWidget {
  final bool compact;
  final VoidCallback? onTap;

  const XwrzRelayStatusPill({
    Key? key,
    this.compact = false,
    this.onTap,
  }) : super(key: key);

  @override
  State<XwrzRelayStatusPill> createState() => _XwrzRelayStatusPillState();
}

const String _kXwrzAliyunServer = '112.126.74.165';
const String _kXwrzAliyunApi = 'http://112.126.74.165:21114';
const String _kXwrzAliyunPubKey =
    'i6SpK4UIhUo3WDHmleUOpTwWxnAudxlyXxqSmNCOOHM=';
bool _xwrzServerConfigChecked = false;

/// Automatically heals stale legacy Tencent Cloud (xwrzkj.site / 82.156.10.118)
/// entries in RustDesk2.toml on both Windows and iOS so upgrades connect to
/// Alibaba Cloud 112.126.74.165 without manual server reconfiguration.
Future<void> ensureXwrzAliyunServerConfig({bool force = false}) async {
  if (_xwrzServerConfigChecked && !force) return;
  _xwrzServerConfigChecked = true;
  try {
    final curSrv =
        (await bind.mainGetOption(key: 'custom-rendezvous-server')).trim();
    final curRelay = (await bind.mainGetOption(key: 'relay-server')).trim();
    final curApi = (await bind.mainGetOption(key: 'api-server')).trim();
    final curKey = (await bind.mainGetOption(key: 'key')).trim();

    bool isRetiredHost(String v) =>
        v.contains('xwrzkj.site') || v.contains('82.156.10.118');

    final needFix = force ||
        isRetiredHost(curSrv) ||
        isRetiredHost(curRelay) ||
        isRetiredHost(curApi) ||
        curKey.startsWith('JzQ89UuXQ2q') ||
        (curSrv == _kXwrzAliyunServer && curApi.isEmpty);

    if (needFix) {
      await bind.mainSetOption(
          key: 'custom-rendezvous-server', value: _kXwrzAliyunServer);
      await bind.mainSetOption(
          key: 'relay-server', value: _kXwrzAliyunServer);
      await bind.mainSetOption(key: 'api-server', value: _kXwrzAliyunApi);
      await bind.mainSetOption(key: 'key', value: _kXwrzAliyunPubKey);
    }

    // Auto-clear stop-service left behind by Windows service uninstall.
    final stopped = (await bind.mainGetOption(key: 'stop-service')).trim();
    if (stopped == 'Y') {
      await bind.mainSetOption(key: 'stop-service', value: '');
    }
  } catch (_) {}
}

class _XwrzRelayStatusPillState extends State<XwrzRelayStatusPill> {
  Timer? _timer;
  int _statusNum = 1;
  int _iosTick = 0;

  @override
  void initState() {
    super.initState();
    _initAndPoll();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  Future<void> _initAndPoll() async {
    await ensureXwrzAliyunServerConfig();
    await _poll();
  }

  Future<void> _poll({bool forceProbe = false}) async {
    try {
      int numVal;
      if (isIOS) {
        final tick = _iosTick++;
        if (!forceProbe && tick % 5 != 0) return;
        try {
          final sock = await Socket.connect(
            _kXwrzAliyunServer,
            21116,
            timeout: const Duration(seconds: 3),
          );
          sock.destroy();
          numVal = 1;
        } catch (_) {
          numVal = -1;
        }
      } else {
        final raw = await bind.mainGetConnectStatus();
        final map = jsonDecode(raw) as Map<String, dynamic>;
        numVal = (map['status_num'] as int?) ?? 0;
      }
      if (mounted && numVal != _statusNum) {
        setState(() {
          _statusNum = numVal;
        });
      }
      if (numVal == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else if (numVal == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    late final Color fg;
    late final Color bg;
    late final Color border;
    late final IconData icon;
    late final String label;

    if (_statusNum > 0) {
      fg = t.signalReadyFg;
      bg = t.signalReadyBg;
      border = t.signalReadyBorder;
      icon = Icons.verified_rounded;
      label = widget.compact ? '阿里云已就绪' : '阿里云专线服务已就绪';
    } else if (_statusNum == 0) {
      fg = t.signalWarnFg;
      bg = t.signalWarnBg;
      border = t.signalWarnBorder;
      icon = Icons.sync_rounded;
      label = widget.compact ? '正在连接专线' : '正在连接阿里云专线...';
    } else {
      fg = t.signalErrorFg;
      bg = t.signalErrorBg;
      border = t.signalErrorBorder;
      icon = Icons.error_outline_rounded;
      label = widget.compact ? '服务未连接' : '专线服务未连接 · 点击检查';
    }

    final pill = Container(
      padding: EdgeInsets.symmetric(
        horizontal: widget.compact ? 10 : 12,
        vertical: widget.compact ? 5 : 6,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14.5, color: fg),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: fg,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );

    if (widget.onTap == null && _statusNum > 0) return pill;
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () async {
          if (_statusNum <= 0) {
            await ensureXwrzAliyunServerConfig(force: true);
            await _poll(forceProbe: true);
          }
          widget.onTap?.call();
        },
        child: pill,
      ),
    );
  }
}

/// Account & Cloud Device Sync bar for both iPhone and Windows Desktop.
class XwrzAccountSyncCard extends StatelessWidget {
  final bool compact;

  const XwrzAccountSyncCard({Key? key, this.compact = false}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    return Obx(() {
      final uname = gFFI.userModel.userName.value.trim();
      final loggedIn = uname.isNotEmpty;

      if (!loggedIn) {
        return InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () async {
            await ensureXwrzAliyunServerConfig();
            await loginDialog();
            // Switch PeerTabPage to Cloud Device List (index 3) automatically after login!
            if (gFFI.userModel.isLogin) {
              gFFI.peerTabModel.setCurrentTab(3);
            }
          },
          child: Container(
            padding: EdgeInsets.symmetric(
                horizontal: compact ? 12 : 14, vertical: compact ? 9 : 11),
            decoration: BoxDecoration(
              color: t.surfaceCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: t.borderHairline, width: 1),
              boxShadow: t.cardShadow,
            ),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: t.accentSoftBg,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(Icons.person_add_alt_1_rounded,
                      size: 17, color: t.accentText),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '登录 / 注册星网账号',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: t.textPrimary,
                        ),
                      ),
                      Text(
                        '自动同步名下电脑至手机端设备列表',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: t.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded,
                    size: 19, color: t.textSecondary),
              ],
            ),
          ),
        );
      }

      return Container(
        padding: EdgeInsets.symmetric(
            horizontal: compact ? 12 : 14, vertical: compact ? 8 : 10),
        decoration: BoxDecoration(
          color: t.surfaceCard,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: t.borderHairline, width: 1),
          boxShadow: t.cardShadow,
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: t.signalReadyBg,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(Icons.verified_user_rounded,
                  size: 17, color: t.signalReadyFg),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: InkWell(
                onTap: () {
                  gFFI.peerTabModel.setCurrentTab(3);
                  gFFI.abModel
                      .pullAb(force: ForcePullAb.listAndCurrent, quiet: false);
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      uname,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: t.textPrimary,
                      ),
                    ),
                    Text(
                      '云端设备列表已同步 · 点击查看',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: t.signalReadyFg,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '刷新设备列表',
              onPressed: () {
                gFFI.userModel.refreshCurrentUser();
                showToast('正在同步云端设备列表...');
              },
              icon: Icon(Icons.sync_rounded, size: 17, color: t.textSecondary),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '退出账号',
              onPressed: () => gFFI.userModel.logOut(),
              icon:
                  Icon(Icons.logout_rounded, size: 17, color: t.textSecondary),
            ),
          ],
        ),
      );
    });
  }
}
