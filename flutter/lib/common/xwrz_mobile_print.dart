import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

const String kXwrzDefaultApiBase = 'http://112.126.74.165:21114';
const String kOptLastMobilePrintTarget = 'xwrz-mobile-last-print-target';
const String kOptLastMobilePrinterPrefix = 'xwrz-mobile-printer-';

class XwrzPrintTarget {
  final String id;
  final String name;
  final String hostname;
  final String os;
  final bool online;
  final bool printOnline;
  final bool supportsPdf;
  final int lastSeen;
  final List<String> printers;
  final String defaultPrinter;

  const XwrzPrintTarget({
    required this.id,
    required this.name,
    required this.hostname,
    required this.os,
    required this.online,
    required this.printOnline,
    required this.supportsPdf,
    required this.lastSeen,
    required this.printers,
    required this.defaultPrinter,
  });

  factory XwrzPrintTarget.fromJson(Map<String, dynamic> j) {
    final rawPrns = j['printers'];
    final prnList = rawPrns is List
        ? rawPrns
            .map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList()
        : <String>[];
    final cleanId = (j['id'] ?? '').toString().replaceAll(' ', '').trim();
    final rawName = (j['name'] ?? '').toString().trim();
    final rawHost = (j['hostname'] ?? '').toString().trim();
    return XwrzPrintTarget(
      id: cleanId,
      name: rawName.isNotEmpty
          ? rawName
          : (rawHost.isNotEmpty ? rawHost : '电脑 ${formatGroupedId(cleanId)}'),
      hostname: rawHost,
      os: (j['os'] ?? 'Windows').toString(),
      online: j['online'] == true,
      printOnline: j['print_online'] == true,
      supportsPdf: j['supports_pdf'] != false,
      lastSeen: (j['last_seen'] is int)
          ? (j['last_seen'] as int)
          : int.tryParse('${j['last_seen'] ?? 0}') ?? 0,
      printers: prnList,
      defaultPrinter: (j['default_printer'] ?? '').toString().trim(),
    );
  }

  String get defaultPrinterDisplay =>
      defaultPrinter.isNotEmpty
          ? defaultPrinter
          : (printers.isNotEmpty ? printers.first : '');

  bool get hasPhysicalPrinters => printers.isNotEmpty;
}

/// Flattened, user-centric Cloud Printer choice across all bound Windows PCs.
/// Lets mobile users pick "scx4321 (win-mt43c9qil78)" directly in one tap
/// without guessing which computer hostname owns which physical printer.
class XwrzCloudPrinterChoice {
  final XwrzPrintTarget target;
  final String printerName; // '' means target PC's system default printer
  final bool isDefaultOnTarget;

  const XwrzCloudPrinterChoice({
    required this.target,
    required this.printerName,
    this.isDefaultOnTarget = false,
  });

  String get key => '${target.id}::${printerName.trim()}';

  bool get hasVerifiedPrinter =>
      printerName.isNotEmpty || target.hasPhysicalPrinters;

  String get primaryTitle {
    if (printerName.isNotEmpty) {
      return printerName;
    }
    if (target.defaultPrinterDisplay.isNotEmpty) {
      return target.defaultPrinterDisplay;
    }
    return '${target.name}（未检测到实体打印机）';
  }

  String get secondarySubtitle {
    final hostLabel = '${target.name}（ID ${formatGroupedId(target.id)}）';
    if (!target.printOnline) {
      return '$hostLabel · 离线（开机自动补打）';
    }
    if (!hasVerifiedPrinter) {
      return '$hostLabel · 在线但未连接物理打印机';
    }
    return isDefaultOnTarget
        ? '$hostLabel · 在线可出纸 · 默认'
        : '$hostLabel · 在线可出纸';
  }
}

class XwrzPrintOptions {
  final int copies;
  final String colorMode; // 'mono' | 'color'
  final String duplex; // 'simplex' | 'long' | 'short'
  final String orientation; // 'portrait' | 'landscape'
  final int pageStart;
  final int pageEnd; // 0 means through last page
  final bool fitToPage;
  final int totalPages;

