import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tpc_invoice/core/network/saas_api.dart';
import 'package:tpc_invoice/features/workspace/presentation/backup_settings_panel.dart';

const _company = 'cccccccccccccccccccccccccccccccccccccccccc1';

Map<String, dynamic> _view({
  bool connected = false,
  bool enabled = false,
  String provider = 'GOOGLE',
  List<Map<String, dynamic>> runs = const [],
}) =>
    {
      'oauthConfigured': true,
      'linkConfigured': true,
      'timeZone': 'Asia/Dubai',
      'settings': {
        'enabled': enabled,
        'dayOfMonth': 1,
        'hour': 2,
        'retention': 12,
        'includeDocuments': false,
      },
      'connection': {
        'connected': connected,
        'provider': connected ? provider : null,
        'email': connected ? 'owner@example.com' : null,
        'status': connected ? 'CONNECTED' : null,
        'connectedAt': connected ? '2026-12-01T00:00:00Z' : null,
        'folderUrl':
            connected ? 'https://drive.google.com/drive/folders/f1' : null,
      },
      'nextRunAt': enabled ? '2026-12-31T22:00:00.000Z' : null,
      'dueNow': false,
      'runs': runs,
    };

class _BackupApi extends SaasApi {
  _BackupApi(this.view) : super(offlineAutomatic: false);
  Map<String, dynamic> view;
  Map<String, Object?>? saved;

  @override
  Future<Map<String, dynamic>> driveBackup(String companyId) async => view;

  @override
  Future<Map<String, dynamic>> saveDriveBackup(
      String companyId, Map<String, Object?> settings) async {
    saved = settings;
    view = {
      ...view,
      'settings': {...view['settings'] as Map, ...settings},
    };
    return view;
  }

  String? linkUrl, linkSecret;

  @override
  Future<Map<String, dynamic>> driveLinkScript(String companyId) async => {
        'secret': 's' * 43,
        'folderName': 'TPC Accounts Backups - Acme',
        'script': "const SECRET = 'sss';",
      };

  @override
  Future<Map<String, dynamic>> connectDriveLink(
      String companyId, String url, String secret) async {
    linkUrl = url;
    linkSecret = secret;
    return view = _view(connected: true, enabled: true, provider: 'SCRIPT');
  }
}

Future<void> _pump(WidgetTester tester, _BackupApi api) async {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: BackupSettingsPanel(api: api, companyId: _company),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('offers to connect Google Drive when not connected',
      (tester) async {
    await _pump(tester, _BackupApi(_view()));
    expect(find.text('Not set up'), findsOneWidget);
    expect(find.text('Sign in with Google'), findsOneWidget);
    expect(find.text('Use a Drive link'), findsOneWidget);
    expect(find.text('Automatic monthly backup'), findsNothing);
    expect(find.text('Download backup (.zip)'), findsOneWidget);
  });

  testWidgets('connects with a pasted Drive link instead of Google sign-in',
      (tester) async {
    final api = _BackupApi(_view());
    await _pump(tester, api);
    await tester.tap(find.text('Use a Drive link'));
    await tester.pumpAndSettle();
    expect(find.text('Connect with a Drive link'), findsOneWidget);
    expect(find.textContaining('TPC Accounts Backups - Acme'), findsOneWidget);

    FilledButton connect() => tester.widget<FilledButton>(find.ancestor(
        of: find.text('Connect'),
        matching: find.byWidgetPredicate((w) => w is FilledButton)));
    expect(connect().onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'https://example.com/x');
    await tester.pump();
    expect(find.text('Paste the “Web app” link ending in /exec'), findsOneWidget);
    expect(connect().onPressed, isNull);

    const link =
        'https://script.google.com/macros/s/AKfycbx_abcdefghijklmnopqrstuvwxyz0123/exec';
    await tester.enterText(find.byType(TextField), ' $link ');
    await tester.pump();
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(api.linkUrl, ' $link ');
    expect(api.linkSecret, 's' * 43);
    expect(find.text('Connect with a Drive link'), findsNothing);
    expect(find.text('owner@example.com · via Drive link'), findsOneWidget);
  });

  testWidgets('connected schedule edits are saved explicitly', (tester) async {
    final api = _BackupApi(_view(connected: true, enabled: true));
    await _pump(tester, api);
    expect(find.text('Active'), findsOneWidget);
    expect(find.text('owner@example.com'), findsOneWidget);
    expect(find.text('Next backup: 1 Jan 2027, 02:00'), findsOneWidget);
    expect(find.text('Save schedule'), findsNothing);

    await tester.tap(find.text('1st'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('15th').last);
    await tester.pumpAndSettle();
    expect(find.text('Save schedule'), findsOneWidget);

    await tester.tap(find.text('Save schedule'));
    await tester.pumpAndSettle();
    expect(api.saved?['dayOfMonth'], 15);
    expect(api.saved?['enabled'], true);
    expect(find.text('Save schedule'), findsNothing);
  });

  testWidgets('a failed backup is flagged with its reason', (tester) async {
    await _pump(
        tester,
        _BackupApi(_view(connected: true, enabled: true, runs: [
          {
            'id': 'r1',
            'trigger': 'SCHEDULED',
            'status': 'FAILED',
            'startedAt': '2026-12-01T00:00:00Z',
            'finishedAt': '2026-12-01T00:01:00Z',
            'errorCode': 'DRIVE_QUOTA_EXCEEDED',
            'errorMessage':
                'Google Drive is full. Free up space, then back up again.',
          },
        ])));
    expect(find.text('Needs attention'), findsOneWidget);
    expect(find.textContaining('Google Drive is full'), findsOneWidget);
  });
}
