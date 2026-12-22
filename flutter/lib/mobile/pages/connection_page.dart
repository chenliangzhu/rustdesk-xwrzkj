import 'dart:async';
import 'dart:ui';

import 'package:auto_size_text_field/auto_size_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/common/widgets/xwrz_print_sheet.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../common/widgets/autocomplete.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../consts.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import 'home_page.dart';
import 'scan_page.dart';

/// Redesigned Apple HIG mobile connection console for XWRZ Remote.
class ConnectionPage extends StatefulWidget implements PageShape {
  ConnectionPage({Key? key, required this.appBarActions}) : super(key: key);

  @override
  final icon = const Icon(Icons.desktop_windows_rounded);

  @override
  final title = translate("Connection");

  @override
  final List<Widget> appBarActions;

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage> {
  final _idController = IDTextEditingController();
  final RxBool _idEmpty = true.obs;
  final RxBool _isFocused = false.obs;

  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  final AllPeersLoader _allPeersLoader = AllPeersLoader();
  StreamSubscription? _uniLinksSubscription;
  Iterable<Peer> _autocompleteOpts = [];

  _ConnectionPageState() {
    if (!isWeb) _uniLinksSubscription = listenUniLinks();
    _idController.addListener(() {
      _idEmpty.value = _idController.text.isEmpty;
    });
    Get.put<IDTextEditingController>(_idController);
  }

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(onFocusChanged);
    if (_idController.text.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final lastRemoteId = await bind.mainGetLastRemoteId();
        if (lastRemoteId != _idController.id) {
          setState(() {
            _idController.id = lastRemoteId;
          });
        }
      });
    }
    Get.put<TextEditingController>(_idEditingController);
  }

  void onConnect({bool isFileTransfer = false}) {
    final id = _idController.id.trim();
    if (id.isEmpty) {
      _idFocusNode.requestFocus();
      showToast('请输入目标 Windows 电脑的 9 位设备 ID');
      return;
    }
    FocusScope.of(context).unfocus();
    connect(context, id, isFileTransfer: isFileTransfer);
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) return;
    setState(() {
      _idController.id = raw.replaceAll(' ', '');
    });
  }

  void onFocusChanged() {
    _isFocused.value = _idFocusNode.hasFocus;
    _idEmpty.value = _idEditingController.text.isEmpty;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      final textLength = _idEditingController.value.text.length;
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  @override
  Widget build(BuildContext context) {
    Provider.of<FfiModel>(context);
    final t = XwrzTokens.of(context);

    return CustomScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Center(
              child: ConstrainedBox(
                constraints: kMobilePageConstraints,
                child: Column(
                  children: [
                    const XwrzAccountSyncCard(),
                    const SizedBox(height: 12),
                    _buildHeroConsoleCard(context, t),
                  ],
                ),
              ),
            ),
          ),
        ),
        SliverFillRemaining(
          hasScrollBody: true,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 92),
            child: Center(
              child: ConstrainedBox(
                constraints: kMobilePageConstraints,
                child: Container(
                  decoration: t.cardDecoration(radius: 20),
                  clipBehavior: Clip.antiAlias,
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
                  child: PeerTabPage(),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildHeroConsoleCard(BuildContext context, XwrzTokens t) {
    return Container(
      decoration: t.cardDecoration(radius: 20),
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isWebDesktop)
            getConnectionPageTitle(context, true).marginOnly(bottom: 10),
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: t.accentSoftBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.laptop_windows_rounded,
                  size: 19,
                  color: t.accentText,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '远程控制 Windows 电脑',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: t.textPrimary,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '阿里云智能加速（直连优先 + 专线中转兜底）',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: t.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Obx(
            () => AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(
                color: t.surfaceSubtle,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: _isFocused.value ? t.accentPrimary : t.borderHairline,
                  width: _isFocused.value ? 1.6 : 1.0,
                ),
              ),
              child: Row(
                children: [
                  Expanded(child: _buildAutocompleteInput(t)),
                  if (_idEmpty.value)
                    Semantics(
                      button: true,
                      label: '粘贴设备 ID',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: _pasteFromClipboard,
                        child: Container(
                          constraints: const BoxConstraints(
                              minWidth: 44, minHeight: 44),
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text(
                            '粘贴',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: t.accentText,
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    SizedBox(
                      width: 44,
                      height: 44,
                      child: IconButton(
                        tooltip: translate('Clear'),
                        onPressed: () {
                          setState(() {
                            _idController.clear();
                          });
                        },
                        icon: Icon(
                          Icons.cancel_rounded,
                          size: 20,
                          color: t.textSecondary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            height: 50,
            child: ElevatedButton.icon(
              onPressed: () => onConnect(),
              icon: const Icon(Icons.desktop_windows_rounded,
                  size: 20, color: Colors.white),
              label: const Text(
                '连接远程桌面',
                style: TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                  letterSpacing: 0.2,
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
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed: () => onConnect(isFileTransfer: true),
                    icon: Icon(Icons.folder_copy_outlined,
                        size: 16, color: t.textPrimary),
                    label: Text(
                      '传文件',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: t.textPrimary,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      side: BorderSide(color: t.borderHairline, width: 1),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
              ),
              if (!isWeb) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 44,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        final typedId = _idController.id.replaceAll(' ', '').trim();
                        FocusScope.of(context).unfocus();
                        pickAndShowXwrzPrintSheet(
                          context,
                          preselectedTargetId: typedId.isNotEmpty ? typedId : null,
                        );
                      },
                      icon: Icon(Icons.print_outlined,
                          size: 16, color: t.textPrimary),
                      label: Text(
                        '云打印',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: t.textPrimary,
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        side: BorderSide(color: t.borderHairline, width: 1),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SizedBox(
                    height: 44,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(builder: (_) => ScanPage()),
                        );
                      },
                      icon: Icon(Icons.qr_code_scanner_rounded,
                          size: 16, color: t.textPrimary),
                      label: Text(
                        '扫一扫',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: t.textPrimary,
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        side: BorderSide(color: t.borderHairline, width: 1),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAutocompleteInput(XwrzTokens t) {
    return RawAutocomplete<Peer>(
      optionsBuilder: (TextEditingValue textEditingValue) {
        if (textEditingValue.text == '') {
          _autocompleteOpts = const Iterable<Peer>.empty();
        } else if (_allPeersLoader.peers.isEmpty &&
            !_allPeersLoader.isPeersLoaded) {
          Peer emptyPeer = Peer(
            id: '',
            username: '',
            hostname: '',
            alias: '',
            platform: '',
            tags: [],
            hash: '',
            password: '',
            forceAlwaysRelay: false,
            rdpPort: '',
            rdpUsername: '',
            loginName: '',
            device_group_name: '',
            note: '',
          );
          _autocompleteOpts = [emptyPeer];
        } else {
          String textWithoutSpaces = textEditingValue.text.replaceAll(" ", "");
          if (int.tryParse(textWithoutSpaces) != null) {
            textEditingValue = TextEditingValue(
              text: textWithoutSpaces,
              selection: textEditingValue.selection,
            );
          }
          String textToFind = textEditingValue.text.toLowerCase();
          _autocompleteOpts = _allPeersLoader.peers
              .where((peer) =>
                  peer.id.toLowerCase().contains(textToFind) ||
                  peer.username.toLowerCase().contains(textToFind) ||
                  peer.hostname.toLowerCase().contains(textToFind) ||
                  peer.alias.toLowerCase().contains(textToFind))
              .toList();
          _allPeersLoader.queryOnlines(_autocompleteOpts);
        }
        return _autocompleteOpts;
      },
      focusNode: _idFocusNode,
      textEditingController: _idEditingController,
      fieldViewBuilder: (
        BuildContext context,
        TextEditingController fieldTextEditingController,
        FocusNode fieldFocusNode,
        VoidCallback onFieldSubmitted,
      ) {
        updateTextAndPreserveSelection(
            fieldTextEditingController, _idController.text);
        return AutoSizeTextField(
          controller: fieldTextEditingController,
          focusNode: fieldFocusNode,
          minFontSize: 17,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.visiblePassword,
          onChanged: (String text) {
            _idController.id = text;
          },
          style: TextStyle(
            fontFamily: 'WorkSans',
            fontWeight: FontWeight.w700,
            fontSize: 25,
            letterSpacing: 0.6,
            color: t.textPrimary,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
          decoration: InputDecoration(
            labelText: '目标电脑 ID',
            hintText: '如 123 456 789',
            border: InputBorder.none,
            isDense: false,
            hintStyle: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w500,
              color: t.textTertiary,
            ),
            labelStyle: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 13.5,
              color: t.textSecondary,
            ),
          ),
          inputFormatters: [IDTextInputFormatter()],
          onSubmitted: (_) => onConnect(),
        );
      },
      onSelected: (option) {
        setState(() {
          _idController.id = option.id;
          FocusScope.of(context).unfocus();
        });
      },
      optionsViewBuilder: (
        BuildContext context,
        AutocompleteOnSelected<Peer> onSelected,
        Iterable<Peer> options,
      ) {
        options = _autocompleteOpts;
        double maxHeight = (options.length * 52.0).clamp(0.0, 208.0);
        return Align(
          alignment: Alignment.topLeft,
          child: Container(
            margin: const EdgeInsets.only(top: 6),
            decoration: t.cardDecoration(radius: 14),
            clipBehavior: Clip.antiAlias,
            child: Material(
              color: t.surfaceCard,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: maxHeight,
                  maxWidth: 330,
                ),
                child: _allPeersLoader.peers.isEmpty &&
                        !_allPeersLoader.isPeersLoaded
                    ? const SizedBox(
                        height: 72,
                        child: Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        children: options
                            .map((peer) => AutocompletePeerTile(
                                onSelect: () => onSelected(peer), peer: peer))
                            .toList(),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  void dispose() {
    _uniLinksSubscription?.cancel();
    _idController.dispose();
    _idFocusNode.removeListener(onFocusChanged);
    _allPeersLoader.clear();
    _idFocusNode.dispose();
    _idEditingController.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    super.dispose();
  }
}
