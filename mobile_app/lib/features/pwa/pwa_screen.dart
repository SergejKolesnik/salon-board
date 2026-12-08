import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/api/api_client.dart';
import '../../core/sync/sync_service.dart';
import '../calendar/calendar_screen.dart';
import '../diagnostics/sync_diagnostics_screen.dart';
import '../updates/mobile_update_service.dart';
import 'pwa_bridge.dart';

/// Hosts the local calendar and updater; the PWA is an optional online screen.
class PwaScreen extends StatefulWidget {
  const PwaScreen({
    required this.apiClient,
    required this.syncService,
    this.webOnly = false,
    super.key,
  });

  final ApiClient apiClient;
  final SyncService syncService;
  final bool webOnly;

  @override
  State<PwaScreen> createState() => _PwaScreenState();
}

class _PwaScreenState extends State<PwaScreen> with WidgetsBindingObserver {
  late final WebViewCookieManager _cookies = WebViewCookieManager();
  final MobileUpdateService _updates = MobileUpdateService();
  static const MethodChannel _updateChannel = MethodChannel(
    'salon_board/updates',
  );
  WebViewController? _controller;
  String? _error;
  bool _loading = true;
  bool _refreshingSession = false;
  bool _checkingUpdate = false;
  bool _updatePromptOpen = false;
  bool _waitingForInstallPermission = false;
  int? _deferredUpdateBuild;
  int _lastRenderedSyncRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.webOnly) {
      widget.syncService.status.addListener(_onSyncStatusChanged);
      unawaited(_open());
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_checkForUpdate());
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (widget.webOnly) {
      widget.syncService.status.removeListener(_onSyncStatusChanged);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!widget.webOnly && state == AppLifecycleState.resumed) {
      unawaited(_onAppResumed());
    }
  }

  Future<void> _onAppResumed() async {
    if (_waitingForInstallPermission) {
      _waitingForInstallPermission = false;
      final allowed =
          await _updateChannel.invokeMethod<bool>('canInstallPackages') ??
              false;
      if (!allowed) {
        _showUpdateMessage(
          'Дозвіл на встановлення APK не надано. Оновлення можна повторити з меню.',
        );
        return;
      }
    }
    await _checkForUpdate();
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate || !mounted) return;
    _checkingUpdate = true;
    try {
      final update = await _updates.checkForUpdate();
      if (!mounted) return;
      if (update == null || _deferredUpdateBuild == update.buildNumber) return;
      if (_updatePromptOpen) return;
      _updatePromptOpen = true;
      final shouldInstall = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('Доступне оновлення'),
              content: Text(
                'Версія ${update.versionName} готова до встановлення.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Пізніше'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Оновити'),
                ),
              ],
            ),
          ) ??
          false;
      _updatePromptOpen = false;
      if (shouldInstall && mounted) await _downloadAndInstall(update);
      if (!shouldInstall) _deferredUpdateBuild = update.buildNumber;
    } catch (_) {
      // Update checks must never block calendar use when the network is unavailable.
    } finally {
      _updatePromptOpen = false;
      _checkingUpdate = false;
    }
  }

  Future<void> _downloadAndInstall(MobileUpdate update) async {
    if (!mounted) return;
    final canInstall =
        await _updateChannel.invokeMethod<bool>('canInstallPackages') ?? false;
    if (!canInstall) {
      final openSettings = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: const Text('Дозвіл Android'),
              content: const Text(
                'Дозвольте Body Balance CRM встановлювати оновлення в системних налаштуваннях.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Пізніше'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Налаштування'),
                ),
              ],
            ),
          ) ??
          false;
      if (openSettings) {
        _waitingForInstallPermission = true;
        await _updateChannel.invokeMethod<void>(
          'openInstallPermissionSettings',
        );
      }
      return;
    }
    var progressDialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 20),
            Expanded(child: Text('Завантажую оновлення…')),
          ],
        ),
      ),
    );
    try {
      final apkPath = await _updates.download(update);
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      progressDialogOpen = false;
      final result = await OpenFilex.open(
        apkPath,
        type: 'application/vnd.android.package-archive',
      );
      if (result.type != ResultType.done && mounted) {
        _showUpdateMessage(
          'Android не відкрив встановлювач. Спробуйте ще раз з меню «Оновити APK».',
        );
      }
    } catch (_) {
      if (mounted) {
        if (progressDialogOpen)
          Navigator.of(context, rootNavigator: true).maybePop();
        _showUpdateMessage(
          'Не вдалося завантажити оновлення. Ваші записи не змінено.',
        );
      }
    }
  }

  void _showUpdateMessage(String message) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  void _onSyncStatusChanged() {
    final revision = widget.syncService.status.value.syncRevision;
    if (revision == 0 || revision == _lastRenderedSyncRevision) return;
    _lastRenderedSyncRevision = revision;
    unawaited(_controller?.runJavaScript('window.salonNativeRefresh?.()'));
    unawaited(_controller?.runJavaScript('window.salonNativeSyncStatus?.()'));
  }

  Future<void> _handleNativeMessage(JavaScriptMessage message) async {
    final request = jsonDecode(message.message) as Map<String, dynamic>;
    final id = request['id'];
    Map<String, Object?> reply;
    try {
      final action = request['action'] as String;
      if (action == 'showDiagnostics') {
        if (mounted) {
          unawaited(
            Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) =>
                    SyncDiagnosticsScreen(syncService: widget.syncService),
              ),
            ),
          );
        }
        reply = {
          'id': id,
          'result': {'ok': true},
        };
      } else {
        final result = await PwaBridge(widget.syncService).handle(
          action,
          Map<String, dynamic>.from(request['data'] as Map? ?? {}),
        );
        reply = {'id': id, 'result': result};
      }
    } catch (error) {
      reply = {
        'id': id,
        'error': error.toString().replaceFirst('Bad state: ', ''),
      };
    }
    await _controller?.runJavaScript(
      'window.salonNativeResolve?.(${jsonEncode(reply)})',
    );
  }

  Future<void> _setWebSession() async {
    final cookie = await widget.apiClient.sessionCookie();
    final token = cookie?.split(';').first.replaceFirst('token=', '');
    if (token == null || token.isEmpty) {
      throw StateError('Мобільну сесію не знайдено.');
    }
    await _cookies.setCookie(
      WebViewCookie(
        name: 'token',
        value: token,
        domain: Uri.parse(ApiClient.baseUrl).host,
        path: '/',
      ),
    );
  }

  Future<void> _open() async {
    try {
      await _setWebSession();
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFF121214))
        ..addJavaScriptChannel(
          'SalonNative',
          onMessageReceived: (message) {
            unawaited(_handleNativeMessage(message));
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: (request) {
              if (Uri.tryParse(request.url)?.path == '/login') {
                unawaited(_refreshSession());
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
            onPageFinished: (_) {
              if (mounted) setState(() => _loading = false);
            },
            onWebResourceError: (error) {
              if (error.isForMainFrame == true && mounted) {
                setState(() {
                  _loading = false;
                  _error =
                      'Не вдалося відкрити календар. Перевірте зв’язок і повторіть.';
                });
              }
            },
          ),
        );
      if (!mounted) return;
      setState(() {
        _controller = controller;
        _error = null;
      });
      await controller.loadRequest(Uri.parse('${ApiClient.baseUrl}/master'));
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error =
              'Не вдалося відкрити календар. Перевірте зв’язок і повторіть.';
        });
      }
    }
  }

  Future<void> _refreshSession() async {
    if (_refreshingSession) return;
    _refreshingSession = true;
    try {
      await widget.apiClient.openMobileSession();
      await _setWebSession();
      await _controller?.loadRequest(Uri.parse('${ApiClient.baseUrl}/master'));
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Сесію не вдалося поновити. Повторіть спробу.');
      }
    } finally {
      _refreshingSession = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.webOnly) {
      return CalendarScreen(
        syncService: widget.syncService,
        onOpenWeb: () => Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => PwaScreen(
              apiClient: widget.apiClient,
              syncService: widget.syncService,
              webOnly: true,
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Вебверсія')),
      body: SafeArea(
        child: Stack(
          children: [
            if (_controller != null) WebViewWidget(controller: _controller!),
            if (_loading) const Center(child: CircularProgressIndicator()),
            if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error!, textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      FilledButton(
                        onPressed: () {
                          setState(() {
                            _error = null;
                            _loading = true;
                          });
                          unawaited(
                            _controller == null ? _open() : _refreshSession(),
                          );
                        },
                        child: const Text('Повторити'),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
