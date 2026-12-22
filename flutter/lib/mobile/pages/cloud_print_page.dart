import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/xwrz_print_sheet.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/common/xwrz_mobile_print.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../consts.dart';
import 'home_page.dart';

/// Top-level Apple-HIG Mobile Remote Cloud Printing Console for XWRZ Remote.
class CloudPrintPage extends StatefulWidget implements PageShape {
  CloudPrintPage({Key? key}) : super(key: key);

  @override
  final icon = const Icon(Icons.print_rounded);

  @override
  final title = '云打印';

  @override
  final List<Widget> appBarActions = const [];

  @override
  State<CloudPrintPage> createState() => _CloudPrintPageState();
}

class _CloudPrintPageState extends State<CloudPrintPage> {
  final _svc = XwrzMobilePrintService.instance;

  List<XwrzPrintTarget> _targets = const [];
  List<XwrzPrintJobRecord> _jobs = const [];
  String? _selectedTargetId;
  String _selectedPrinterName = '';
  bool _printerPickerExpanded = false;
  bool _loading = false;
  Timer? _pollTimer;
  Worker? _userWatchWorker;

  @override
  void initState() {
    super.initState();
    _svc.onJobsChanged = _refreshAll;
    _userWatchWorker = ever<String>(gFFI.userModel.userName, (_) {
      _refreshAll();
    });
    _refreshAll();
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!mounted) return;
      if (_jobs.any((j) => j.isActive) || _targets.isEmpty) {
        _refreshAll(silent: true);
      }
    });
  }

  @override
  void dispose() {
    if (_svc.onJobsChanged == _refreshAll) {
      _svc.onJobsChanged = null;
    }
    _userWatchWorker?.dispose();
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshAll({bool silent = false}) async {
    if (!mounted) return;
    if (!_svc.isLoggedIn) {
      setState(() {
        _targets = const [];
        _jobs = const [];
        _loading = false;
      });
      return;
    }
    if (!silent) {
      setState(() => _loading = true);
    }
    try {
      final results = await Future.wait([
        _svc.fetchTargets(),
        _svc.fetchJobs(),
      ]);
      if (!mounted) return;
      final targets = results[0] as List<XwrzPrintTarget>;
      final jobs = results[1] as List<XwrzPrintJobRecord>;
      final choices = _svc.buildCloudPrinterChoices(targets);
      XwrzCloudPrinterChoice? matched;
      if (_selectedTargetId != null) {
        for (final c in choices) {
          if (c.target.id == _selectedTargetId &&
              c.printerName == _selectedPrinterName) {
            // Only keep a 0-printer host auto-selected if user explicitly picked it or no printer host exists
            if (c.hasVerifiedPrinter || !choices.any((x) => x.hasVerifiedPrinter)) {
              matched = c;
            }
            break;
          }
        }
      }
      matched ??= _svc.resolvePreferredChoice(targets);
      setState(() {
        _targets = targets;
        _jobs = jobs;
        _selectedTargetId = matched?.target.id;
        _selectedPrinterName = matched?.printerName ?? '';
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  List<XwrzCloudPrinterChoice> get _printerChoices =>
      _svc.buildCloudPrinterChoices(_targets);

  XwrzCloudPrinterChoice? get _activeChoice {
    final choices = _printerChoices;
    if (choices.isEmpty) return null;
    if (_selectedTargetId != null) {
      for (final c in choices) {
        if (c.target.id == _selectedTargetId &&
            c.printerName == _selectedPrinterName) {
          return c;
        }
      }
      for (final c in choices) {
        if (c.target.id == _selectedTargetId) return c;
      }
    }
    return _svc.resolvePreferredChoice(_targets);
  }

  Future<void> _selectCloudPrinter(XwrzCloudPrinterChoice choice) async {
    setState(() {
      _selectedTargetId = choice.target.id;
      _selectedPrinterName = choice.printerName;
      _printerPickerExpanded = false;
    });
    await _svc.saveLastSelection(choice.target.id, choice.printerName);
  }

  Future<void> _showPhotoSourceActionSheet(XwrzTokens t) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: t.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 5,
                decoration: BoxDecoration(
                  color: t.textTertiary.withOpacity(0.4),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(height: 10),
              ListTile(
                leading:
                    Icon(Icons.photo_library_rounded, color: t.accentText),
                title: Text(
                  '从手机相册选择原图',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
                subtitle: Text(
                  '支持 JPG / PNG / 苹果 HEIC 自动排版 A4',
                  style: TextStyle(fontSize: 12.5, color: t.textSecondary),
                ),
                onTap: () => Navigator.of(ctx).pop('gallery'),
              ),
              Divider(height: 1, color: t.borderHairline),
              ListTile(
                leading: Icon(Icons.camera_alt_rounded, color: t.accentText),
                title: Text(
                  '现场拍照打印',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
                subtitle: Text(
                  '拍摄合同、身份证件或票据立即远程出纸',
                  style: TextStyle(fontSize: 12.5, color: t.textSecondary),
                ),
                onTap: () => Navigator.of(ctx).pop('camera'),
              ),
            ],
          ),
        ),
      ),
    );
    if (action == null || !mounted) return;
    final choice = _activeChoice;
    final jobId = await pickAndShowXwrzPrintSheet(
      context,
      preselectedTargetId: choice?.target.id,
      preselectedPrinterName: choice?.printerName,
      pickFromPhotos: action == 'gallery',
      takeCameraPhoto: action == 'camera',
    );
    if (jobId != null) {
      await _refreshAll();
    }
  }

  String _formatClock(int unixSec) {
    if (unixSec <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000).toLocal();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.month}/${dt.day} $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);

    return RefreshIndicator(
      onRefresh: () => _refreshAll(silent: false),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
              child: Center(
                child: ConstrainedBox(
                  constraints: kMobilePageConstraints,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const XwrzAccountSyncCard(),
                      const SizedBox(height: 12),
                      _buildPrintConsoleHero(t),
                      const SizedBox(height: 12),
                      _buildWeChatShortcutGuide(t),
                      const SizedBox(height: 12),
                      _buildJobsSection(t),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrintConsoleHero(XwrzTokens t) {
    final active = _activeChoice;
    final choices = _printerChoices;

    return Container(
      decoration: t.cardDecoration(radius: 20),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: t.accentSoftBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.print_rounded,
                  size: 20,
                  color: t.accentText,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '手机无需远程 · 一键跨网云打印',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: t.textPrimary,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '阿里云加密投递至家里/公司电脑物理打印机静默出纸',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: t.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (_svc.isLoggedIn)
                IconButton(
                  tooltip: '刷新云打印机列表',
                  onPressed: () => _refreshAll(silent: false),
                  visualDensity: VisualDensity.compact,
                  icon: _loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          Icons.sync_rounded,
                          size: 19,
                          color: t.accentText,
                        ),
                ),
            ],
          ),
          const SizedBox(height: 14),

          // Interactive Cloud Printer Selector Card (tap to expand & switch across all PCs)
          Material(
            color: t.surfaceSubtle,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: _printerPickerExpanded ? t.accentPrimary : t.borderHairline,
                width: _printerPickerExpanded ? 1.2 : 1.0,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                InkWell(
                  onTap: !_svc.isLoggedIn || choices.isEmpty
                      ? () => _refreshAll(silent: false)
                      : () => setState(() {
                            _printerPickerExpanded = !_printerPickerExpanded;
                          }),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 11),
                    child: Row(
                      children: [
                        Icon(
                          active == null
                              ? Icons.info_outline_rounded
                              : (active.target.printOnline &&
                                      active.hasVerifiedPrinter
                                  ? Icons.check_circle_rounded
                                  : Icons.warning_amber_rounded),
                          size: 19,
                          color: active == null
                              ? t.textSecondary
                              : (active.target.printOnline &&
                                      active.hasVerifiedPrinter
                                  ? t.signalReadyFg
                                  : t.signalWarnFg),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: !_svc.isLoggedIn
                              ? Text(
                                  '请先在上方登录星网账号以同步您的云打印机',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.textPrimary,
                                  ),
                                )
                              : (active == null
                                  ? Text(
                                      '暂未检测到在线电脑，点击刷新重试',
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.textPrimary,
                                      ),
                                    )
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '当前打印机：${active.primaryTitle}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w700,
                                            color: t.textPrimary,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          active.secondarySubtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w500,
                                            color: active.target.printOnline &&
                                                    active.hasVerifiedPrinter
                                                ? t.textSecondary
                                                : t.signalWarnFg,
                                          ),
                                        ),
                                      ],
                                    )),
                        ),
                        if (_svc.isLoggedIn && choices.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: t.surfaceCard,
                              borderRadius: BorderRadius.circular(8),
                              border:
                                  Border.all(color: t.borderHairline, width: 0.8),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _printerPickerExpanded ? '收起' : '切换',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: t.accentText,
                                  ),
                                ),
                                Icon(
                                  _printerPickerExpanded
                                      ? Icons.keyboard_arrow_up_rounded
                                      : Icons.keyboard_arrow_down_rounded,
                                  size: 17,
                                  color: t.accentText,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (_printerPickerExpanded && choices.isNotEmpty) ...[
                  Divider(height: 1, color: t.borderHairline),
                  ...choices.map((c) {
                    final isSelected = active != null && c.key == active.key;
                    return InkWell(
                      onTap: () => _selectCloudPrinter(c),
                      child: Container(
                        color: isSelected
                            ? t.accentSoftBg.withOpacity(0.65)
                            : Colors.transparent,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            Icon(
                              c.hasVerifiedPrinter
                                  ? Icons.print_rounded
                                  : Icons.desktop_windows_outlined,
                              size: 18,
                              color: isSelected
                                  ? t.accentText
                                  : (c.hasVerifiedPrinter
                                      ? t.textPrimary
                                      : t.textTertiary),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    c.primaryTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: isSelected
                                          ? FontWeight.w700
                                          : FontWeight.w600,
                                      color: c.hasVerifiedPrinter
                                          ? t.textPrimary
                                          : t.textSecondary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    c.secondarySubtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.target.printOnline &&
                                              c.hasVerifiedPrinter
                                          ? t.signalReadyFg
                                          : t.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              isSelected
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_off_rounded,
                              size: 19,
                              color:
                                  isSelected ? t.accentText : t.textTertiary,
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Primary Entry Button: Pick Document
          SizedBox(
            width: double.infinity,
            height: 50,
            child: ElevatedButton.icon(
              onPressed: () async {
                final choice = _activeChoice;
                final jobId = await pickAndShowXwrzPrintSheet(
                  context,
                  preselectedTargetId: choice?.target.id,
                  preselectedPrinterName: choice?.printerName,
                );
                if (jobId != null) {
                  await _refreshAll();
                }
              },
              icon: const Icon(
                Icons.description_rounded,
                size: 20,
                color: Colors.white,
              ),
              label: const Text(
                '选择文档打印（PDF / Word / Excel）',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: t.accentPrimary,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),

          // Secondary Entry Button: Pick Album Photo or Camera
          SizedBox(
            width: double.infinity,
            height: 46,
            child: OutlinedButton.icon(
              onPressed: () => _showPhotoSourceActionSheet(t),
              icon: Icon(
                Icons.photo_library_outlined,
                size: 18,
                color: t.textPrimary,
              ),
              label: Text(
                '相册原图 / 拍照打印',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: t.textPrimary,
                ),
              ),
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: t.borderHairline, width: 1),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(13),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeChatShortcutGuide(XwrzTokens t) {
    return Container(
      decoration: BoxDecoration(
        color: t.accentSoftBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: t.borderHairline, width: 1),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.ios_share_rounded, size: 19, color: t.accentText),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '微信聊天文件一键打印',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: t.textPrimary,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '在微信打开合同 PDF、Word、Excel 或图片 → 点右上角「···」→「用其他应用打开」→ 选「星网远控」，即可直接拉起打印面板出纸。',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: t.textSecondary,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildJobsSection(XwrzTokens t) {
    return Container(
      decoration: t.cardDecoration(radius: 20),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '打印队列与出纸回执',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: t.textPrimary,
                ),
              ),
              const Spacer(),
              if (_svc.isLoggedIn)
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _refreshAll(silent: false),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Text(
                      '刷新状态',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: t.accentText,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_jobs.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 22),
              child: Center(
                child: Column(
                  children: [
                    Icon(
                      Icons.print_outlined,
                      size: 34,
                      color: t.textTertiary.withOpacity(0.6),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '暂无近期远程打印记录',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: t.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: _jobs.length,
              separatorBuilder: (_, __) =>
                  Divider(height: 18, color: t.borderHairline),
              itemBuilder: (_, idx) => _buildJobRow(t, _jobs[idx]),
            ),
        ],
      ),
    );
  }

  Widget _buildJobRow(XwrzTokens t, XwrzPrintJobRecord job) {
    late final Color fg;
    late final Color bg;
    late final IconData icon;
    late final String label;

    switch (job.status) {
      case 'done':
        fg = t.signalReadyFg;
        bg = t.signalReadyBg;
        icon = Icons.check_circle_rounded;
        label = '已出纸';
        break;
      case 'printing':
        fg = t.accentText;
        bg = t.accentSoftBg;
        icon = Icons.print_rounded;
        label = '正在出纸...';
        break;
      case 'error':
        fg = t.signalErrorFg;
        bg = t.signalErrorBg;
        icon = Icons.error_outline_rounded;
        label = '出纸异常';
        break;
      default:
        fg = t.signalWarnFg;
        bg = t.signalWarnBg;
        icon = Icons.schedule_rounded;
        label = '排队投递中';
        break;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                job.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: t.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 13, color: fg),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '${job.targetName}${job.printerName.isNotEmpty ? " · ${job.printerName}" : " · 默认打印机"}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: t.textSecondary,
          ),
        ),
        const SizedBox(height: 2),
        Row(
          children: [
            Expanded(
              child: Text(
                job.options.summaryLabel(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: t.textTertiary,
                ),
              ),
            ),
            Text(
              _formatClock(job.updatedAt),
              style: TextStyle(
                fontSize: 11.5,
                color: t.textTertiary,
              ),
            ),
          ],
        ),
        if (job.status == 'error' && job.errorMsg.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            job.errorMsg,
            style: TextStyle(
              fontSize: 12,
              color: t.signalErrorFg,
            ),
          ),
        ],
      ],
    );
  }
}
