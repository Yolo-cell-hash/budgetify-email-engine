import 'package:budget_tracker/providers/app_preferences.dart';
import 'package:budget_tracker/providers/locale_provider.dart';
import 'package:budget_tracker/services/gmail_sync_service.dart';
import 'package:budget_tracker/widgets/bank_email_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Settings → SMS → Bank alert emails. Connecting must always pass the
/// disclosure first (it says what Google's broader screen will not), and
/// disconnecting must be confirmed.
class _FakeSync extends GmailSyncService {
  int connects = 0;
  int syncs = 0;
  int disconnects = 0;
  GmailSyncResult next = const GmailSyncResult(added: 2, read: 5);

  @override
  Future<GmailSyncResult> connect() async {
    connects++;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gmail_sync_account', 'me@gmail.com');
    return next;
  }

  @override
  Future<GmailSyncResult> sync() async {
    syncs++;
    return next;
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('gmail_sync_account');
  }
}

void main() {
  late _FakeSync sync;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sync = _FakeSync();
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => LocaleProvider()),
        ChangeNotifierProvider(create: (_) => AppPreferences()),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: BankEmailCard(service: sync)),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('not connected: the pitch and a Connect button', (tester) async {
    await pump(tester);
    expect(find.text('Bank alert emails'), findsOneWidget);
    expect(find.textContaining('HDFC stops SMS for UPI'), findsOneWidget);
    expect(find.byKey(const ValueKey('gmail-connect')), findsOneWidget);
  });

  testWidgets('Connect shows the disclosure; Not now connects nothing',
      (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-connect')));
    await tester.pumpAndSettle();
    expect(find.text("Read your bank's alert emails"), findsOneWidget);
    expect(
        find.textContaining('Nothing from your mailbox is sent to us'),
        findsOneWidget);
    expect(find.textContaining('Gmail has no narrower permission'),
        findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(sync.connects, 0);
  });

  testWidgets('Continue connects, then shows the mailbox and the result',
      (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-connect')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gmail-disclosure-continue')));
    await tester.pumpAndSettle();
    expect(sync.connects, 1);
    expect(find.text('Reading alerts from me@gmail.com'), findsOneWidget);
    expect(find.text('2 new transactions from bank emails'), findsOneWidget);
    expect(find.byKey(const ValueKey('gmail-read-now')), findsOneWidget);
    await tester.pump(const Duration(seconds: 7)); // let the toast go
  });

  testWidgets('Google needing the person again offers Reconnect',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'gmail_sync_account': 'me@gmail.com'});
    sync.next =
        const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-read-now')));
    await tester.pumpAndSettle();
    expect(find.text('Google needs you to connect Gmail again.'),
        findsOneWidget);
    expect(find.byKey(const ValueKey('gmail-reconnect')), findsOneWidget);
  });

  testWidgets('Disconnect asks first, then forgets the mailbox',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'gmail_sync_account': 'me@gmail.com'});
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-disconnect')));
    await tester.pumpAndSettle();
    expect(find.text('Stop reading bank emails?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(sync.disconnects, 0);

    await tester.tap(find.byKey(const ValueKey('gmail-disconnect')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Disconnect'));
    await tester.pumpAndSettle();
    expect(sync.disconnects, 1);
    expect(find.byKey(const ValueKey('gmail-connect')), findsOneWidget);
  });
}
