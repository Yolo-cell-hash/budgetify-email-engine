import 'package:budget_tracker/models/transaction_model.dart';
import 'package:budget_tracker/services/background_service.dart';
import 'package:budget_tracker/services/database_service.dart';
import 'package:budget_tracker/services/gmail_sync_service.dart';
import 'package:budget_tracker/services/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The half-hourly background Gmail read: what it finds is notified the way
/// the SMS scan's finds are, and when Google stops giving a token the
/// person hears about it once — not every half hour, and not never.
class _FakeSync extends GmailSyncService {
  GmailSyncResult? next;
  int runs = 0;

  @override
  Future<GmailSyncResult?> syncIfDue() async {
    runs++;
    return next;
  }
}

class _FakeNotifications implements NotificationService {
  final shown = <TransactionModel>[];
  final summaries = <(int, double)>[];
  int reconnects = 0;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> showTransactionNotification(TransactionModel t) async =>
      shown.add(t);

  @override
  Future<void> showScanSummaryNotification({
    required int count,
    required double totalAmount,
  }) async =>
      summaries.add((count, totalAmount));

  @override
  Future<void> showGmailReconnectNotification() async => reconnects++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

TransactionModel _row(int id, double amount) => TransactionModel(
      id: id,
      amount: amount,
      type: TransactionType.debit,
      sender: 'EMAIL:alerts@hdfcbank.bank.in',
      message: 'Rs.$amount is debited from your account ending 9463 #$id',
      detectedAt: DateTime(2026, 12, 3, 10, id),
    );

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeSync sync;
  late _FakeNotifications notes;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await DatabaseService().resetForTest();
    sync = _FakeSync();
    notes = _FakeNotifications();
  });

  Future<void> run() => BackgroundService.performGmailSync(
      service: sync, notifications: notes);

  test('a few new payments: one notification each', () async {
    sync.next = GmailSyncResult(
        added: 2, read: 5, rows: [_row(1, 120), _row(2, 45)]);
    await run();
    expect(notes.shown.map((t) => t.id), [1, 2]);
    expect(notes.summaries, isEmpty);
  });

  test('a backlog: one summary, never a flood', () async {
    final rows = [for (var i = 1; i <= 5; i++) _row(i, 100)];
    sync.next = GmailSyncResult(added: 5, read: 9, rows: rows);
    await run();
    expect(notes.shown, isEmpty);
    expect(notes.summaries, [(5, 500.0)]);
  });

  test('nothing new, or read too recently: silence', () async {
    sync.next = const GmailSyncResult(read: 3, alreadyTracked: 3);
    await run();
    sync.next = null; // syncIfDue: not connected, or read within 15 min
    await run();
    expect(notes.shown, isEmpty);
    expect(notes.summaries, isEmpty);
    expect(notes.reconnects, 0);
  });

  test('Google wanting the person again is said once per lapse', () async {
    sync.next = const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    await run();
    await run();
    await run();
    expect(notes.reconnects, 1, reason: 'not every half hour');

    // Reconnected: a read works, and the next lapse is told again.
    sync.next = const GmailSyncResult(read: 1);
    await run();
    sync.next = const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    await run();
    expect(notes.reconnects, 2);
  });

  test('a network failure is neither a lapse nor a reason to clear one',
      () async {
    sync.next = const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    await run();
    sync.next = const GmailSyncResult.failed(GmailSyncProblem.network);
    await run();
    sync.next = const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    await run();
    expect(notes.reconnects, 1);
  });
}
