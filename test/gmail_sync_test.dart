import 'dart:convert';
import 'dart:io';

import 'package:budget_tracker/models/transaction_model.dart';
import 'package:budget_tracker/services/database_service.dart';
import 'package:budget_tracker/services/drive_backup_service.dart';
import 'package:budget_tracker/services/gmail_client.dart';
import 'package:budget_tracker/services/gmail_sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Gmail's own Authentication-Results for a genuine HDFC alert.
const _gmailPass = 'mx.google.com; '
    'dkim=pass header.i=@hdfcbank.bank.in header.s=acls03; '
    'dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=hdfcbank.bank.in';

/// The real HDFC template (test/fixtures/emails/hdfc_upi_debit.html):
/// Rs.100.00 to SNEHA SUNIL JADHAV, ref 133267766765, 23-11-26.
final _html =
    File('test/fixtures/emails/hdfc_upi_debit.html').readAsStringSync();

/// A Gmail API message (format=full) the way Gmail returns one: headers in
/// delivery order, a multipart/alternative with a single text/html part,
/// body data base64url-encoded.
Map<String, dynamic> _message(
  String id, {
  String from = 'HDFC Bank InstaAlerts <alerts@hdfcbank.bank.in>',
  String? auth = _gmailPass,
  String? html,
  DateTime? received,
}) =>
    {
      'id': id,
      'internalDate':
          '${(received ?? DateTime(2026, 11, 23, 22, 5)).millisecondsSinceEpoch}',
      'payload': {
        'mimeType': 'multipart/alternative',
        'headers': [
          {'name': 'Delivered-To', 'value': 'someone@gmail.com'},
          if (auth != null) {'name': 'Authentication-Results', 'value': auth},
          // A sender can plant its own header lower down; never read.
          {
            'name': 'Authentication-Results',
            'value': 'evil.example; dmarc=pass header.from=hdfcbank.bank.in',
          },
          {'name': 'From', 'value': from},
          {'name': 'Subject', 'value': 'You have done a UPI txn'},
        ],
        'parts': [
          {
            'mimeType': 'text/html',
            'body': {'data': base64Url.encode(utf8.encode(html ?? _html))},
          },
        ],
      },
    };

class _FakeAuth implements GmailAuthorizer {
  String? token = 'tok-1';
  String interactive = 'tok-1';
  final forgotten = <String>[];
  final revoked = <String>[];

  @override
  Future<String?> silentToken() async => token;
  @override
  Future<String> interactiveToken() async => interactive;
  @override
  Future<void> forgetToken(String t) async {
    forgotten.add(t);
    if (token == t) token = 'tok-2';
  }

  @override
  Future<void> revoke(String t) async => revoked.add(t);
}

/// A fake Gmail: [messages] by id, listed newest first; requests recorded.
class _FakeGmail {
  final messages = <String, Map<String, dynamic>>{};
  final queries = <String>[];
  final expired = <String>{};
  int gets = 0;

