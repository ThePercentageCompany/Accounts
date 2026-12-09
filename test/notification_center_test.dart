import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tpc_invoice/core/cache/cache_store.dart';
import 'package:tpc_invoice/core/cache/read_cache.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/notifications/presentation/notification_center.dart';

final _company = 'c' * 43;

Map<String, dynamic> _notice(String id, String type,
        {bool read = false, int ageMinutes = 5, String? taskId}) =>
    {
      'id': id,
      'type': type,
      'taskId': taskId,
      'title': 'Title $id',
      'body': 'Body $id',
      'createdAt': DateTime.now()
          .subtract(Duration(minutes: ageMinutes))
          .millisecondsSinceEpoch,
      'readAt': read ? 1 : null,
    };

class _Api extends SaasApi {
  _Api() : super(offlineAutomatic: false) {
    cache.configure(scope: 'notification-test', account: 'owner');
  }
  final _cache = ReadCache(store: MemoryCacheStore(), automatic: false);
  @override
  ReadCache get cache => _cache;
  @override
  bool get workspaceRealtimeConnected => true;

  List<Map<String, dynamic>> notices = [];
  Map<String, dynamic> preferences = {
    'assignmentEnabled': true,
    'updatesEnabled': true,
    'deadlineEnabled': true,
    'overdueEnabled': true,
    'pushEnabled': true,
    'quietStart': '',
    'quietEnd': '',
  };
  final filters = <String>[];
  final reads = <String>[];
  Map<String, dynamic>? savedPrefs;

  Map<String, dynamic> _page(List<Map<String, dynamic>> items) => {
        'notifications': [for (final n in items) Map<String, dynamic>.from(n)],
        'unread': notices.where((n) => n['readAt'] == null).length,
        'preferences': preferences,
        'canManageSettings': false,
        'settings': {'version': 1, 'sound': 'bell', 'volume': .5},
      };

  @override
  Future<Map<String, dynamic>> notifications(String companyId,
          {bool employee = false, bool force = false}) =>
      cache.read(notificationsPath(companyId, employee: employee),
          () async => _page(notices),
          force: force);

  @override
  Future<Map<String, dynamic>> notificationList(String companyId,
      {required String filter, String? cursor, bool employee = false}) async {
    filters.add(filter);
    return _page(notices
        .where((n) => switch (filter) {
              'unread' => n['readAt'] == null,
              'payroll' => '${n['type']}'.startsWith('payroll-'),
              'overdue' => n['type'] == 'task-overdue',
              _ => true,
            })
        .toList());
  }

  @override
  Future<Map<String, dynamic>> notificationRead(String companyId, String id,
      {bool employee = false, bool read = true}) async {
    reads.add('$id:$read');
    for (final n in notices) {
      if (id == 'all' || n['id'] == id) n['readAt'] = read ? 1 : null;
    }
    return {'updated': true};
  }

  @override
  Future<Map<String, dynamic>> saveNotificationPreferences(
      String companyId, Map<String, dynamic> prefs,
      {bool employee = false}) async {
    savedPrefs = prefs;
    preferences = {...prefs};
    return {'updated': true};
  }
}

Future<void> _pump(WidgetTester tester, _Api api, {Size size = const Size(500, 1000)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      appBar: AppBar(actions: [
        NotificationCenter(
            api: api,
            companyId: _company,
            employee: true,
            timeZone: 'Asia/Dubai',
            onTask: (_) {}),
      ]),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('Notifications'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('inbox groups by day, filters on the server and shows empty states',
      (tester) async {
    final api = _Api()
      ..notices = [
        _notice('a', 'task-assigned'),
        _notice('b', 'payroll-paid', read: true, ageMinutes: 60 * 24 * 10),
      ];
    await _pump(tester, api);
    expect(find.text('1 unread'), findsOneWidget);
    expect(find.text('TODAY'), findsOneWidget);
    expect(find.text('5m ago'), findsOneWidget);
    expect(find.text('Title b'), findsOneWidget);

    await tester.tap(find.text('Payroll'));
    await tester.pumpAndSettle();
    expect(api.filters, ['payroll']);
    expect(find.text('Title a'), findsNothing);
    expect(find.text('Title b'), findsOneWidget);

    await tester.ensureVisible(find.text('Overdue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Overdue'));
    await tester.pumpAndSettle();
    expect(find.text('Nothing overdue'), findsOneWidget);

    await tester.ensureVisible(find.text('All'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.text('Title a'), findsOneWidget);
  });

  testWidgets('swiping or tapping the dot marks read at once, and mark all read clears the count',
      (tester) async {
    final api = _Api()
      ..notices = [_notice('a', 'task-comment'), _notice('b', 'task-overdue')];
    await _pump(tester, api);
    expect(find.text('2 unread'), findsOneWidget);

    await tester.drag(find.text('Title a'), const Offset(400, 0));
    await tester.pumpAndSettle();
    expect(api.reads, ['a:true']);
    expect(find.text('1 unread'), findsOneWidget);
    expect(find.text('Title a'), findsOneWidget, reason: 'Swiping never deletes.');

    await tester.tap(find.byTooltip('Mark unread'));
    await tester.pumpAndSettle();
    expect(api.reads.last, 'a:false');
    expect(find.text('2 unread'), findsOneWidget);

    await tester.tap(find.text('Mark all read'));
    await tester.pumpAndSettle();
    expect(api.reads.last, 'all:true');
    expect(find.text('You’re all caught up'), findsWidgets);
    expect(find.text('Mark all read'), findsNothing);
  });

  testWidgets('settings save what to notify about and quiet hours',
      (tester) async {
    final api = _Api();
    await _pump(tester, api);
    await tester.tap(find.byTooltip('Notification settings'));
    await tester.pumpAndSettle();
    expect(find.text('Notification settings'), findsOneWidget);
    expect(find.text('Your company admin chose: Bell.'), findsOneWidget);
    expect(find.text('Company reminders'), findsNothing, reason: 'Admins only.');

    await tester.tap(find.text('Task updates'));
    await tester.pumpAndSettle();
    expect(api.savedPrefs?['updatesEnabled'], isFalse);
    expect(api.savedPrefs?['assignmentEnabled'], isTrue);

    await tester.scrollUntilVisible(find.text('Quiet hours'), 200);
    await tester.tap(find.text('Quiet hours'));
    await tester.pumpAndSettle();
    expect(api.savedPrefs?['quietStart'], '22:00');
    expect(api.savedPrefs?['quietEnd'], '07:00');
    expect(find.text('Until'), findsOneWidget);
  });

  testWidgets('wide screens open the inbox as a side panel', (tester) async {
    final api = _Api()..notices = [_notice('a', 'task-assigned')];
    await _pump(tester, api, size: const Size(1400, 900));
    final panel = tester.getRect(find.text('Title a'));
    expect(panel.left, greaterThan(900));
    await tester.tap(find.byTooltip('Close notifications'));
    await tester.pumpAndSettle();
    expect(find.text('Title a'), findsNothing);
  });
}