  const XwrzPrintOptions({
    this.copies = 1,
    this.colorMode = 'mono',
    this.duplex = 'simplex',
    this.orientation = 'portrait',
    this.pageStart = 1,
    this.pageEnd = 0,
    this.fitToPage = true,
    this.totalPages = 1,
  });

  bool get isMono => colorMode == 'mono';
  bool get isLandscape => orientation == 'landscape';

  int get effectivePageCount {
    final end = (pageEnd <= 0 || pageEnd > totalPages) ? totalPages : pageEnd;
    final start = pageStart.clamp(1, totalPages);
    return (end >= start) ? (end - start + 1) : totalPages;
  }

  XwrzPrintOptions copyWith({
    int? copies,
    String? colorMode,
    String? duplex,
    String? orientation,
    int? pageStart,
    int? pageEnd,
    bool? fitToPage,
    int? totalPages,
  }) {
    return XwrzPrintOptions(
      copies: copies ?? this.copies,
      colorMode: colorMode ?? this.colorMode,
      duplex: duplex ?? this.duplex,
      orientation: orientation ?? this.orientation,
      pageStart: pageStart ?? this.pageStart,
      pageEnd: pageEnd ?? this.pageEnd,
      fitToPage: fitToPage ?? this.fitToPage,
      totalPages: totalPages ?? this.totalPages,
    );
  }

  Map<String, dynamic> toJson() => {
        'copies': copies.clamp(1, 99),
        'color_mode': colorMode,
        'duplex': duplex,
        'orientation': orientation,
        'page_start': pageStart,
        'page_end': pageEnd,
        'fit_to_page': fitToPage,
        'total_pages': totalPages,
      };

  String summaryLabel() {
    final parts = <String>[
      '$copies 份',
      isMono ? '黑白' : '彩色',
      duplex == 'long'
          ? '双面(长边)'
          : (duplex == 'short' ? '双面(短边)' : '单面'),
      isLandscape ? '横向' : '纵向',
    ];
    if (pageEnd > 0 && (pageStart > 1 || pageEnd < totalPages)) {
      parts.add('第 $pageStart-$pageEnd 页');
    }
    return parts.join(' · ');
  }
}

class XwrzPrintJobRecord {
  final int id;
  final String targetId;
  final String targetName;
  final String fileName;
  final String printerName;
  final String status; // 'queued' | 'printing' | 'done' | 'error'
  final String errorMsg;
  final int createdAt;
  final int updatedAt;
  final XwrzPrintOptions options;

  const XwrzPrintJobRecord({
    required this.id,
    required this.targetId,
    required this.targetName,
    required this.fileName,
    required this.printerName,
    required this.status,
    required this.errorMsg,
    required this.createdAt,
    required this.updatedAt,
    required this.options,
  });

  bool get isActive => status == 'queued' || status == 'printing';

  factory XwrzPrintJobRecord.fromJson(Map<String, dynamic> j) {
    final o = (j['options'] is Map)
        ? Map<String, dynamic>.from(j['options'] as Map)
        : const <String, dynamic>{};
    return XwrzPrintJobRecord(
      id: (j['id'] is int)
          ? (j['id'] as int)
          : int.tryParse('${j['id'] ?? 0}') ?? 0,
      targetId: (j['target_id'] ?? '').toString(),
      targetName: (j['target_name'] ?? '').toString(),
      fileName: (j['file_name'] ?? '打印文档').toString(),
      printerName: (j['printer_name'] ?? '').toString(),
      status: (j['status'] ?? 'queued').toString(),
      errorMsg: (j['error_msg'] ?? '').toString(),
      createdAt: (j['created_at'] is int)
          ? (j['created_at'] as int)
          : int.tryParse('${j['created_at'] ?? 0}') ?? 0,
      updatedAt: (j['updated_at'] is int)
          ? (j['updated_at'] as int)
          : int.tryParse('${j['updated_at'] ?? 0}') ?? 0,
      options: XwrzPrintOptions(
        copies: (o['copies'] is int) ? (o['copies'] as int) : 1,
        colorMode: (o['color_mode'] ?? 'mono').toString(),
        duplex: (o['duplex'] ?? 'simplex').toString(),
        orientation: (o['orientation'] ?? 'portrait').toString(),
        pageStart: (o['page_start'] is int) ? (o['page_start'] as int) : 1,
        pageEnd: (o['page_end'] is int) ? (o['page_end'] as int) : 0,
        fitToPage: o['fit_to_page'] != false,
        totalPages: (o['total_pages'] is int) ? (o['total_pages'] as int) : 1,
      ),
    );
  }
}

