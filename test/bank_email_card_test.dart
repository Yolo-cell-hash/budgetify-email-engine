import 'dart:async';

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

  /// When set, reads wait on it, so a test can look at the card mid-read.
  Completer<void>? gate;

  @override
  Future<GmailSyncResult> connect({VoidCallback? onAuthorized}) async {
    connects++;
    onAuthorized?.call();
    await gate?.future;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gmail_sync_account', 'me@gmail.com');
    return next;
  }

  @override
  Future<GmailSyncResult> sync() async {
    syncs++;
    await gate?.future;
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

  testWidgets('a lapse a background read found offers Reconnect at once',
      (tester) async {
    // The "Bank emails paused" notice sends the person here; the card must
    // not need a read of its own to know.
    SharedPreferences.setMockInitialValues({
      'gmail_sync_account': 'me@gmail.com',
      'gmail_sync_needs_reconnect': true,
    });
    await pump(tester);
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

  testWidgets('with Drive backup on, Disconnect says it pauses that too',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'gmail_sync_account': 'me@gmail.com',
      'drive_backup_enabled': true,
    });
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-disconnect')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Google Drive pauses too'), findsOneWidget);
  });

  testWidgets('with Drive backup off, Disconnect does not mention Drive',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'gmail_sync_account': 'me@gmail.com'});
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-disconnect')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Drive'), findsNothing);
  });
  testWidgets('a first read says it is reading 30 days, then goes quiet',
      (tester) async {
    sync.gate = Completer<void>();
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-connect')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gmail-disclosure-continue')));
    await tester.pump();
    await tester.pump();
    expect(
        find.text(
            'Reading the last 30 days of bank emails. This can take a minute.'),
        findsOneWidget);
    sync.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gmail-reading-note')), findsNothing);
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('a later read says it is reading new emails', (tester) async {
    SharedPreferences.setMockInitialValues({
      'gmail_sync_account': 'me@gmail.com',
      'gmail_sync_last_run_ms': DateTime(2026, 12, 1).millisecondsSinceEpoch,
    });
    sync.gate = Completer<void>();
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-read-now')));
    await tester.pump();
    expect(find.text('Reading new bank emails…'), findsOneWidget);
    sync.gate!.complete();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('alerts already tracked from SMS are reported as such',
      (tester) async {
    SharedPreferences.setMockInitialValues(
        {'gmail_sync_account': 'me@gmail.com'});
    sync.next = const GmailSyncResult(read: 40, alreadyFromSms: 27);
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('gmail-read-now')));
    await tester.pumpAndSettle();
    expect(find.text('Read 27 payment alerts, all already tracked from your SMS'),
        findsOneWidget);
    expect(find.text('No new transactions in your bank emails'), findsNothing);
    await tester.pump(const Duration(seconds: 7));
  });
}
