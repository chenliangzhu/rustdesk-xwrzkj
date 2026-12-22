import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/login.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/common/xwrz_mobile_print.dart';
import 'package:image_picker/image_picker.dart';

/// Standard ITU-R BT.601 luminance matrix for real-time monochrome paper preview.
const ColorFilter _kMonochromePaperFilter = ColorFilter.matrix(<double>[
  0.299, 0.587, 0.114, 0, 0,
  0.299, 0.587, 0.114, 0, 0,
  0.299, 0.587, 0.114, 0, 0,
  0,     0,     0,     1, 0,
]);

/// Opens a file / photo picker and then presents the Apple-HIG Remote Print Sheet.
Future<int?> pickAndShowXwrzPrintSheet(
  BuildContext context, {
  String? preselectedTargetId,
  bool pickFromPhotos = false,
  bool takeCameraPhoto = false,
}) async {
  try {
    String? pickedPath;
    String? pickedName;

    if (takeCameraPhoto || pickFromPhotos) {
      final picker = ImagePicker();
      final xfile = await picker.pickImage(
        source: takeCameraPhoto ? ImageSource.camera : ImageSource.gallery,
        imageQuality: 96,
      );
      if (xfile == null) return null;
      pickedPath = xfile.path;
      pickedName = xfile.name;
    } else {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const [
          'pdf',
          'jpg',
          'jpeg',
          'png',
          'heic',
          'webp',
          'doc',
          'docx',
          'xls',
          'xlsx',
          'ppt',
          'pptx',
          'txt',
          'rtf',
        ],
      );
      if (result == null || result.files.isEmpty) return null;
      pickedPath = result.files.single.path;
      pickedName = result.files.single.name;
    }

    if (pickedPath == null || pickedPath.isEmpty) return null;
    if (!context.mounted) return null;

    return await showXwrzPrintSheet(
      context,
      filePath: pickedPath,
      fileName: pickedName,
      preselectedTargetId: preselectedTargetId,
    );
  } catch (e) {
    showToast('选择文件失败: $e');
    return null;
  }
}

/// Presents the modal Remote Print Configuration Sheet with live A4 Paper Stage preview.
/// Returns the submitted `jobId` if a print job was queued, or `null` if cancelled.
Future<int?> showXwrzPrintSheet(
  BuildContext context, {
  required String filePath,
  String? fileName,
  String? preselectedTargetId,
}) {
  return showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _XwrzPrintSheetBody(
      initialFilePath: filePath,
      initialFileName: fileName,
      preselectedTargetId: preselectedTargetId,
    ),
  );
}

class _XwrzPrintSheetBody extends StatefulWidget {
  final String initialFilePath;
  final String? initialFileName;
  final String? preselectedTargetId;

  const _XwrzPrintSheetBody({
    Key? key,
    required this.initialFilePath,
    this.initialFileName,
    this.preselectedTargetId,
  }) : super(key: key);

  @override
  State<_XwrzPrintSheetBody> createState() => _XwrzPrintSheetBodyState();
}

class _XwrzPrintSheetBodyState extends State<_XwrzPrintSheetBody> {
  final _svc = XwrzMobilePrintService.instance;

  late String _currentSourcePath;
  String? _currentSourceName;

  XwrzPreparedPrintDoc? _doc;
  bool _preparingDoc = true;
  String? _prepareError;

  int _previewPage = 1;
  final Map<int, Uint8List> _pagePreviewCache = {};
  bool _loadingPagePreview = false;

  List<XwrzPrintTarget> _targets = const [];
  bool _loadingTargets = true;
  String? _selectedTargetId;
  String _selectedPrinterName = ''; // '' means target PC's default physical printer

  XwrzPrintOptions _options = const XwrzPrintOptions();
  bool _customPageRange = false;
  bool _showAdvanced = false;
  bool _submitting = false;

  final TextEditingController _startPageCtrl = TextEditingController(text: '1');
  final TextEditingController _endPageCtrl = TextEditingController(text: '1');

  @override
  void initState() {
    super.initState();
    _currentSourcePath = widget.initialFilePath;
    _currentSourceName = widget.initialFileName;
    _loadAll();
  }

  @override
  void dispose() {
    _startPageCtrl.dispose();
    _endPageCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    await Future.wait([
      _prepareCurrentDoc(orientation: _options.orientation),
      _refreshTargets(),
    ]);
  }

