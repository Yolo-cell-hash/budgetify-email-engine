import 'package:budget_tracker/l10n/money.dart';
import 'package:budget_tracker/models/transaction_model.dart';
import 'package:budget_tracker/providers/app_preferences.dart';
import 'package:budget_tracker/providers/locale_provider.dart';
import 'package:budget_tracker/services/database_service.dart';
import 'package:budget_tracker/services/gmail_sync_service.dart';
import 'package:budget_tracker/services/hdfc_email_note.dart';
import 'package:budget_tracker/widgets/hdfc_email_note_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Home's one-time HDFC note: HDFC stops texting UPI payments of ₹500 or
/// less from 1 January 2027, so its customers are offered Gmail. Only
/// people with recent HDFC SMS, in Indian books, not yet connected — and
/// once, whatever they answer.
class _FakeSync extends GmailSyncService {
  int connects = 0;

  @override
  Future<GmailSyncResult> connect({VoidCallback? onAuthorized}) async {
    connects++;
    onAuthorized?.call();
    return const GmailSyncResult(added: 3, read: 3);
  }
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  final now = DateTime(2026, 12, 20);
  late DatabaseService db;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    Money.use(AppCurrency.inr);
    db = DatabaseService();
    await db.resetForTest();
  });

  tearDown(() => Money.use(AppCurrency.inr));

  Future<void> row(String sender,
          {DateTime? on, bool manual = false, String? message}) =>
      db.insertTransaction(TransactionModel(
        amount: 250,
        type: TransactionType.debit,
        sender: sender,
        message: message ?? '$sender ${on ?? now}',
        detectedAt: on ?? now.subtract(const Duration(days: 3)),
        isManual: manual,
      ));

  group('who it is due for', () {
    test('an alert from the HDFC app is not an SMS', () async {
      await row('NOTIF-HDFC Bank');
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('a recent HDFC SMS makes it due', () async {
      await row('AX-HDFCBK-S');
      expect(await HdfcEmailNote.isDue(db: db, now: now), isTrue);
    });

    test('no HDFC at all: not due', () async {
      await row('VM-ICICIT');
      await row('JD-SBIUPI');
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('an HDFC account left long ago does not count', () async {
      await row('AX-HDFCBK',
          on: now.subtract(
              HdfcEmailNote.recentWindow + const Duration(days: 1)));
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('HDFC rows read from email, or typed in, do not count', () async {
      await row('EMAIL:alerts@hdfcbank.bank.in');
      await row('HDFC', manual: true);
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('already connected to Gmail: not due', () async {
      SharedPreferences.setMockInitialValues(
          {'gmail_sync_account': 'me@gmail.com'});
      await row('AX-HDFCBK-S');
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('books outside India: not due', () async {
      await row('AX-HDFCBK-S');
      Money.use(AppCurrency.usd);
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });

    test('once shown, never again', () async {
      await row('AX-HDFCBK-S');
      await HdfcEmailNote.markShown();
      expect(await HdfcEmailNote.isDue(db: db, now: now), isFalse);
    });
  });

  group('the sheet', () {
    late _FakeSync sync;

    setUp(() => sync = _FakeSync());

    Future<void> open(WidgetTester tester) async {
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => LocaleProvider()),
          ChangeNotifierProvider(create: (_) => AppPreferences()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () =>
                      showHdfcEmailNoteSheet(context, service: sync),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('says what is changing and offers Gmail', (tester) async {
      await open(tester);
      expect(find.text('HDFC is stopping small UPI SMS'), findsOneWidget);
      expect(find.textContaining('UPI payments of ₹500 or less'),
          findsOneWidget);
      expect(find.textContaining('HDFC still emails every one'),
          findsOneWidget);
      expect(find.byKey(const ValueKey('hdfc-note-connect')), findsOneWidget);
      // Shown counts as shown, before any answer.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(HdfcEmailNote.shownKey), isTrue);
    });

    testWidgets('Not now connects nothing', (tester) async {
      await open(tester);
      await tester.tap(find.byKey(const ValueKey('hdfc-note-later')));
      await tester.pumpAndSettle();
      expect(find.text('HDFC is stopping small UPI SMS'), findsNothing);
      expect(sync.connects, 0);
    });

    testWidgets('Connect goes through the disclosure, never straight to Google',
        (tester) async {
      await open(tester);
      await tester.tap(find.byKey(const ValueKey('hdfc-note-connect')));
      await tester.pumpAndSettle();
      expect(find.text("Read your bank's alert emails"), findsOneWidget);
      expect(sync.connects, 0);

      await tester.tap(find.byKey(const ValueKey('gmail-disclosure-continue')));
      await tester.pumpAndSettle();
      expect(sync.connects, 1);
      expect(find.text('3 new transactions from bank emails'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7)); // let the toast go
    });

    testWidgets('backing out of the disclosure connects nothing',
        (tester) async {
      await open(tester);
      await tester.tap(find.byKey(const ValueKey('hdfc-note-connect')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(sync.connects, 0);
    });
  });
}
