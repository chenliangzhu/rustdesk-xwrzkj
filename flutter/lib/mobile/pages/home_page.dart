import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/widgets/xwrz_print_sheet.dart';
import 'package:flutter_hbb/common/xwrz_design.dart';
import 'package:flutter_hbb/common/xwrz_mobile_print.dart';
import 'package:flutter_hbb/mobile/pages/cloud_print_page.dart';
import 'package:flutter_hbb/mobile/pages/server_page.dart';
import 'package:flutter_hbb/mobile/pages/settings_page.dart';
import 'package:flutter_hbb/web/settings_page.dart';
import 'package:get/get.dart';
import '../../common.dart';
import '../../common/widgets/chat_page.dart';
import '../../models/platform_model.dart';
import '../../models/state_model.dart';
import 'connection_page.dart';

abstract class PageShape extends Widget {
  final String title = "";
  final Widget icon = const Icon(null);
  final List<Widget> appBarActions = [];
}

class HomePage extends StatefulWidget {
  static final homeKey = GlobalKey<HomePageState>();

  HomePage() : super(key: homeKey);

  @override
  HomePageState createState() => HomePageState();
}

class HomePageState extends State<HomePage> {
  var _selectedIndex = 0;
  int get selectedIndex => _selectedIndex;
  final List<PageShape> _pages = [];
  int _chatPageTabIndex = -1;
  int _printPageTabIndex = -1;
  bool _openingSharedPrintSheet = false;
  bool get isChatPageCurrentTab =>
      isAndroid ? _selectedIndex == _chatPageTabIndex : false;

  void refreshPages() {
    setState(() {
      initPages();
    });
  }