class XwrzPreparedPrintDoc {
  final String originalPath;
  final String pdfPath;
  final String fileName;
  final int pageCount;
  final Uint8List? previewPng;
  final String sourceKind; // 'pdf' | 'image' | 'office'

  const XwrzPreparedPrintDoc({
    required this.originalPath,
    required this.pdfPath,
    required this.fileName,
    required this.pageCount,
    required this.previewPng,
    required this.sourceKind,
  });
}

typedef SharedFilePrintHandler = void Function(String filePath, String fileName);

class XwrzMobilePrintService {
  static final XwrzMobilePrintService instance = XwrzMobilePrintService._();
  XwrzMobilePrintService._();

  static const MethodChannel _channel = MethodChannel('com.xwrzkj/mobile_print');

  bool _channelInitialized = false;
  SharedFilePrintHandler? _onSharedFile;
  VoidCallback? onJobsChanged;
  VoidCallback? onSwitchToPrintTab;

  void registerSharedFileHandler(
    SharedFilePrintHandler handler, {
    VoidCallback? switchToPrintTab,
  }) {
    _onSharedFile = handler;
    if (switchToPrintTab != null) {
      onSwitchToPrintTab = switchToPrintTab;
    }
    _ensureChannelInitialized();
    _checkInitialSharedFile();
  }

  void unregisterSharedFileHandler(SharedFilePrintHandler handler) {
    if (identical(_onSharedFile, handler)) {
      _onSharedFile = null;
    }
  }

