import 'package:tpc_invoice/core/widgets/app_spacing.dart';
import 'package:tpc_invoice/core/widgets/loading.dart';
import 'dart:async';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:intl/intl.dart';
import 'package:tpc_invoice/core/network/push_device.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/core/pwa/pwa_runtime.dart';
import 'package:tpc_invoice/core/theme/app_theme.dart';
import 'package:tpc_invoice/core/utils/business_time.dart';

part 'notification_views.dart';

class NotificationCenter extends StatefulWidget {
  const NotificationCenter(
      {super.key,
      required this.api,
      required this.companyId,
      required this.employee,
      required this.onTask,
      this.timeZone = 'Asia/Dubai'});
  final SaasApi api;
  final String companyId;
  final bool employee;
  final String timeZone;
  final ValueChanged<String> onTask;
  @override
  NotificationCenterState createState() => NotificationCenterState();
}

class NotificationCenterState extends State<NotificationCenter>
    with WidgetsBindingObserver {
  final _changes = ValueNotifier<int>(0);
  final _pwa = PwaRuntime();
  static const _android = MethodChannel('tpc/workspace_notifications');
  final _pushListeners = <StreamSubscription<dynamic>>[];
  List<Map<String, dynamic>> _items = [];
  Map<String, dynamic> _configuration = {};
  int _unread = 0;
  String? _nextCursor;
  String? _registeredToken;
  String? _installationId, _pushFeedback;
  bool _testing = false;
  int? _webPushVersion;
  bool _webPushSupported = false;
  bool _pushBusy = false, _sheetOpen = false, _refreshQueued = false;
  Timer? _timer;
  bool _busy = false;
  String? _error;
  int _generation = 0;
  Map<String, dynamic>? _snapshot;
  /// Notification ids already shown; null until the first page loads, so
  /// opening the app never replays old notifications.
  Set<String>? _seenIds;
  bool _savingSound = false, _savingPrefs = false;
  String? _settingsFeedback;
  String _filter = 'all';
  List<Map<String, dynamic>> _filterItems = [];
  String? _filterCursor, _filterError;
  bool _filterBusy = false;
  int _filterGeneration = 0;
  String get _path =>
      widget.api.notificationsPath(widget.companyId, employee: widget.employee);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.api.cache.addListener(_cacheChanged);
    widget.api.cache.activate(_path);
    final webStatus = _pwa.status;
    _webPushVersion = webStatus['notificationVersion'] as int?;
    _webPushSupported = webStatus['pushSupported'] == true;
    _pwa.addListener(_webPushChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openWebNotification());
    if (nativePushPlatform != null && Firebase.apps.isNotEmpty) {
      _listenForNativePush();
    }
    unawaited(_load());
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!widget.api.workspaceRealtimeConnected &&
          (WidgetsBinding.instance.lifecycleState == null ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed)) {
        unawaited(_load(force: true));
      }
    });
  }

  @override
  void didUpdateWidget(covariant NotificationCenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.companyId != widget.companyId ||
        oldWidget.employee != widget.employee) {
      oldWidget.api.cache.removeListener(_cacheChanged);
      oldWidget.api.cache.deactivate(oldWidget.api.notificationsPath(
          oldWidget.companyId,
          employee: oldWidget.employee));
      widget.api.cache.addListener(_cacheChanged);
      widget.api.cache.activate(_path);
      _generation++;
      _items = [];
      _configuration = {};
      _registeredToken = null;
      _installationId = null;
      _pushFeedback = null;
      _testing = false;
      _unread = 0;
      _nextCursor = null;
      _refreshQueued = false;
      _pushBusy = false;
      _snapshot = null;
      _seenIds = null;
      _filter = 'all';
      _filterItems = [];
      _filterCursor = null;
      _filterError = null;
      _filterBusy = false;
      _filterGeneration++;
      _error = null;
      _busy = false;
      unawaited(_load(force: true));
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _openWebNotification());
    }
  }

  void _notify() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _notify());
      return;
    }
    if (mounted) {
      setState(() {});
      _changes.value++;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_load(force: true));
    }
  }

  void _webPushChanged() {
    final status = _pwa.status;
    final supported = status['pushSupported'] == true;
    if (supported != _webPushSupported) {
      _webPushSupported = supported;
      _notify();
      if (supported) unawaited(_registerPush());
    }
    final version = status['notificationVersion'] as int?;
    if (version == _webPushVersion) return;
    _webPushVersion = version;
    unawaited(_load(force: true));
    _openWebNotification();
  }

  void _openWebNotification() {
    if (!mounted || _pwa.status['notificationLink'] != widget.companyId) return;
    _pwa.clearNotification();
    unawaited(_open(refresh: false));
  }

  void _listenForNativePush() {
    _pushListeners.addAll([
      FirebaseMessaging.onMessage.listen((message) {
        if (message.data['companyId'] != widget.companyId) return;
        unawaited(_load(force: true));
        if (nativePushPlatform == 'android') {
          _android.invokeMethod<void>('show', message.data).ignore();
        }
      }),
      FirebaseMessaging.onMessageOpenedApp.listen((m) => _openPush(m.data)),
      // Match the legacy token registration in nativePushRegistration.
      // ignore: deprecated_member_use
      FirebaseMessaging.instance.onTokenRefresh.listen((_) {
        unawaited(_registerPush());
      }, onError: (Object _) {}),
    ]);
    FirebaseMessaging.instance.getInitialMessage().then((message) {
      if (message != null) _openPush(message.data);
    }).ignore();
    if (nativePushPlatform == 'android') {
      _android.setMethodCallHandler((call) async {
        if (call.method == 'opened') _openPush(call.arguments as Map);
      });
      _android.invokeMapMethod<String, dynamic>('initial').then((data) {
        if (data != null) _openPush(data);
      }).ignore();
    }
  }

  void _openPush(Map data) {
    if (!mounted || data['companyId'] != widget.companyId) return;
    final task = data['taskId'];
    final id = data['notificationId'];
    if (task is String && task.isNotEmpty) {
      if (id is String) unawaited(_read(id, true));
      widget.onTask(task);
    } else {
      unawaited(_open());
    }
  }

  bool get _pushAvailable => nativePushPlatform != null
      ? Firebase.apps.isNotEmpty &&
          _configuration['nativePushAvailable'] == true
      : _configuration['pushAvailable'] == true &&
          _configuration['firebaseConfig'] is Map &&
          _webPushSupported;

  Future<void> _registerPush({bool requestPermission = false}) async {
    if (!_pushAvailable || _pushBusy) return;
    final generation = _generation;
    _pushBusy = true;
    if (requestPermission) {
      _pushFeedback = null;
      _notify();
    }
    try {
      final registration = nativePushPlatform != null
          ? await nativePushRegistration(requestPermission: requestPermission)
          : await _pwa.registerTaskPush(
              Map<String, dynamic>.from(
                  _configuration['firebaseConfig'] as Map),
              _configuration['vapidKey'] as String,
              requestPermission: requestPermission);
      if (!mounted || generation != _generation) return;
      if (registration == null) {
        _registeredToken = null;
        return;
      }
      final token = registration['token'] as String;
      if (token == _registeredToken) return;
      await widget.api.subscribePush(widget.companyId, registration,
          employee: widget.employee);
      if (mounted && generation == _generation) {
        _registeredToken = token;
        _installationId = registration['installationId'] as String;
      }
    } catch (error) {
      if (mounted && generation == _generation && requestPermission) {
        _pushFeedback = error is SaasApiException
            ? error.message
            : error is StateError
                ? error.message
                : 'Unable to enable push notifications on this device.';
      }
    } finally {
      if (mounted && generation == _generation) {
        _pushBusy = false;
        _notify();
      }
    }
  }

  Future<void> _testPush() async {
    final installation = _installationId;
    if (_testing || _registeredToken == null || installation == null) return;
    final generation = _generation;
    _testing = true;
    _pushFeedback = null;
    _notify();
    try {
      await widget.api
          .testPush(widget.companyId, installation, employee: widget.employee);
      if (!mounted || generation != _generation) return;
      _pushFeedback =
          'Test queued. Switch away from the app to check for a device alert. Quiet hours can delay delivery.';
      unawaited(_load(force: true));
    } catch (error) {
      if (!mounted || generation != _generation) return;
      _pushFeedback = error is SaasApiException
          ? error.message
          : 'Could not queue the test. Check your connection and retry.';
    } finally {
      if (mounted && generation == _generation) {
        _testing = false;
        _notify();
      }
    }
  }

  Future<void> openSettings() async {
    unawaited(_load(force: true));
    _settingsFeedback = null;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (context) => SafeArea(
        child: ValueListenableBuilder<int>(
          valueListenable: _changes,
          builder: (context, _, _) => _settingsView(context),
        ),
      ),
    );
  }

  // ---- Inbox filters ----------------------------------------------------
  List<Map<String, dynamic>> get _visible =>
      _filter == 'all' ? _items : _filterItems;
  bool get _visibleHasMore =>
      _filter == 'all' ? _nextCursor != null : _filterCursor != null;
  bool get _visibleBusy => _filter == 'all' ? _busy : _filterBusy;

  void _setFilter(String filter) {
    if (filter == _filter) return;
    _filter = filter;
    _filterItems = [];
    _filterCursor = null;
    _filterError = null;
    _filterGeneration++;
    _filterBusy = false;
    _notify();
    if (filter != 'all') unawaited(_loadFilter());
  }

  /// Loads a filtered page from the server, so filters stay complete beyond
  /// the notifications already loaded.
  Future<void> _loadFilter({bool more = false}) async {
    if (_filter == 'all' || (more && (_filterBusy || _filterCursor == null))) {
      return;
    }
    final filter = _filter, generation = ++_filterGeneration;
    _filterBusy = true;
    _notify();
    try {
      final data = await widget.api.notificationList(widget.companyId,
          filter: filter,
          cursor: more ? _filterCursor : null,
          employee: widget.employee);
      if (!mounted || generation != _filterGeneration) return;
      final page = [
        for (final n in data['notifications'] as List? ?? const [])
          Map<String, dynamic>.from(n as Map)
      ];
      final known = {for (final n in _filterItems) n['id']};
      _filterItems = more
          ? [..._filterItems, ...page.where((n) => !known.contains(n['id']))]
          : page;
      _filterCursor = data['nextCursor'] as String?;
      _filterError = null;
    } catch (error) {
      if (!mounted || generation != _filterGeneration) return;
      _filterError = error is SaasApiException
          ? error.message
          : 'Unable to load notifications. Reconnect and try again.';
    } finally {
      if (mounted && generation == _filterGeneration) {
        _filterBusy = false;
        _notify();
      }
    }
  }

  // ---- Preferences ------------------------------------------------------
  Map<String, dynamic> get _prefs =>
      Map<String, dynamic>.from(_configuration['preferences'] as Map? ??
          const {
            'assignmentEnabled': true,
            'updatesEnabled': true,
            'deadlineEnabled': true,
            'overdueEnabled': true,
            'pushEnabled': true,
            'quietStart': '',
            'quietEnd': '',
          });

  bool get _canManage => _configuration['canManageSettings'] is bool
      ? _configuration['canManageSettings'] == true
      : !widget.employee;

  Future<void> _savePrefs(Map<String, dynamic> changes) async {
    if (_savingPrefs) return;
    final previous = _configuration['preferences'];
    final next = {..._prefs, ...changes};
    _configuration = {..._configuration, 'preferences': next};
    _savingPrefs = true;
    _settingsFeedback = null;
    _notify();
    try {
      await widget.api.saveNotificationPreferences(widget.companyId, next,
          employee: widget.employee);
    } catch (error) {
      if (!mounted) return;
      _configuration = {..._configuration, 'preferences': previous};
      _settingsFeedback = error is SaasApiException
          ? error.message
          : 'Could not save your notification choices. Retry.';
    } finally {
      if (mounted) {
        _savingPrefs = false;
        _notify();
        unawaited(_load(force: true));
      }
    }
  }

  void _applyPage(Map<String, dynamic> data, {bool append = false}) {
    final page = (data['notifications'] as List? ?? [])
        .map((n) => Map<String, dynamic>.from(n as Map));
    _items = {
      if (append)
        for (final item in _items) item['id']: item,
      for (final item in page) item['id']: item,
    }.values.toList();
    _unread = (data['unread'] as num?)?.toInt() ??
        _items.where((n) => n['readAt'] == null).length;
    _nextCursor = data['nextCursor'] as String?;
    _configuration = data;
    if (!append) {
      _soundForNew(page);
      // Keep an open filtered view in step with new and read notifications.
      if (_filter != 'all' && _sheetOpen) unawaited(_loadFilter());
    }
  }

  Map<String, dynamic> get _soundSettings =>
      Map<String, dynamic>.from(_configuration['settings'] as Map? ?? const {});
  String get _sound => '${_soundSettings['sound'] ?? 'chime'}';
  double get _volume => (_soundSettings['volume'] as num?)?.toDouble() ?? 0.65;

  /// Plays the workspace sound once for each notification that arrived since
  /// the last refresh, whichever way it arrived (realtime, polling or push).
  void _soundForNew(Iterable<Map<String, dynamic>> page) {
    final ids = [for (final item in page) '${item['id']}'];
    final seen = _seenIds;
    if (seen == null) {
      _seenIds = ids.toSet();
      return;
    }
    final fresh = [
      for (final item in page)
        if (item['readAt'] == null && !seen.contains('${item['id']}'))
          '${item['id']}'
    ];
    seen.addAll(ids);
    if (fresh.isNotEmpty) unawaited(_playSound(fresh.first));
  }

  Future<void> _playSound(String id) async {
    if (_sound == 'none') return;
    try {
      if (kIsWeb) {
        await _pwa.playSound(_sound, _volume, id);
      } else if (nativePushPlatform == null || _registeredToken == null) {
        // Phones with push on already get the system alert sound.
        await SystemSound.play(SystemSoundType.alert);
      }
    } catch (_) {
      // Sound is a courtesy; the inbox still updates.
    }
  }

  /// Saves company-wide notification settings (admins only).
  Future<void> _saveCompany(Map<String, dynamic> changes) async {
    if (_savingSound) return;
    final previous = _configuration['settings'];
    _savingSound = true;
    _settingsFeedback = null;
    _configuration = {
      ..._configuration,
      'settings': {..._soundSettings, ...changes},
    };
    _notify();
    try {
      await widget.api
          .saveNotificationSettings(widget.companyId, _soundSettings);
    } catch (error) {
      if (!mounted) return;
      _configuration = {..._configuration, 'settings': previous};
      _settingsFeedback = error is SaasApiException
          ? error.message
          : 'Could not save the company notification settings. Retry.';
    } finally {
      _savingSound = false;
      _notify();
      unawaited(_load(force: true));
    }
  }


  void _cacheChanged() {
    final data = widget.api.cache
        .state(widget.api
            .notificationsPath(widget.companyId, employee: widget.employee))
        ?.data;
    if (data == null || identical(data, _snapshot)) return;
    _snapshot = data;
    _applyPage(data);
    _notify();
  }

  Future<void> _load({bool force = false, bool more = false}) async {
    if (_busy) {
      if (force) _refreshQueued = true;
      return;
    }
    final cursor = more ? _nextCursor : null;
    _busy = true;
    final generation = _generation;
    _notify();
    try {
      final data = cursor == null
          ? await widget.api.notifications(widget.companyId,
              employee: widget.employee, force: force)
          : await widget.api.notificationPage(widget.companyId, cursor,
              employee: widget.employee);
      if (!mounted || generation != _generation) return;
      if (cursor == null) {
        // A forced read can return its saved page while the network refresh
        // finishes. Prefer the cache's latest page over that earlier snapshot.
        _applyPage(widget.api.cache.state(_path)?.data ?? data);
      } else {
        _applyPage(data, append: true);
      }
      _error = null;
      unawaited(_registerPush());
    } catch (error) {
      if (!mounted || generation != _generation) return;
      _error = error is SaasApiException
          ? error.message
          : 'Unable to load notifications. Reconnect and try again.';
    } finally {
      if (mounted && generation == _generation) {
        _busy = false;
        _notify();
        if (_refreshQueued) {
          _refreshQueued = false;
          unawaited(_load(force: true));
        }
      }
    }
  }

  Future<void> _read(String id, bool read) async {
    final generation = _generation;
    // Update the screen at once; the refresh below confirms it.
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final target = [..._items, ..._filterItems]
        .where((n) => n['id'] == id)
        .firstOrNull;
    final flips = target != null && (target['readAt'] == null) == read;
    for (final item in [..._items, ..._filterItems]) {
      if (id == 'all' || item['id'] == id) item['readAt'] = read ? stamp : null;
    }
    if (id == 'all') {
      if (read) _unread = 0;
    } else if (flips) {
      _unread = (_unread + (read ? -1 : 1)).clamp(0, 1 << 30);
    }
    _notify();
    try {
      await widget.api.notificationRead(widget.companyId, id,
          employee: widget.employee, read: read);
      if (!mounted || generation != _generation) return;
      await _load(force: true);
    } catch (_) {
      if (!mounted || generation != _generation) return;
      _error = 'Could not update the read state. Please retry.';
      _notify();
    }
  }

  @override
  void dispose() {
    widget.api.cache.deactivate(_path);
    widget.api.cache.removeListener(_cacheChanged);
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _pwa.dispose();
    for (final listener in _pushListeners) {
      unawaited(listener.cancel());
    }
    if (nativePushPlatform == 'android' && _pushListeners.isNotEmpty) {
      _android.setMethodCallHandler(null);
    }
    _changes.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IconButton(
      tooltip: 'Notifications',
      onPressed: () => _open(),
      icon: Badge(
          isLabelVisible: _unread > 0,
          label: Text('$_unread'),
          child: const Icon(Icons.notifications_outlined)));
}