  http.Client client() => MockClient((req) async {
        final token =
            req.headers['Authorization']?.replaceFirst('Bearer ', '');
        if (expired.contains(token)) return http.Response('', 401);
        final path = req.url.path;
        if (path.endsWith('/profile')) {
          return http.Response(jsonEncode({'emailAddress': 'me@gmail.com'}), 200);
        }
        if (path.endsWith('/messages')) {
          queries.add(req.url.queryParameters['q']!);
          return http.Response(
              jsonEncode({
                'messages': [
                  for (final id in messages.keys.toList().reversed) {'id': id},
                ],
              }),
              200);
        }
        final id = path.split('/').last;
        gets++;
        return http.Response(jsonEncode(messages[id]), 200);
      });
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService db;
  late _FakeAuth auth;
  late _FakeGmail gmail;
  late GmailSyncService sync;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = DatabaseService();
    await db.resetForTest();
    auth = _FakeAuth();
    gmail = _FakeGmail();
    sync = GmailSyncService(
      authorizer: auth,
      db: db,
      httpClient: gmail.client,
      now: () => DateTime(2026, 11, 29, 10),
    );
  });

  group('reading a Gmail message', () {
    test('address, Gmail\'s own auth header, html body, arrival time', () {
      final alert = GmailClient.alertFromMessage(_message('m1'))!;
      expect(alert.from, 'alerts@hdfcbank.bank.in');
      expect(alert.authenticationResults, _gmailPass);
      expect(alert.html, contains('Rs.100.00 is debited'));
      expect(alert.receivedAt, DateTime(2026, 11, 23, 22, 5));
    });

    test('with no Gmail-stamped header, none is passed on', () {
      final alert = GmailClient.alertFromMessage(_message('m1', auth: null))!;
      expect(alert.authenticationResults, isNull);
    });
  });

  group('sync', () {
    test('the search covers every known bank domain, from 30 days back',
        () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      final q = gmail.queries.single;
      for (final d in ['hdfcbank.bank.in', 'hdfcbank.net', 'aubank.in']) {
        expect(q, contains(d));
      }
      final after = DateTime(2026, 11, 29, 10)
          .subtract(GmailSyncService.initialLookback);
      expect(q, endsWith('after:${after.millisecondsSinceEpoch ~/ 1000}'));
      expect(await GmailSyncService.connectedAccount(), 'me@gmail.com');
    });

    test('connecting reads the alert into a transaction', () async {
      gmail.messages['m1'] = _message('m1');
      final r = await sync.connect();
      expect(r.ok, isTrue);
      expect(r.added, 1);
      final rows = await db.getAllTransactions();
      expect(rows.single.amount, 100);
      expect(rows.single.merchantName, 'Sneha Sunil Jadhav');
      expect(rows.single.sender, 'EMAIL:alerts@hdfcbank.bank.in');
    });

    test('the result hands back the stored rows, ids set, for notifying',
        () async {
      gmail.messages['m1'] = _message('m1');
      final r = await sync.connect();
      final stored = await db.getAllTransactions();
      expect(r.rows, hasLength(r.added));
      expect(r.rows.single.id, stored.single.id);
      expect(r.rows.single.amount, 100);
    });

    test('connecting schedules background reads; disconnecting stops them',
        () async {
      final calls = <bool>[];
      GmailSyncService.onConnectionChanged = (c) async => calls.add(c);
      addTearDown(() => GmailSyncService.onConnectionChanged = null);
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      expect(calls, [true]);
      await sync.disconnect();
      expect(calls, [true, false]);
    });

    test('a lapse is remembered for Settings until a read works', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      expect(await GmailSyncService.needsReconnect(), isFalse);
      auth.token = null; // Google wants the person again
      final r = await sync.sync();
      expect(r.problem, GmailSyncProblem.needsReconnect);
      expect(await GmailSyncService.needsReconnect(), isTrue);
      auth.token = 'tok-1';
      await sync.sync();
      expect(await GmailSyncService.needsReconnect(), isFalse);
    });

    test('a scheduler that fails never fails the connect', () async {
      GmailSyncService.onConnectionChanged =
          (_) async => throw StateError('WorkManager not ready');
      addTearDown(() => GmailSyncService.onConnectionChanged = null);
      gmail.messages['m1'] = _message('m1');
      final r = await sync.connect();
      expect(r.added, 1);
    });

    test('a second sync re-reads nothing it has seen', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      final getsAfterFirst = gmail.gets;
      final r = await sync.sync();
      expect(r.added, 0);
      expect(gmail.gets, getsAfterFirst);
      expect(await db.getAllTransactions(), hasLength(1));
    });

    test('a later sync looks back only from the newest email read', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      await sync.sync();
      final after = DateTime(2026, 11, 23, 22, 5)
          .subtract(GmailSyncService.overlap);
      expect(gmail.queries.last,
          endsWith('after:${after.millisecondsSinceEpoch ~/ 1000}'));
    });

    test('an email without Gmail\'s DMARC pass is never stored', () async {
      gmail.messages['m1'] = _message('m1', auth: null);
      final r = await sync.connect();
      expect(r.read, 1);
      expect(r.added, 0);
      expect(await db.getAllTransactions(), isEmpty);
    });

    test('a row the user deleted is not brought back', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      final row = (await db.getAllTransactions()).single;
      await db.deleteTransaction(row.id!);
      // Forget what was read, as a reconnect does, and read it all again.
      await sync.connect();
      expect(await db.getAllTransactions(), isEmpty);
    });

    test('an expired token is replaced once, silently', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      gmail.messages['m2'] = _message('m2',
          html: _html
              .replaceAll('Rs.100.00', 'Rs.40.00')
              .replaceAll('133267766765', '133300000040'),
          received: DateTime(2026, 11, 28, 9));
      gmail.expired.add('tok-1');
      final r = await sync.sync();
      expect(auth.forgotten, ['tok-1']);
      expect(r.ok, isTrue);
      expect(r.added, 1);
    });

    test('Google needing the person again reads as "reconnect"', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      auth.token = null;
      expect((await sync.sync()).problem, GmailSyncProblem.needsReconnect);
    });

    test('not connected: nothing runs', () async {
      expect((await sync.sync()).problem, GmailSyncProblem.notConnected);
      expect(await sync.syncIfDue(), isNull);
      expect(gmail.queries, isEmpty);
    });

    test('Home waits out the minimum interval', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      expect(await sync.syncIfDue(), isNull);
    });

    test('disconnect withdraws access and forgets the mailbox, keeps rows',
        () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      await sync.disconnect();
      expect(auth.revoked, ['tok-1']);
      expect(await GmailSyncService.connectedAccount(), isNull);
      expect(await db.getAllTransactions(), hasLength(1));
    });

    test('disconnect pauses automatic Drive backup, which shares the grant',
        () async {
      await sync.connect();
      SharedPreferences.setMockInitialValues({
        'gmail_sync_account': 'me@gmail.com',
        'drive_backup_enabled': true,
      });
      await sync.disconnect();
      expect(await DriveBackupService.needsReconnect(), isTrue);
    });

    test('disconnect leaves Drive alone when its backup is off', () async {
      await sync.connect();
      await sync.disconnect();
      expect(await DriveBackupService.needsReconnect(), isFalse);
    });
  });

  group('the same payment by SMS and by email is stored once', () {
    TransactionModel hdfcSms({String ref = '133267766765', double amount = 100}) =>
        TransactionModel(
          amount: amount,
          type: TransactionType.debit,
          sender: 'AD-HDFCBK-S',
          message: 'Sent Rs.${amount.toStringAsFixed(2)} From HDFC Bank A/C '
              '*9463 To SNEHA SUNIL JADHAV On 23/11/26 Ref $ref',
          detectedAt: DateTime(2026, 11, 23, 21, 58),
          accountInfo: 'XX9463',
        );

    test('SMS first: the email is not added', () async {
      await db.insertTransaction(hdfcSms());
      gmail.messages['m1'] = _message('m1');
      final r = await sync.connect();
      expect(r.added, 0);
      expect(await db.getAllTransactions(), hasLength(1));
      expect(r.alreadyFromSms, 1, reason: 'reported, not "nothing new"');
    });

    test('email first: the SMS is recognised as already stored', () async {
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      expect(await GmailSyncService.smsHasEmailTwin(db, hdfcSms()), isTrue);
    });

    test('two same-amount payments with different references stay two',
        () async {
      await db.insertTransaction(hdfcSms(ref: '133200000001'));
      gmail.messages['m1'] = _message('m1');
      expect((await sync.connect()).added, 1);
    });

    test('without Gmail connected the SMS path asks nothing', () async {
      await db.insertTransaction(TransactionModel(
        amount: 100,
        type: TransactionType.debit,
        sender: 'EMAIL:alerts@hdfcbank.bank.in',
        message: 'reference no.: 133267766765',
        detectedAt: DateTime(2026, 11, 23, 22, 5),
      ));
      expect(await GmailSyncService.smsHasEmailTwin(db, hdfcSms()), isFalse);
    });

    test('cards: same card and amount within minutes is the same payment',
        () async {
      final at = DateTime(2026, 11, 27, 17, 24, 30);
      await db.insertTransaction(TransactionModel(
        amount: 269,
        type: TransactionType.debit,
        sender: 'AD-HDFCBK-S',
        message: 'Spent Rs.269 On HDFC Bank Card 7471 At FS *SUPERCELLSTORE',
        detectedAt: at.add(const Duration(minutes: 1)),
        accountInfo: 'XX7471',
      ));
      Future<bool> twinAt(DateTime t) => db.hasChannelTwin(
            type: TransactionType.debit,
            amount: 269,
            at: t,
            incomingIsEmail: true,
            accountInfo: 'XX7471',
          );
      expect(await twinAt(at), isTrue);
      expect(await twinAt(at.add(const Duration(minutes: 45))), isFalse);
      expect(
        await db.hasChannelTwin(
          type: TransactionType.debit,
          amount: 269,
          at: at,
          incomingIsEmail: true,
          accountInfo: 'XX7531',
        ),
        isFalse,
        reason: 'another card',
      );
    });

    test('a transfer email naming no account of ours matches by amount and '
        'minute', () async {
      // The RTGS email names only the beneficiary's account.
      final at = DateTime(2026, 11, 3, 11, 47, 48);
      await db.insertTransaction(TransactionModel(
        amount: 260000,
        type: TransactionType.debit,
        sender: 'AD-HDFCBK-S',
        message: 'Rs.260000.00 debited from A/c **9463 on 03-11-26 RTGS',
        detectedAt: at.add(const Duration(minutes: 2)),
        accountInfo: 'XX9463',
      ));
      Future<bool> twin({DateTime? when, TransactionType? type}) =>
          db.hasChannelTwin(
            type: type ?? TransactionType.debit,
            amount: 260000,
            at: when ?? at,
            incomingIsEmail: true,
          );
      expect(await twin(), isTrue);
      expect(await twin(when: at.add(const Duration(hours: 2))), isFalse);
      expect(await twin(type: TransactionType.credit), isFalse);
    });
  });
}