  void _ensureChannelInitialized() {
    if (_channelInitialized || !isIOS) return;
    _channelInitialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedFile' && call.arguments is Map) {
        final map = Map<String, dynamic>.from(call.arguments as Map);
        final path = (map['path'] ?? '').toString();
        final name = (map['name'] ?? p.basename(path)).toString();
        if (path.isNotEmpty) {
          // Consume native pending cache so we don't open twice
          try {
            await _channel.invokeMethod('consumePendingSharedFile');
          } catch (_) {}
          _onSharedFile?.call(path, name);
        }
      }
    });
  }

  Future<void> _checkInitialSharedFile() async {
    if (!isIOS) return;
    try {
      final res = await _channel.invokeMethod('consumePendingSharedFile');
      if (res is Map) {
        final map = Map<String, dynamic>.from(res);
        final path = (map['path'] ?? '').toString();
        final name = (map['name'] ?? p.basename(path)).toString();
        if (path.isNotEmpty) {
          _onSharedFile?.call(path, name);
        }
      }
    } catch (_) {}
  }

  Future<String> _resolveApiBase() async {
    await ensureXwrzAliyunServerConfig();
    try {
      final srv = (await bind.mainGetApiServer()).trim();
      if (srv.isNotEmpty) {
        return srv.endsWith('/') ? srv.substring(0, srv.length - 1) : srv;
      }
    } catch (_) {}
    return kXwrzDefaultApiBase;
  }

  String _getAccessToken() {
    return bind.mainGetLocalOption(key: 'access_token').trim();
  }

  bool get isLoggedIn =>
      _getAccessToken().isNotEmpty ||
      gFFI.userModel.userName.value.trim().isNotEmpty;

  String getLastTargetId() =>
      bind.mainGetLocalOption(key: kOptLastMobilePrintTarget).trim();

  Future<void> saveLastSelection(String targetId, String printerName) async {
    final clean = targetId.replaceAll(' ', '').trim();
    if (clean.isEmpty) return;
    await bind.mainSetLocalOption(
      key: kOptLastMobilePrintTarget,
      value: clean,
    );
    await bind.mainSetLocalOption(
      key: '$kOptLastMobilePrinterPrefix$clean',
      value: printerName.trim(),
    );
  }

  String getSavedPrinterForTarget(String targetId) {
    final clean = targetId.replaceAll(' ', '').trim();
    if (clean.isEmpty) return '';
    return bind
        .mainGetLocalOption(key: '$kOptLastMobilePrinterPrefix$clean')
        .trim();
  }

  Future<Map<String, dynamic>> _apiRequest(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final token = _getAccessToken();
    if (token.isEmpty) {
      throw Exception('请先登录星网账号以同步您的打印机电脑');
    }
    final base = await _resolveApiBase();
    final uri = Uri.parse('$base$path');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    client.badCertificateCallback = (_, __, ___) => true;
    try {
      final HttpClientRequest req;
      if (method == 'POST') {
        req = await client.postUrl(uri);
      } else {
        req = await client.getUrl(uri);
      }
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.contentType = ContentType.json;
      if (body != null) {
        final encoded = utf8.encode(jsonEncode(body));
        req.contentLength = encoded.length;
        req.add(encoded);
      }
      final resp = await req.close().timeout(timeout);
      final text = await utf8.decoder.bind(resp).join().timeout(timeout);
      final decoded = text.isNotEmpty
          ? (jsonDecode(text) as Map<String, dynamic>)
          : <String, dynamic>{};
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        return decoded;
      }
      final err = (decoded['error'] ?? '请求失败 (${resp.statusCode})').toString();
      throw Exception(err);
    } finally {
      client.close(force: false);
    }
  }

  Future<List<XwrzPrintTarget>> fetchTargets() async {
    if (_getAccessToken().isEmpty) return const [];
    try {
      final res = await _apiRequest('GET', '/api/xwrz/print/targets');
      final raw = res['targets'];
      final list = <XwrzPrintTarget>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map) {
            list.add(
              XwrzPrintTarget.fromJson(Map<String, dynamic>.from(item)),
            );
          }
        }
      }
      if (list.isNotEmpty) {
        return _sortTargetsPrinterFirst(list);
      }
    } catch (_) {}

    // Fallback: synthesize from AddressBook Windows peers if API targets empty
    final fallback = <XwrzPrintTarget>[];
    final seen = <String>{};
    for (final peer in gFFI.abModel.currentAbPeers) {
      final cleanId = peer.id.replaceAll(' ', '').trim();
      if (cleanId.isEmpty || seen.contains(cleanId)) continue;
      if (peer.platform.toLowerCase().contains('ios') ||
          peer.platform.toLowerCase().contains('android')) {
        continue;
      }
      seen.add(cleanId);
      fallback.add(
        XwrzPrintTarget(
          id: cleanId,
          name: peer.alias.isNotEmpty
              ? peer.alias
              : (peer.hostname.isNotEmpty
                  ? peer.hostname
                  : '电脑 ${formatGroupedId(cleanId)}'),
          hostname: peer.hostname,
          os: peer.platform.isEmpty ? 'Windows' : peer.platform,
          online: peer.online,
          printOnline: peer.online,
          supportsPdf: true,
          lastSeen: 0,
          printers: const [],
          defaultPrinter: '',
        ),
      );
    }
    return _sortTargetsPrinterFirst(fallback);
  }

  List<XwrzPrintTarget> _sortTargetsPrinterFirst(List<XwrzPrintTarget> input) {
    final copy = List<XwrzPrintTarget>.from(input);
    int score(XwrzPrintTarget t) {
      var s = 0;
      if (t.printOnline && t.hasPhysicalPrinters) s += 1000;
      if (t.hasPhysicalPrinters) s += 400;
      if (t.printOnline) s += 200;
      if (t.online) s += 100;
      return s;
    }

    copy.sort((a, b) {
      final diff = score(b) - score(a);
      if (diff != 0) return diff;
      return b.lastSeen.compareTo(a.lastSeen);
    });
    return copy;
  }

  /// Builds a flattened list of all physical cloud printers across all bound computers.
  /// Computers with real physical printers appear first (one entry per physical printer);
  /// computers without detected physical printers appear at the bottom as fallback hosts.
  List<XwrzCloudPrinterChoice> buildCloudPrinterChoices(
    List<XwrzPrintTarget> targets,
  ) {
    final sorted = _sortTargetsPrinterFirst(targets);
    final withPrinters = <XwrzCloudPrinterChoice>[];
    final withoutPrinters = <XwrzCloudPrinterChoice>[];

    for (final t in sorted) {
      if (t.printers.isNotEmpty) {
        final defName = t.defaultPrinterDisplay;
        final orderedPrns = <String>[
          if (defName.isNotEmpty && t.printers.contains(defName)) defName,
          ...t.printers.where((p) => p != defName),
        ];
        for (final prn in orderedPrns) {
          withPrinters.add(
            XwrzCloudPrinterChoice(
              target: t,
              printerName: prn,
              isDefaultOnTarget: prn == defName,
            ),
          );
        }
      } else {
        withoutPrinters.add(
          XwrzCloudPrinterChoice(
            target: t,
            printerName: '',
            isDefaultOnTarget: false,
          ),
        );
      }
    }
    return [...withPrinters, ...withoutPrinters];
  }

  /// Picks the best initial cloud printer choice:
  /// 1. Explicit `preselectedTargetId` (e.g. user tapped "发往此电脑打印" on a specific PC card)
  /// 2. Saved `(lastTargetId, savedPrinter)` — ONLY if that target actually has a physical printer
  ///    (or if no computer on the account has reported physical printers yet).
  /// 3. First online physical printer across the user's computers (e.g. `scx4321` on `win-mt43c9qil78`).
  XwrzCloudPrinterChoice? resolvePreferredChoice(
    List<XwrzPrintTarget> targets, {
    String? preselectedTargetId,
    String? preselectedPrinterName,
  }) {
    final choices = buildCloudPrinterChoices(targets);
    if (choices.isEmpty) return null;

    final anyHasRealPrinter = choices.any((c) => c.hasVerifiedPrinter);

    final explicitTid = (preselectedTargetId ?? '').replaceAll(' ', '').trim();
    final explicitPrn = (preselectedPrinterName ?? '').trim();
    if (explicitTid.isNotEmpty) {
      if (explicitPrn.isNotEmpty) {
        for (final c in choices) {
          if (c.target.id == explicitTid && c.printerName == explicitPrn) {
            return c;
          }
        }
      }
      final savedPrn = getSavedPrinterForTarget(explicitTid);
      if (savedPrn.isNotEmpty) {
        for (final c in choices) {
          if (c.target.id == explicitTid && c.printerName == savedPrn) {
            return c;
          }
        }
      }
      for (final c in choices) {
        if (c.target.id == explicitTid) return c;
      }
    }

    final lastTid = getLastTargetId();
    if (lastTid.isNotEmpty) {
      final savedPrn = getSavedPrinterForTarget(lastTid);
      if (savedPrn.isNotEmpty) {
        for (final c in choices) {
          if (c.target.id == lastTid &&
              c.printerName == savedPrn &&
              (c.hasVerifiedPrinter || !anyHasRealPrinter)) {
            return c;
          }
        }
      }
      for (final c in choices) {
        if (c.target.id == lastTid &&
            (c.hasVerifiedPrinter || !anyHasRealPrinter)) {
          return c;
        }
      }
    }

    return choices.first;
  }

  Future<List<XwrzPrintJobRecord>> fetchJobs() async {
    if (_getAccessToken().isEmpty) return const [];
    final res = await _apiRequest('GET', '/api/xwrz/print/jobs');
    final raw = res['jobs'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((m) => XwrzPrintJobRecord.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<int> submitPrintJob({
    required String targetId,
    required String pdfPath,
    required String fileName,
    required String printerName,
    required XwrzPrintOptions options,
  }) async {
    final file = File(pdfPath);
    if (!await file.exists()) {
      throw Exception('待打印 PDF 临时文件不存在，请重新选择文件');
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      throw Exception('打印文件内容为空');
    }
    if (bytes.length > 58 * 1024 * 1024) {
      throw Exception('文件体积超过 58MB 上限，请拆分后打印');
    }

    final myId = await bind.mainGetMyId();
    final sourceLabel = isIOS ? 'iPhone 手机端' : (isAndroid ? 'Android 手机端' : '星网移动端');

    final res = await _apiRequest(
      'POST',
      '/api/xwrz/print/submit',
      body: {
        'target_id': targetId.replaceAll(' ', '').trim(),
        'source_id': myId,
        'source_name': sourceLabel,
        'file_name': fileName,
        'format': 'pdf',
        'printer_name': printerName.trim(),
        'options': options.toJson(),
        'data': base64Encode(bytes),
      },
      timeout: const Duration(seconds: 90),
    );
    final jobId = (res['job_id'] is int)
        ? (res['job_id'] as int)
        : int.tryParse('${res['job_id'] ?? 0}') ?? 0;
    if (jobId <= 0) {
      throw Exception((res['error'] ?? '提交云打印任务失败').toString());
    }
    await saveLastSelection(targetId, printerName);
    onJobsChanged?.call();
    return jobId;
  }

  /// Converts PDF / Photo / Office document into a standardized A4 PDF and returns page count + page 1 PNG preview.
  Future<XwrzPreparedPrintDoc> prepareDocument(
    String filePath, {
    String? fileName,
    String orientation = 'portrait',
  }) async {
    final effectiveName =
        (fileName != null && fileName.trim().isNotEmpty) ? fileName.trim() : p.basename(filePath);

    if (isIOS) {
      final raw = await _channel.invokeMethod('prepareDocument', {
        'path': filePath,
        'fileName': effectiveName,
        'orientation': orientation,
      });
      if (raw is! Map) {
        throw Exception('无法解析所选打印文档');
      }
      final map = Map<String, dynamic>.from(raw);
      Uint8List? preview;
      final pv = map['previewPng'];
      if (pv is Uint8List) {
        preview = pv;
      }
      return XwrzPreparedPrintDoc(
        originalPath: filePath,
        pdfPath: (map['pdfPath'] ?? filePath).toString(),
        fileName: (map['fileName'] ?? effectiveName).toString(),
        pageCount: (map['pageCount'] is int)
            ? ((map['pageCount'] as int) > 0 ? (map['pageCount'] as int) : 1)
            : 1,
        previewPng: preview,
        sourceKind: (map['sourceKind'] ?? 'pdf').toString(),
      );
    }

    // Fallback for Android / non-iOS:
    final ext = p.extension(filePath).toLowerCase();
    if (ext == '.pdf') {
      final bytes = await File(filePath).readAsBytes();
      final estPages = _estimatePdfPageCount(bytes);
      return XwrzPreparedPrintDoc(
        originalPath: filePath,
        pdfPath: filePath,
        fileName: effectiveName,
        pageCount: estPages,
        previewPng: null,
        sourceKind: 'pdf',
      );
    }

    const imgExts = {'.jpg', '.jpeg', '.png', '.webp', '.bmp'};
    if (imgExts.contains(ext)) {
      final rawBytes = await File(filePath).readAsBytes();
      final decoded = img.decodeImage(rawBytes);
      if (decoded == null) {
        throw Exception('无法解码该图片文件');
      }
      final baked = img.bakeOrientation(decoded);
      final jpgBytes = Uint8List.fromList(img.encodeJpg(baked, quality: 92));
      final pdfBytes = _wrapJpegInSinglePageA4Pdf(
        jpgBytes,
        imgW: baked.width,
        imgH: baked.height,
        landscape: orientation == 'landscape',
      );
      final outPath = p.join(
        Directory.systemTemp.path,
        'xwrz_img_${DateTime.now().millisecondsSinceEpoch}.pdf',
      );
      await File(outPath).writeAsBytes(pdfBytes, flush: true);
      return XwrzPreparedPrintDoc(
        originalPath: filePath,
        pdfPath: outPath,
        fileName: effectiveName,
        pageCount: 1,
        previewPng: rawBytes,
        sourceKind: 'image',
      );
    }

    throw Exception('当前设备仅支持 PDF 与图片直接打印，请先将文档导出为 PDF');
  }

  Future<Uint8List?> renderPagePreview(String pdfPath, int pageNumber) async {
    if (!isIOS) return null;
    try {
      final res = await _channel.invokeMethod('renderPdfPage', {
        'pdfPath': pdfPath,
        'pageIndex': pageNumber,
        'maxWidth': 720.0,
      });
      if (res is Uint8List) return res;
    } catch (_) {}
    return null;
  }

  static int _estimatePdfPageCount(Uint8List pdfBytes) {
    try {
      final latin = latin1.decode(pdfBytes, allowInvalid: true);
      final matches = RegExp(r'/Type\s*/Page\b').allMatches(latin).length;
      return matches > 0 ? matches : 1;
    } catch (_) {
      return 1;
    }
  }

  /// Pure-Dart PDF 1.4 `/DCTDecode` generator wrapping a JPEG onto an A4 page without re-compressing.
  static Uint8List _wrapJpegInSinglePageA4Pdf(
    Uint8List jpeg, {
    required int imgW,
    required int imgH,
    required bool landscape,
  }) {
    final pageW = landscape ? 841.89 : 595.28;
    final pageH = landscape ? 595.28 : 841.89;
    const margin = 24.0;
    final availW = pageW - margin * 2;
    final availH = pageH - margin * 2;
    final scale = (availW / imgW) < (availH / imgH) ? (availW / imgW) : (availH / imgH);
    final dw = (imgW * scale).toStringAsFixed(2);
    final dh = (imgH * scale).toStringAsFixed(2);
    final dx = ((pageW - imgW * scale) / 2.0).toStringAsFixed(2);
    final dy = ((pageH - imgH * scale) / 2.0).toStringAsFixed(2);
    final pw = pageW.toStringAsFixed(2);
    final ph = pageH.toStringAsFixed(2);

    final contentStream = 'q $dw 0 0 $dh $dx $dy cm /Im0 Do Q\n';
    final contentBytes = ascii.encode(contentStream);

    final builder = BytesBuilder(copy: false);
    final offsets = <int>[0];

    void writeAscii(String s) => builder.add(ascii.encode(s));
    void startObj() => offsets.add(builder.length);

    writeAscii('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n');

    startObj(); // 1
    writeAscii('1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n');

    startObj(); // 2
    writeAscii('2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n');

    startObj(); // 3
    writeAscii(
      '3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $pw $ph] '
      '/Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >>\nendobj\n',
    );

    startObj(); // 4
    writeAscii(
      '4 0 obj\n<< /Type /XObject /Subtype /Image /Width $imgW /Height $imgH '
      '/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpeg.length} >>\nstream\n',
    );
    builder.add(jpeg);
    writeAscii('\nendstream\nendobj\n');

    startObj(); // 5
    writeAscii('5 0 obj\n<< /Length ${contentBytes.length} >>\nstream\n');
    builder.add(contentBytes);
    writeAscii('endstream\nendobj\n');

    final xrefPos = builder.length;
    writeAscii('xref\n0 ${offsets.length}\n0000000000 65535 f \n');
    for (var i = 1; i < offsets.length; i++) {
      writeAscii('${offsets[i].toString().padLeft(10, '0')} 00000 n \n');
    }
    writeAscii(
      'trailer\n<< /Size ${offsets.length} /Root 1 0 R >>\nstartxref\n$xrefPos\n%%EOF\n',
    );
    return builder.takeBytes();
  }
}
