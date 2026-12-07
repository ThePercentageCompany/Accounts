import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/workspace/presentation/restore_backup_dialog.dart';

const _company = 'cccccccccccccccccccccccccccccccccccccccccc1';
const _restoreId = '11111111-2222-4333-8444-555555555555';

Map<String, dynamic> _restore(String status, {Map? summary}) => {
      'restore': {
        'id': _restoreId,
        'status': status,
        'expiresAt': '2026-12-06T11:00:00.000Z',
        'summary': summary,
        'preview': status != 'READY'
            ? null
            : {
                'backup': {
                  'createdAt': '2026-12-01T00:00:00.000Z',
                  'recordCount': 1502,
                  'documents': 0
                },
                'totals': {'updated': 2, 'removed': 1, 'unchanged': 1499},
                'sections': {
                  'Customers': {'updated': 1, 'removed': 1},
                  'Invoices': {'updated': 1, 'unchanged': 1499},
                },
              },
      }
    };

class _RestoreApi extends SaasApi {
  _RestoreApi() : super(offlineAutomatic: false);
  String? confirmed;
  bool cancelled = false;
  int polls = 0;

  @override
  Future<Map<String, dynamic>> applyRestore(
      String companyId, String restoreId, String confirmName) async {
    confirmed = confirmName;
    return _restore('APPLYING');
  }

  @override
  Future<Map<String, dynamic>> restoreStatus(
      String companyId, String restoreId) async {
    polls++;
    return _restore('APPLIED', summary: {
      'totals': {'updated': 2, 'removed': 1, 'unchanged': 1499}
    });
  }

  @override
  Future<Map<String, dynamic>> cancelRestore(
      String companyId, String restoreId) async {
    cancelled = true;
    return _restore('CANCELLED');
  }
}

Future<bool?> _open(WidgetTester tester, _RestoreApi api) async {
  tester.view.physicalSize = const Size(1200, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  bool? result;
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () async => result = await showDialog<bool>(
            context: context,
            builder: (_) => RestoreBackupDialog(
              api: api,
              companyId: _company,
              companyName: 'Acme LLC',
              timeZone: 'Asia/Dubai',
              start: () async => _restore('READY'),
            ),
          ),
          child: const Text('open'),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return result;
}

void main() {
  test('confirmation ignores case and spacing but needs the full name', () {
    expect(RestoreBackupDialog.confirms('  acme   llc ', 'Acme LLC'), isTrue);
    expect(RestoreBackupDialog.confirms('Acme', 'Acme LLC'), isFalse);
    expect(RestoreBackupDialog.confirms('', ''), isFalse);
  });

  testWidgets('reviews changes, requires the company name and reports success',
      (tester) async {
    final api = _RestoreApi();
    await _open(tester, api);
    expect(find.text('Backup from 1 Dec 2026, 04:00'), findsOneWidget);
    expect(find.text('2 changed'), findsOneWidget);
    expect(find.text('1 removed'), findsOneWidget);

    FilledButton restoreButton() => tester.widget<FilledButton>(
        find.ancestor(of: find.text('Restore company'), matching: find.byWidgetPredicate((w) => w is FilledButton)));
    expect(restoreButton().onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'Acme');
    await tester.pump();
    expect(restoreButton().onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'acme llc');
    await tester.pump();
    expect(restoreButton().onPressed, isNotNull);

    await tester.tap(find.text('Restore company'));
    await tester.pump();
    expect(api.confirmed, 'acme llc');
    expect(find.text('Restoring company…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(api.polls, 1);
    expect(find.text('Company restored'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(RestoreBackupDialog), findsNothing);
  });

  testWidgets('cancel discards the prepared restore', (tester) async {
    final api = _RestoreApi();
    await _open(tester, api);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(api.cancelled, isTrue);
    expect(find.byType(RestoreBackupDialog), findsNothing);
  });
}