  Future<void> _prepareCurrentDoc({required String orientation}) async {
    if (!mounted) return;
    setState(() {
      _preparingDoc = true;
      _prepareError = null;
    });
    try {
      final prepared = await _svc.prepareDocument(
        _currentSourcePath,
        fileName: _currentSourceName,
        orientation: orientation,
      );
      if (!mounted) return;
      _pagePreviewCache.clear();
      if (prepared.previewPng != null) {
        _pagePreviewCache[1] = prepared.previewPng!;
      }
      setState(() {
        _doc = prepared;
        _preparingDoc = false;
        _previewPage = 1;
        _options = _options.copyWith(
          totalPages: prepared.pageCount,
          pageStart: 1,
          pageEnd: _customPageRange
              ? _options.pageEnd.clamp(1, prepared.pageCount)
              : 0,
        );
        _startPageCtrl.text = '1';
        _endPageCtrl.text = '${prepared.pageCount}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _preparingDoc = false;
        _prepareError = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _refreshTargets() async {
    if (!mounted) return;
    setState(() => _loadingTargets = true);
    try {
      final list = await _svc.fetchTargets();
      if (!mounted) return;
      String? chosenId = widget.preselectedTargetId?.replaceAll(' ', '').trim();
      if (chosenId == null ||
          chosenId.isEmpty ||
          !list.any((t) => t.id == chosenId)) {
        final saved = _svc.getLastTargetId();
        if (saved.isNotEmpty && list.any((t) => t.id == saved)) {
          chosenId = saved;
        } else if (list.isNotEmpty) {
          chosenId = list.first.id;
        }
      }
      var chosenPrinter = '';
      if (chosenId != null) {
        final target = list.firstWhere((t) => t.id == chosenId);
        chosenPrinter = _resolveInitialPrinterForTarget(target);
      }
      setState(() {
        _targets = list;
        _selectedTargetId = chosenId;
        _selectedPrinterName = chosenPrinter;
        _loadingTargets = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingTargets = false);
    }
  }

  String _resolveInitialPrinterForTarget(XwrzPrintTarget target) {
    final saved = _svc.getSavedPrinterForTarget(target.id);
    if (saved.isNotEmpty && target.printers.contains(saved)) {
      return saved;
    }
    if (target.defaultPrinter.isNotEmpty &&
        target.printers.contains(target.defaultPrinter)) {
      return target.defaultPrinter;
    }
    return '';
  }

  XwrzPrintTarget? get _currentTarget {
    if (_selectedTargetId == null) return null;
    for (final t in _targets) {
      if (t.id == _selectedTargetId) return t;
    }
    return null;
  }

  Future<void> _changePreviewPage(int nextPage) async {
    final doc = _doc;
    if (doc == null) return;
    final clamped = nextPage.clamp(1, doc.pageCount);
    if (clamped == _previewPage) return;
    setState(() => _previewPage = clamped);
    if (_pagePreviewCache.containsKey(clamped)) return;

    setState(() => _loadingPagePreview = true);
    final png = await _svc.renderPagePreview(doc.pdfPath, clamped);
    if (!mounted) return;
    if (png != null) {
      _pagePreviewCache[clamped] = png;
    }
    setState(() => _loadingPagePreview = false);
  }

  Future<void> _onToggleOrientation(String nextOrient) async {
    if (_options.orientation == nextOrient) return;
    setState(() {
      _options = _options.copyWith(orientation: nextOrient);
    });
    // Re-paginate images & Office docs so page aspect ratio updates cleanly
    final kind = _doc?.sourceKind ?? '';
    if (kind == 'image' || kind == 'office') {
      await _prepareCurrentDoc(orientation: nextOrient);
    }
  }

  Future<void> _pickReplacementFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const [
        'pdf',
        'jpg',
        'jpeg',
        'png',
        'heic',
        'webp',
        'doc',
        'docx',
        'xls',
        'xlsx',
        'ppt',
        'pptx',
        'txt',
        'rtf',
      ],
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.single.path;
    if (path == null || path.isEmpty) return;
    _currentSourcePath = path;
    _currentSourceName = result.files.single.name;
    await _prepareCurrentDoc(orientation: _options.orientation);
  }

  Future<void> _handleSubmit() async {
    final doc = _doc;
    final target = _currentTarget;
    if (doc == null || _preparingDoc) return;
    if (!_svc.isLoggedIn) {
      await ensureXwrzAliyunServerConfig();
      await loginDialog();
      await _refreshTargets();
      return;
    }
    if (target == null) {
      showToast('请先在目标 Windows 电脑上登录同一个星网账号');
      return;
    }

    var finalOpts = _options;
    if (_customPageRange) {
      final s = (int.tryParse(_startPageCtrl.text.trim()) ?? 1)
          .clamp(1, doc.pageCount);
      final e = (int.tryParse(_endPageCtrl.text.trim()) ?? doc.pageCount)
          .clamp(s, doc.pageCount);
      finalOpts = finalOpts.copyWith(pageStart: s, pageEnd: e);
    } else {
      finalOpts = finalOpts.copyWith(pageStart: 1, pageEnd: 0);
    }

    setState(() => _submitting = true);
    try {
      HapticFeedback.lightImpact();
      final jobId = await _svc.submitPrintJob(
        targetId: target.id,
        pdfPath: doc.pdfPath,
        fileName: doc.fileName,
        printerName: _selectedPrinterName,
        options: finalOpts,
      );
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      showToast(
        target.printOnline
            ? '已发送至 ${target.name}，正在驱动打印机出纸'
            : '已提交云端队列，${target.name} 上线后将自动出纸',
      );
      Navigator.of(context).pop(jobId);
      _svc.onSwitchToPrintTab?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() => _submitting = false);
      showToast(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    final mq = MediaQuery.of(context);
    final reduceMotion = mq.disableAnimations;

    return Container(
      constraints: BoxConstraints(
        maxHeight: mq.size.height * 0.90,
      ),
      decoration: BoxDecoration(
        color: t.bgCanvas,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        border: Border.all(color: t.borderHairline, width: 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildSheetHeader(t),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildPaperPreviewStage(t, reduceMotion),
                  const SizedBox(height: 12),
                  _buildTargetAndPrinterCard(t),
                  const SizedBox(height: 12),
                  _buildPrintParametersCard(t),
                ],
              ),
            ),
          ),
          _buildBottomActionFooter(t, mq),
        ],
      ),
    );
  }

  Widget _buildSheetHeader(XwrzTokens t) {
    return XwrzGlassSurface(
      topBorderOnly: false,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 5,
            decoration: BoxDecoration(
              color: t.textTertiary.withOpacity(0.45),
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Semantics(
                button: true,
                label: '取消远程打印',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _submitting ? null : () => Navigator.of(context).pop(),
                  child: Container(
                    constraints:
                        const BoxConstraints(minWidth: 56, minHeight: 44),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(
                      '取消',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w500,
                        color: t.accentText,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  '远程打印',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: t.textPrimary,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              Semantics(
                button: true,
                label: '更换打印文件',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: (_submitting || _preparingDoc)
                      ? null
                      : _pickReplacementFile,
                  child: Container(
                    constraints:
                        const BoxConstraints(minWidth: 56, minHeight: 44),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(
                      '换文件',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: t.accentText,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Signature Element: Real A4 aspect-ratio paper stage with live monochrome & orientation feedback.
  Widget _buildPaperPreviewStage(XwrzTokens t, bool reduceMotion) {
    final doc = _doc;
    final isLandscape = _options.isLandscape;
    final paperW = isLandscape ? 124.0 : 92.0;
    final paperH = isLandscape ? 88.0 : 130.0;
    final previewBytes = _pagePreviewCache[_previewPage];

    return Container(
      decoration: t.cardDecoration(radius: 18),
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Physical A4 Paper Sheet Miniature
          AnimatedContainer(
            duration:
                reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            width: paperW,
            height: paperH,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: const Color(0xFFCBD5E1),
                width: 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(t.isDark ? 0.35 : 0.10),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: _preparingDoc || _loadingPagePreview
                ? const Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    ),
                  )
                : (previewBytes != null
                    ? Padding(
                        padding: const EdgeInsets.all(4),
                        child: _options.isMono
                            ? ColorFiltered(
                                colorFilter: _kMonochromePaperFilter,
                                child: Image.memory(
                                  previewBytes,
                                  fit: BoxFit.contain,
                                ),
                              )
                            : Image.memory(
                                previewBytes,
                                fit: BoxFit.contain,
                              ),
                      )
                    : Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.description_outlined,
                              size: 30,
                              color: _options.isMono
                                  ? const Color(0xFF475569)
                                  : const Color(0xFF0055D4),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'A4',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF475569),
                              ),
                            ),
                          ],
                        ),
                      )),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: _prepareError != null
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '文档解析失败',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          color: t.signalErrorFg,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _prepareError!,
                        style: TextStyle(
                          fontSize: 13,
                          color: t.textSecondary,
                          height: 1.35,
                        ),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        doc?.fileName ??
                            widget.initialFileName ??
                            '正在排版并生成 A4 预览...',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: t.textPrimary,
                          height: 1.25,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _buildMetaPill(
                            t,
                            icon: Icons.layers_outlined,
                            text: _preparingDoc
                                ? '解析页数中...'
                                : '共 ${doc?.pageCount ?? 1} 页 · A4',
                          ),
                          _buildMetaPill(
                            t,
                            icon: _options.isMono
                                ? Icons.contrast_rounded
                                : Icons.palette_outlined,
                            text: _options.isMono ? '黑白预览' : '彩色预览',
                          ),
                        ],
                      ),
                      if (doc != null && doc.pageCount > 1) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            _buildMiniPageBtn(
                              t,
                              icon: Icons.chevron_left_rounded,
                              enabled: _previewPage > 1 && !_loadingPagePreview,
                              label: '上一页预览',
                              onTap: () => _changePreviewPage(_previewPage - 1),
                            ),
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 8),
                              child: Text(
                                '第 $_previewPage / ${doc.pageCount} 页',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.textSecondary,
                                ),
                              ),
                            ),
                            _buildMiniPageBtn(
                              t,
                              icon: Icons.chevron_right_rounded,
                              enabled: _previewPage < doc.pageCount &&
                                  !_loadingPagePreview,
                              label: '下一页预览',
                              onTap: () => _changePreviewPage(_previewPage + 1),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetaPill(
    XwrzTokens t, {
    required IconData icon,
    required String text,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: t.surfaceSubtle,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: t.borderHairline, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: t.textSecondary),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: t.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMiniPageBtn(
    XwrzTokens t, {
    required IconData icon,
    required bool enabled,
    required String label,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      label: label,
      enabled: enabled,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: enabled ? onTap : null,
        child: Container(
          width: 34,
          height: 32,
          decoration: BoxDecoration(
            color: t.surfaceSubtle,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: t.borderHairline),
          ),
          child: Icon(
            icon,
            size: 18,
            color: enabled ? t.textPrimary : t.textTertiary.withOpacity(0.4),
          ),
        ),
      ),
    );
  }

