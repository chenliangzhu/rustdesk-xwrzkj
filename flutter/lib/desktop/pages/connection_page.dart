// main window right pane (Redesigned Apple HIG Desktop Console for XWRZ Remote)

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../common/formatter/id_formatter.dart';
import '../../common/widgets/autocomplete.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../desktop/widgets/material_mod_popup_menu.dart' as mod_menu;
import '../../models/platform_model.dart';

class OnlineStatusWidget extends StatefulWidget {
  const OnlineStatusWidget({Key? key, this.onSvcStatusChanged})
      : super(key: key);

  final VoidCallback? onSvcStatusChanged;

  @override
  State<OnlineStatusWidget> createState() => _OnlineStatusWidgetState();
}

class _OnlineStatusWidgetState extends State<OnlineStatusWidget> {
  final _svcStopped = Get.find<RxBool>(tag: 'stop-service');
  Timer? _updateTimer;

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(const Duration(seconds: 2), () async {
      await updateStatus();
    });
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    widget.onSvcStatusChanged?.call();
    return Obx(() {
      if (!_svcStopped.value) {
        return const Padding(
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: XwrzRelayStatusPill(),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            const XwrzRelayStatusPill(compact: true),
            const SizedBox(width: 8),
            InkWell(
              onTap: () async => await start_service(true),
              child: Text(
                translate("Start service"),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: t.accentText,
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  Future<void> updateStatus() async {
    try {
      final status =
          jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
      final statusNum = status['status_num'] as int;
      if (statusNum == 0) {
        stateGlobal.svcStatus.value = SvcStatus.connecting;
      } else if (statusNum == -1) {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      } else if (statusNum == 1) {
        stateGlobal.svcStatus.value = SvcStatus.ready;
      } else {
        stateGlobal.svcStatus.value = SvcStatus.notReady;
      }
      stateGlobal.videoConnCount.value =
          (status['video_conn_count'] as int?) ?? 0;
    } catch (_) {}
  }
}

/// Outbound connection console + saved workstation workspace.
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({Key? key}) : super(key: key);

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage>
    with SingleTickerProviderStateMixin, WindowListener {
  final _idController = IDTextEditingController();
  final RxBool _idInputFocused = false.obs;
  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  bool isWindowMinimized = false;
  final AllPeersLoader _allPeersLoader = AllPeersLoader();
  Iterable<Peer> _autocompleteOpts = [];
  final _menuOpen = false.obs;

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
    Get.put<IDTextEditingController>(_idController);
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    _idController.dispose();
    windowManager.removeListener(this);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(onFocusChanged);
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

  @override
  void onWindowEvent(String eventName) {
    super.onWindowEvent(eventName);
    if (eventName == 'minimize') {
      isWindowMinimized = true;
    } else if (eventName == 'maximize' || eventName == 'restore') {
      if (isWindowMinimized && isWindows) {
        Get.forceAppUpdate();
      }
      isWindowMinimized = false;
    }
  }

  @override
  void onWindowEnterFullScreen() {
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  void onFocusChanged() {
    _idInputFocused.value = _idFocusNode.hasFocus;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }
      final textLength = _idEditingController.value.text.length;
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  void onConnect({
    bool isFileTransfer = false,
    bool isViewCamera = false,
    bool isTerminal = false,
    bool isTcpTunneling = false,
  }) {
    final id = _idController.id.trim();
    if (id.isEmpty) {
      _idFocusNode.requestFocus();
      showToast('请输入对方设备的 9 位 ID');
      return;
    }
    connect(
      context,
      id,
      isFileTransfer: isFileTransfer,
      isViewCamera: isViewCamera,
      isTerminal: isTerminal,
      isTcpTunneling: isTcpTunneling,
    );
  }

  MenuEntrySubMenu<String> _requestApprovalMenu(BuildContext context) {
    MenuEntryButton<String> action(
      String title, {
      bool isFileTransfer = false,
      bool isViewCamera = false,
      bool isTerminal = false,
      bool isTcpTunneling = false,
    }) =>
        MenuEntryButton<String>(
          childBuilder: (style) => Text(translate(title), style: style),
          proc: () => connect(
            context,
            _idController.id,
            loginMethod: 'request-approval',
            isFileTransfer: isFileTransfer,
            isViewCamera: isViewCamera,
            isTerminal: isTerminal,
            isTcpTunneling: isTcpTunneling,
          ),
          padding: EdgeInsets.symmetric(horizontal: kDesktopMenuPadding.left),
          dismissOnClicked: true,
        );

    return MenuEntrySubMenu<String>(
      text: translate('Request approval'),
      dismissParentOnCanceled: true,
      padding: EdgeInsets.symmetric(horizontal: kDesktopMenuPadding.left),
      arrowScale: MenuConfig.iconScale,
      entries: [
        action('Connect'),
        action('Transfer file', isFileTransfer: true),
        if (!isViewCameraMenuHidden()) action('View camera', isViewCamera: true),
        if (!isTerminalMenuHidden())
          action('${translate('Terminal')} (beta)', isTerminal: true),
        if (isDesktop && !isTcpTunnelingMenuHidden())
          action('TCP tunneling', isTcpTunneling: true),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeroConnectConsole(context, t),
          const SizedBox(height: 16),
          Expanded(
            child: Container(
              decoration: t.cardDecoration(radius: 18),
              clipBehavior: Clip.antiAlias,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              child: PeerTabPage(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeroConnectConsole(BuildContext context, XwrzTokens t) {
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
      decoration: t.cardDecoration(radius: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: t.accentSoftBg,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(Icons.cast_connected_rounded,
                    size: 18, color: t.accentText),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '远程控制其他设备',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: t.textPrimary,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '输入目标 9 位设备 ID，通过 xwrzkj.site 200M 中转服务器直连',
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
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Obx(
                  () => AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    height: 46,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: t.surfaceSubtle,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: _idInputFocused.value
                            ? t.accentPrimary
                            : t.borderHairline,
                        width: _idInputFocused.value ? 1.6 : 1.0,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: _buildAutocompleteField(context, t),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                height: 46,
                child: ElevatedButton.icon(
                  onPressed: () => onConnect(),
                  icon: const Icon(Icons.play_arrow_rounded,
                      size: 19, color: Colors.white),
                  label: const Text(
                    '立即连接',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: t.accentPrimary,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 46,
                child: OutlinedButton.icon(
                  onPressed: () => onConnect(isFileTransfer: true),
                  icon: Icon(Icons.folder_copy_outlined,
                      size: 16, color: t.textPrimary),
                  label: Text(
                    '传文件',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: t.textPrimary,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: t.surfaceCard,
                    side: BorderSide(color: t.borderHairline, width: 1),
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _buildMoreActionsButton(context, t),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAutocompleteField(BuildContext context, XwrzTokens t) {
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
        return Obx(
          () => TextField(
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            focusNode: fieldFocusNode,
            style: TextStyle(
              fontFamily: 'WorkSans',
              fontSize: 20,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.5,
              color: t.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
            maxLines: 1,
            cursorColor: t.accentPrimary,
            decoration: InputDecoration(
              filled: false,
              border: InputBorder.none,
              focusedBorder: InputBorder.none,
              enabledBorder: InputBorder.none,
              isDense: true,
              counterText: '',
              hintText: _idInputFocused.value ? null : '输入远程设备 ID（如 123 456 789）',
              hintStyle: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: t.textTertiary,
              ),
              contentPadding: const EdgeInsets.symmetric(vertical: 8),
            ),
            controller: fieldTextEditingController,
            inputFormatters: [IDTextInputFormatter()],
            onChanged: (v) {
              _idController.id = v;
            },
            onSubmitted: (_) => onConnect(),
          ).workaroundFreezeLinuxMint(),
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
        double maxHeight = (options.length * 50.0).clamp(0.0, 200.0);
        return Align(
          alignment: Alignment.topLeft,
          child: Container(
            margin: const EdgeInsets.only(top: 6),
            decoration: t.cardDecoration(radius: 12),
            clipBehavior: Clip.antiAlias,
            child: Material(
              color: t.surfaceCard,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: maxHeight,
                  maxWidth: 340,
                ),
                child: _allPeersLoader.peers.isEmpty &&
                        !_allPeersLoader.isPeersLoaded
                    ? const SizedBox(
                        height: 76,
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

  Widget _buildMoreActionsButton(BuildContext context, XwrzTokens t) {
    var offset = Offset.zero;
    return Tooltip(
      message: '更多连接模式',
      child: Obx(
        () => InkWell(
          borderRadius: BorderRadius.circular(12),
          onTapDown: (e) {
            offset = e.globalPosition;
          },
          onTap: () async {
            _menuOpen.value = true;
            final x = offset.dx;
            final y = offset.dy;
            await mod_menu
                .showMenu(
                  context: context,
                  position: RelativeRect.fromLTRB(x, y, x, y),
                  items: [
                    ('Transfer file', () => onConnect(isFileTransfer: true)),
                    if (!isViewCameraMenuHidden())
                      ('View camera', () => onConnect(isViewCamera: true)),
                    if (!isTerminalMenuHidden())
                      (
                        '${translate('Terminal')} (beta)',
                        () => onConnect(isTerminal: true)
                      ),
                    if (isDesktop && !isTcpTunnelingMenuHidden())
                      ('TCP tunneling', () => onConnect(isTcpTunneling: true)),
                  ]
                      .map<MenuEntryBase<String>>(
                        (e) => MenuEntryButton<String>(
                          childBuilder: (TextStyle? style) => Text(
                            translate(e.$1),
                            style: style,
                          ),
                          proc: () => e.$2(),
                          padding: EdgeInsets.symmetric(
                              horizontal: kDesktopMenuPadding.left),
                          dismissOnClicked: true,
                        ),
                      )
                      .followedBy([
                        MenuEntryDivider<String>(),
                        _requestApprovalMenu(context),
                      ])
                      .map(
                        (e) => e.build(
                          context,
                          const MenuConfig(
                            commonColor: CustomPopupMenuTheme.commonColor,
                            height: CustomPopupMenuTheme.height,
                            dividerHeight: CustomPopupMenuTheme.dividerHeight,
                          ),
                        ),
                      )
                      .expand((i) => i)
                      .toList(),
                  elevation: 8,
                )
                .then((_) {
              _menuOpen.value = false;
            });
          },
          child: Container(
            height: 46,
            width: 38,
            decoration: BoxDecoration(
              color: t.surfaceCard,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: t.borderHairline, width: 1),
            ),
            child: Center(
              child: Transform.rotate(
                angle: _menuOpen.value ? pi : 0,
                child: Icon(IconFont.more, size: 15, color: t.textSecondary),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