  @override
  void initState() {
    super.initState();
    initPages();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      XwrzMobilePrintService.instance.registerSharedFileHandler(
        _handleIncomingSharedPrintFile,
        switchToPrintTab: () {
          if (mounted &&
              _printPageTabIndex >= 0 &&
              _printPageTabIndex < _pages.length) {
            setState(() {
              _selectedIndex = _printPageTabIndex;
            });
          }
        },
      );
    });
  }

  @override
  void dispose() {
    XwrzMobilePrintService.instance
        .unregisterSharedFileHandler(_handleIncomingSharedPrintFile);
    super.dispose();
  }

  void _handleIncomingSharedPrintFile(String filePath, String fileName) {
    if (!mounted || _openingSharedPrintSheet) return;
    _openingSharedPrintSheet = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        await showXwrzPrintSheet(
          context,
          filePath: filePath,
          fileName: fileName,
        );
      } finally {
        _openingSharedPrintSheet = false;
      }
    });
  }

  void initPages() {
    _pages.clear();
    _printPageTabIndex = -1;
    if (!bind.isIncomingOnly()) {
      _pages.add(ConnectionPage(
        appBarActions: const [],
      ));
      if (!isWeb) {
        _printPageTabIndex = _pages.length;
        _pages.add(CloudPrintPage());
      }
    }
    if (isAndroid && !bind.isOutgoingOnly()) {
      _chatPageTabIndex = _pages.length;
      _pages.addAll([ChatPage(type: ChatPageType.mobileMain), ServerPage()]);
    }
    _pages.add(SettingsPage());
  }

  IconData _tabIconFor(int index, PageShape page, bool selected) {
    if (page is ConnectionPage) {
      return selected
          ? Icons.desktop_windows_rounded
          : Icons.desktop_windows_outlined;
    }
    if (page is CloudPrintPage) {
      return selected ? Icons.print_rounded : Icons.print_outlined;
    }
    if (page is SettingsPage) {
      return selected ? Icons.settings_rounded : Icons.settings_outlined;
    }
    if (page is ServerPage) {
      return selected
          ? Icons.screen_share_rounded
          : Icons.outlined_flag_rounded;
    }
    return selected ? Icons.chat_bubble_rounded : Icons.chat_bubble_outline;
  }

  String _tabLabelFor(PageShape page) {
    if (page is ConnectionPage) return '远控';
    if (page is CloudPrintPage) return '云打印';
    if (page is SettingsPage) return '设置';
    return page.title;
  }

  @override
  Widget build(BuildContext context) {
    final t = XwrzTokens.of(context);
    final currentActions = _pages.elementAt(_selectedIndex).appBarActions;

    return WillPopScope(
      onWillPop: () async {
        if (_selectedIndex != 0) {
          setState(() {
            _selectedIndex = 0;
          });
          return false;
        }
        return true;
      },
      child: Scaffold(
        backgroundColor: t.bgCanvas,
        extendBody: true,
        appBar: PreferredSize(
          preferredSize: const Size.fromHeight(58),
          child: XwrzGlassSurface(
            topBorderOnly: false,
            child: SafeArea(
              bottom: false,
              child: Container(
                height: 58,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Expanded(child: appTitle(t)),
                    const XwrzRelayStatusPill(compact: true),
                    if (currentActions.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      ...currentActions,
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        body: _pages.elementAt(_selectedIndex),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 10),
            child: XwrzGlassSurface(
              key: navigationBarKey,
              borderRadius: BorderRadius.circular(28),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: List.generate(_pages.length, (index) {
                  final page = _pages[index];
                  final selected = _selectedIndex == index;
                  final label = _tabLabelFor(page);
                  final fg = selected ? t.accentText : t.textSecondary;

                  return Expanded(
                    child: Semantics(
                      selected: selected,
                      button: true,
                      label: label,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() {
                          if (_selectedIndex != index) {
                            _selectedIndex = index;
                            if (isChatPageCurrentTab) {
                              gFFI.chatModel.hideChatIconOverlay();
                              gFFI.chatModel.hideChatWindowOverlay();
                              gFFI.chatModel.mobileClearClientUnread(
                                  gFFI.chatModel.currentKey.connId);
                            }
                          }
                        }),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 180),
                          curve: Curves.easeOutCubic,
                          constraints: const BoxConstraints(minHeight: 46),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          decoration: BoxDecoration(
                            color: selected
                                ? t.accentSoftBg.withOpacity(t.isDark ? 0.85 : 0.9)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(22),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                _tabIconFor(index, page, selected),
                                size: 21,
                                color: fg,
                              ),
                              const SizedBox(width: 7),
                              Flexible(
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: fg,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget appTitle(XwrzTokens t) {
    final currentUser = gFFI.chatModel.currentUser;
    final currentKey = gFFI.chatModel.currentKey;
    if (isChatPageCurrentTab &&
        currentUser != null &&
        currentKey.peerId.isNotEmpty) {
      final connected =
          gFFI.serverModel.clients.any((e) => e.id == currentKey.connId);
      return Row(
        children: [
          Icon(
            currentKey.isOut
                ? Icons.call_made_rounded
                : Icons.call_received_rounded,
            size: 18,
            color: t.textPrimary,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              "${currentUser.firstName}  ${currentUser.id}",
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: t.textPrimary,
              ),
            ),
          ),
          if (connected)
            Container(
              width: 9,
              height: 9,
              margin: const EdgeInsets.only(left: 6),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.signalReadyFg,
              ),
            ),
        ],
      );
    }
    return const XwrzBrandMark(size: 32, showSubtitle: true);
  }
}

class WebHomePage extends StatelessWidget {
  final connectionPage =
      ConnectionPage(appBarActions: <Widget>[const WebSettingsPage()]);

  @override
  Widget build(BuildContext context) {
    stateGlobal.isInMainPage = true;
    handleUnilink(context);
    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        title: Text("${bind.mainGetAppNameSync()} (Preview)"),
        actions: connectionPage.appBarActions,
      ),
      body: connectionPage,
    );
  }

  handleUnilink(BuildContext context) {
    if (webInitialLink.isEmpty) {
      return;
    }
    final link = webInitialLink;
    webInitialLink = '';
    final splitter = ["/#/", "/#", "#/", "#"];
    var fakelink = '';
    for (var s in splitter) {
      if (link.contains(s)) {
        var list = link.split(s);
        if (list.length < 2 || list[1].isEmpty) {
          return;
        }
        list.removeAt(0);
        fakelink = "rustdesk://${list.join(s)}";
        break;
      }
    }
    if (fakelink.isEmpty) {
      return;
    }
    final uri = Uri.tryParse(fakelink);
    if (uri == null) {
      return;
    }
    final args = urlLinkToCmdArgs(uri);
    if (args == null || args.isEmpty) {
      return;
    }
    bool isFileTransfer = false;
    bool isViewCamera = false;
    bool isTerminal = false;
    String? id;
    String? password;
    var loginMethod = '';
    for (int i = 0; i < args.length; i++) {
      switch (args[i]) {
        case '--connect':
        case '--play':
          id = args[i + 1];
          i++;
          break;
        case '--file-transfer':
          isFileTransfer = true;
          id = args[i + 1];
          i++;
          break;
        case '--view-camera':
          isViewCamera = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal':
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--terminal-admin':
          setEnvTerminalAdmin();
          isTerminal = true;
          id = args[i + 1];
          i++;
          break;
        case '--password':
          password = args[i + 1];
          i++;
          break;
        case '--request-approval':
          loginMethod = 'request-approval';
          break;
        default:
          break;
      }
    }
    if (id != null) {
      connect(context, id,
          isFileTransfer: isFileTransfer,
          isViewCamera: isViewCamera,
          isTerminal: isTerminal,
          loginMethod: loginMethod,
          password: password);
    }
  }
}