  Widget _buildTargetAndPrinterCard(XwrzTokens t) {
    if (!_svc.isLoggedIn) {
      return Container(
        decoration: t.cardDecoration(radius: 18),
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(Icons.account_circle_outlined, size: 26, color: t.accentText),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '尚未登录星网账号',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: t.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '登录后自动加载您名下连接打印机的电脑',
                    style: TextStyle(fontSize: 12.5, color: t.textSecondary),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: () async {
                await ensureXwrzAliyunServerConfig();
                await loginDialog();
                await _refreshTargets();
              },
              child: const Text('去登录'),
            ),
          ],
        ),
      );
    }

    final target = _currentTarget;

    return Container(
      decoration: t.cardDecoration(radius: 18),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '目标电脑与物理打印机',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: t.textSecondary,
                ),
              ),
              const Spacer(),
              if (_loadingTargets)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _refreshTargets,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.refresh_rounded,
                            size: 14, color: t.accentText),
                        const SizedBox(width: 3),
                        Text(
                          '刷新',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.accentText,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (_targets.isEmpty && !_loadingTargets)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '当前账号下暂未发现已登录的 Windows 电脑。请在连有打印机的电脑上打开星网远控并登录同一账号。',
                style: TextStyle(
                  fontSize: 13.5,
                  color: t.signalWarnFg,
                  height: 1.4,
                ),
              ),
            )
          else if (target != null) ...[
            // Row 1: Target Computer Picker
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _showTargetPickerModal(t),
              child: Container(
                constraints: const BoxConstraints(minHeight: 50),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: t.surfaceSubtle,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.borderHairline),
                ),
                child: Row(
                  children: [
                    Icon(Icons.desktop_windows_rounded,
                        size: 20, color: t.accentText),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            target.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              color: t.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Icon(
                                target.printOnline
                                    ? Icons.check_circle_rounded
                                    : Icons.schedule_rounded,
                                size: 13,
                                color: target.printOnline
                                    ? t.signalReadyFg
                                    : t.signalWarnFg,
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  target.printOnline
                                      ? '在线可立即出纸 · ID ${formatGroupedId(target.id)}'
                                      : '电脑当前离线 · 开机后自动补打',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: target.printOnline
                                        ? t.signalReadyFg
                                        : t.signalWarnFg,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.unfold_more_rounded,
                        size: 20, color: t.textSecondary),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            // Row 2: Physical Printer Picker on that Computer
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => _showPrinterPickerModal(t, target),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: t.surfaceSubtle,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: t.borderHairline),
                ),
                child: Row(
                  children: [
                    Icon(Icons.print_rounded, size: 19, color: t.textPrimary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _selectedPrinterName.isEmpty
                                ? (target.defaultPrinter.isNotEmpty
                                    ? '${target.defaultPrinter}（默认）'
                                    : '自动使用电脑默认物理打印机')
                                : (_selectedPrinterName == target.defaultPrinter
                                    ? '$_selectedPrinterName（默认）'
                                    : _selectedPrinterName),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: t.textPrimary,
                            ),
                          ),
                          if (target.printers.length > 1)
                            Text(
                              '共检测到 ${target.printers.length} 台物理打印机，点击切换',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: t.textSecondary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    Icon(Icons.unfold_more_rounded,
                        size: 20, color: t.textSecondary),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _showTargetPickerModal(XwrzTokens t) async {
    final chosen = await showModalBottomSheet<XwrzPrintTarget>(
      context: context,
      backgroundColor: t.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 5,
                  decoration: BoxDecoration(
                    color: t.textTertiary.withOpacity(0.4),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '选择出纸电脑',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: t.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _targets.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, color: t.borderHairline),
                  itemBuilder: (_, idx) {
                    final item = _targets[idx];
                    final selected = item.id == _selectedTargetId;
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                      leading: Icon(
                        Icons.desktop_windows_rounded,
                        color: selected ? t.accentText : t.textSecondary,
                      ),
                      title: Text(
                        item.name,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: t.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        item.printOnline
                            ? '在线可出纸 · ${item.defaultPrinter.isNotEmpty ? item.defaultPrinter : "默认打印机"}'
                            : '当前离线 · 提交后开机自动打印',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: item.printOnline
                              ? t.signalReadyFg
                              : t.textSecondary,
                        ),
                      ),
                      trailing: selected
                          ? Icon(Icons.check_rounded, color: t.accentText)
                          : null,
                      onTap: () => Navigator.of(ctx).pop(item),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null && mounted) {
      setState(() {
        _selectedTargetId = chosen.id;
        _selectedPrinterName = _resolveInitialPrinterForTarget(chosen);
      });
    }
  }

  Future<void> _showPrinterPickerModal(
    XwrzTokens t,
    XwrzPrintTarget target,
  ) async {
    final options = <String>['', ...target.printers];
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: t.surfaceCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 5,
                  decoration: BoxDecoration(
                    color: t.textTertiary.withOpacity(0.4),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '选择 ${target.name} 上的打印机',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: t.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: options.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, color: t.borderHairline),
                  itemBuilder: (_, idx) {
                    final prn = options[idx];
                    final selected = prn == _selectedPrinterName;
                    final isDefault =
                        prn.isNotEmpty && prn == target.defaultPrinter;
                    final title = prn.isEmpty
                        ? (target.defaultPrinter.isNotEmpty
                            ? '自动使用系统默认（${target.defaultPrinter}）'
                            : '自动使用电脑系统默认打印机')
                        : (isDefault ? '$prn（系统默认）' : prn);
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                      leading: Icon(
                        Icons.print_rounded,
                        color: selected ? t.accentText : t.textSecondary,
                      ),
                      title: Text(
                        title,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w500,
                          color: t.textPrimary,
                        ),
                      ),
                      trailing: selected
                          ? Icon(Icons.check_rounded, color: t.accentText)
                          : null,
                      onTap: () => Navigator.of(ctx).pop(prn),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null && mounted) {
      setState(() => _selectedPrinterName = chosen);
    }
  }

  Widget _buildPrintParametersCard(XwrzTokens t) {
    final totalPages = _doc?.pageCount ?? 1;

    return Container(
      decoration: t.cardDecoration(radius: 18),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 1. Copies Stepper
          Row(
            children: [
              Expanded(
                child: Text(
                  '打印份数',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: t.textPrimary,
                  ),
                ),
              ),
              _buildStepperBtn(
                t,
                icon: Icons.remove_rounded,
                label: '减少份数',
                enabled: _options.copies > 1,
                onTap: () => setState(() {
                  _options = _options.copyWith(copies: _options.copies - 1);
                }),
              ),
              Container(
                constraints: const BoxConstraints(minWidth: 64),
                alignment: Alignment.center,
                child: Text(
                  '${_options.copies} 份',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: t.textPrimary,
                  ),
                ),
              ),
              _buildStepperBtn(
                t,
                icon: Icons.add_rounded,
                label: '增加份数',
                enabled: _options.copies < 99,
                onTap: () => setState(() {
                  _options = _options.copyWith(copies: _options.copies + 1);
                }),
              ),
            ],
          ),
          Divider(height: 20, color: t.borderHairline),

          // 2. Color Mode (Mono / Color)
          _buildSegmentedParamRow(
            t,
            label: '输出色彩',
            currentValue: _options.colorMode,
            choices: const [
              _SegmentChoice('mono', '黑白', Icons.contrast_rounded),
              _SegmentChoice('color', '彩色', Icons.palette_outlined),
            ],
            onChanged: (val) => setState(() {
              _options = _options.copyWith(colorMode: val);
            }),
          ),
          Divider(height: 20, color: t.borderHairline),

          // 3. Duplex Mode
          _buildSegmentedParamRow(
            t,
            label: '单双面',
            currentValue: _options.duplex,
            choices: const [
              _SegmentChoice('simplex', '单面', null),
              _SegmentChoice('long', '双面长边', null),
              _SegmentChoice('short', '双面短边', null),
            ],
            onChanged: (val) => setState(() {
              _options = _options.copyWith(duplex: val);
            }),
          ),
          Divider(height: 20, color: t.borderHairline),

          // 4. Orientation
          _buildSegmentedParamRow(
            t,
            label: '纸张方向',
            currentValue: _options.orientation,
            choices: const [
              _SegmentChoice('portrait', '纵向', Icons.crop_portrait_rounded),
              _SegmentChoice('landscape', '横向', Icons.crop_landscape_rounded),
            ],
            onChanged: _onToggleOrientation,
          ),

          // 5. Progressive Disclosure: Advanced Options (Page Range & Fit)
          Divider(height: 18, color: t.borderHairline),
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _showAdvanced = !_showAdvanced),
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                children: [
                  Icon(
                    _showAdvanced
                        ? Icons.keyboard_arrow_down_rounded
                        : Icons.keyboard_arrow_right_rounded,
                    size: 20,
                    color: t.textSecondary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '更多选项',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: t.textSecondary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _customPageRange
                        ? '第 ${_startPageCtrl.text}-${_endPageCtrl.text} 页'
                        : '全部页面 · ${_options.fitToPage ? "适应边距" : "原尺寸"}',
                    style: TextStyle(
                      fontSize: 13,
                      color: t.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_showAdvanced) ...[
            const SizedBox(height: 8),
            if (totalPages > 1) ...[
              _buildSegmentedParamRow(
                t,
                label: '页码范围',
                currentValue: _customPageRange ? 'custom' : 'all',
                choices: [
                  _SegmentChoice('all', '全部 ($totalPages页)', null),
                  const _SegmentChoice('custom', '指定页码', null),
                ],
                onChanged: (v) => setState(() {
                  _customPageRange = (v == 'custom');
                }),
              ),
              if (_customPageRange) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Text(
                      '从第',
                      style: TextStyle(fontSize: 14, color: t.textSecondary),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 68,
                      child: TextField(
                        controller: _startPageCtrl,
                        keyboardType: TextInputType.number,
                        textAlign: TextAlign.center,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 10),
                          filled: true,
                          fillColor: t.surfaceSubtle,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: t.borderHairline),
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        '页 至 第',
                        style: TextStyle(fontSize: 14, color: t.textSecondary),
                      ),
                    ),
                    SizedBox(
                      width: 68,
                      child: TextField(
                        controller: _endPageCtrl,
                        keyboardType: TextInputType.number,
                        textAlign: TextAlign.center,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 10),
                          filled: true,
                          fillColor: t.surfaceSubtle,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide(color: t.borderHairline),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '页',
                      style: TextStyle(fontSize: 14, color: t.textSecondary),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 12),
            ],
            _buildSegmentedParamRow(
              t,
              label: '版面缩放',
              currentValue: _options.fitToPage ? 'fit' : 'actual',
              choices: const [
                _SegmentChoice('fit', '适应纸张边距', null),
                _SegmentChoice('actual', '原始比例 100%', null),
              ],
              onChanged: (v) => setState(() {
                _options = _options.copyWith(fitToPage: v == 'fit');
              }),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStepperBtn(
    XwrzTokens t, {
    required IconData icon,
    required String label,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      label: label,
      enabled: enabled,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: enabled ? onTap : null,
        child: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: t.surfaceSubtle,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: t.borderHairline),
          ),
          child: Icon(
            icon,
            size: 20,
            color: enabled ? t.textPrimary : t.textTertiary.withOpacity(0.35),
          ),
        ),
      ),
    );
  }

  Widget _buildSegmentedParamRow(
    XwrzTokens t, {
    required String label,
    required String currentValue,
    required List<_SegmentChoice> choices,
    required ValueChanged<String> onChanged,
  }) {
    return Row(
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w600,
            color: t.textPrimary,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: t.surfaceSubtle,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: t.borderHairline, width: 0.8),
            ),
            child: Row(
              children: choices.map((c) {
                final selected = c.value == currentValue;
                return Expanded(
                  child: Semantics(
                    button: true,
                    selected: selected,
                    label: '$label ${c.title}',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onChanged(c.value),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 38),
                        alignment: Alignment.center,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          color: selected ? t.surfaceCard : Colors.transparent,
                          borderRadius: BorderRadius.circular(9),
                          border: selected
                              ? Border.all(color: t.borderHairline, width: 0.8)
                              : null,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (c.icon != null) ...[
                              Icon(
                                c.icon,
                                size: 15,
                                color:
                                    selected ? t.accentText : t.textSecondary,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Flexible(
                              child: Text(
                                c.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: selected
                                      ? t.textPrimary
                                      : t.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBottomActionFooter(XwrzTokens t, MediaQueryData mq) {
    final doc = _doc;
    final target = _currentTarget;
    final canPrint = !_preparingDoc &&
        _prepareError == null &&
        doc != null &&
        !_submitting &&
        (!_svc.isLoggedIn || target != null);

    int totalSheets = doc?.pageCount ?? 1;
    if (_customPageRange && doc != null) {
      final s = (int.tryParse(_startPageCtrl.text.trim()) ?? 1)
          .clamp(1, doc.pageCount);
      final e = (int.tryParse(_endPageCtrl.text.trim()) ?? doc.pageCount)
          .clamp(s, doc.pageCount);
      totalSheets = (e - s + 1) * _options.copies;
    } else if (doc != null) {
      totalSheets = doc.pageCount * _options.copies;
    }

    final btnLabel = !_svc.isLoggedIn
        ? '登录账号并继续打印'
        : (_submitting
            ? '正在加密上传至打印主机...'
            : (target?.printOnline == false
                ? '提交离线打印队列（共 $totalSheets 页）'
                : '立即打印（共 $totalSheets 页）'));

    return Container(
      padding: EdgeInsets.fromLTRB(
        16,
        10,
        16,
        mq.padding.bottom > 0 ? mq.padding.bottom : 14,
      ),
      decoration: BoxDecoration(
        color: t.surfaceCard,
        border: Border(top: BorderSide(color: t.borderHairline, width: 0.8)),
      ),
      child: SizedBox(
        width: double.infinity,
        height: 50,
        child: ElevatedButton.icon(
          onPressed: canPrint ? _handleSubmit : null,
          icon: _submitting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.print_rounded, size: 20, color: Colors.white),
          label: Text(
            btnLabel,
            style: const TextStyle(
              fontSize: 16.5,
              fontWeight: FontWeight.w700,
              color: Colors.white,
              letterSpacing: 0.2,
            ),
          ),
          style: ElevatedButton.styleFrom(
            backgroundColor: t.accentPrimary,
            disabledBackgroundColor: t.accentPrimary.withOpacity(0.4),
            foregroundColor: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
      ),
    );
  }
}

class _SegmentChoice {
  final String value;
  final String title;
  final IconData? icon;

  const _SegmentChoice(this.value, this.title, this.icon);
}
