import 'dart:convert';
import 'dart:io';

import 'package:budget_tracker/models/transaction_model.dart';
import 'package:budget_tracker/services/database_service.dart';
import 'package:budget_tracker/services/drive_backup_service.dart';
import 'package:budget_tracker/services/email_alert_parser.dart';
import 'package:budget_tracker/services/gmail_client.dart';
import 'package:budget_tracker/services/gmail_sync_service.dart';
import 'package:budget_tracker/services/transaction_reconciler.dart';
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
          final q = req.url.queryParameters['q']!;
          queries.add(q);
          final domains = fromDomains(q);
          final after =
              int.parse(RegExp(r'after:(\d+)').firstMatch(q)!.group(1)!);
          return http.Response(
              jsonEncode({
                'messages': [
                  for (final e in messages.entries.toList().reversed)
                    if (_matches(e.value, domains, after)) {'id': e.key},
                ],
              }),
              200);
        }
        final id = path.split('/').last;
        gets++;
        final m = messages[id];
        if (m == null) return http.Response('{"error":"not found"}', 404);
        return http.Response(jsonEncode(m), 200);
      });

  /// The domains in a search's `from:(a OR b)`.
  static List<String> fromDomains(String q) =>
      RegExp(r'from:\(([^)]*)\)').firstMatch(q)!.group(1)!.split(' OR ');

  /// Gmail's search, as far as the sync uses it: the From domain (or a
  /// subdomain of it) and the arrival time in seconds.
  static bool _matches(
      Map<String, dynamic> m, List<String> domains, int afterSeconds) {
    final headers = (m['payload']['headers'] as List).cast<Map>();
    final from = headers.firstWhere((h) => h['name'] == 'From')['value']
        as String;
    final domain = RegExp(r'@([\w.\-]+)').firstMatch(from)!.group(1)!;
    final fromBank =
        domains.any((d) => domain == d || domain.endsWith('.$d'));
    final at = int.parse(m['internalDate'] as String) ~/ 1000;
    return fromBank && at > afterSeconds;
  }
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

  group('nothing is lost to an older reader', () {
    /// The sync as an app version with its own reader would run it.
    GmailSyncService version({
      required String signature,
      bool readsHdfc = true,
      List<String>? domains,
    }) =>
        GmailSyncService(
          authorizer: auth,
          db: db,
          httpClient: gmail.client,
          now: () => DateTime(2026, 11, 29, 10),
          readerSignature: signature,
          searchDomains: domains,
          parse: readsHdfc
              ? EmailAlertParser.parse
              : (_) => const EmailAlertResult.skip(EmailAlertParser.noTemplate),
        );

    test('the reader\'s signature is a stable 8-digit fingerprint', () {
      expect(EmailAlertParser.signature, matches(RegExp(r'^[0-9a-f]{8}$')));
      expect(EmailAlertParser.signature, EmailAlertParser.signature);
    });

    test('only "no template fits yet" is kept for later', () {
      bool later(String reason) => EmailAlertResult.skip(reason).mightReadLater;
      expect(later(EmailAlertParser.noTemplate), isTrue);
      expect(later(EmailAlertParser.noAlertText), isTrue);
      expect(later('untrusted sender'), isFalse);
      expect(later('otp'), isFalse);
      expect(later('card bill payment'), isFalse);
    });

    test('an email no template fits is read once an update can read it',
        () async {
      gmail.messages['m1'] = _message('m1');
      final old = version(signature: 'v1', readsHdfc: false);
      expect((await old.connect()).added, 0);

      // The same reader again: nothing is fetched twice.
      final gets = gmail.gets;
      await old.sync();
      expect(gmail.gets, gets);

      // An update that learned the shape reads the kept email.
      final updated = version(signature: 'v2');
      final r = await updated.sync();
      expect(r.added, 1);
      expect((await db.getAllTransactions()).single.amount, 100);

      // Read now, so not kept any more.
      final getsAfter = gmail.gets;
      await version(signature: 'v3').sync();
      expect(gmail.gets, getsAfter);
    });

    test('an update that still cannot read it keeps it for the next one',
        () async {
      gmail.messages['m1'] = _message('m1');
      await version(signature: 'v1', readsHdfc: false).connect();
      await version(signature: 'v2', readsHdfc: false).sync();
      expect(await db.getAllTransactions(), isEmpty);
      expect((await version(signature: 'v3').sync()).added, 1);
    });

    test('a settled skip (a forgery) is never fetched again', () async {
      gmail.messages['m1'] = _message('m1', auth: null);
      await version(signature: 'v1').connect();
      final gets = gmail.gets;
      await version(signature: 'v2').sync();
      expect(gmail.gets, gets);
    });

    test('a kept email deleted from the mailbox is dropped, not an error',
        () async {
      gmail.messages['m1'] = _message('m1');
      await version(signature: 'v1', readsHdfc: false).connect();
      gmail.messages.remove('m1');
      final r = await version(signature: 'v2').sync();
      expect(r.ok, isTrue);
      final gets = gmail.gets;
      await version(signature: 'v3').sync();
      expect(gmail.gets, gets, reason: 'forgotten after the 404');
    });

    test('a bank an update adds has its earlier mail read', () async {
      const hdfc = ['hdfcbank.bank.in', 'hdfcbank.net'];
      // Read before the update: an AU email, which moves the watermark to
      // 28 Nov, so the next search starts on the 26th.
      gmail.messages['a1'] = _message('a1',
          from: 'AU Bank <creditcard.alerts@aubank.in>',
          auth: null,
          received: DateTime(2026, 11, 28, 9));
      // HDFC's alert of the 23rd, from a bank the old version did not know.
      gmail.messages['m1'] = _message('m1');
      final old = version(signature: 'v1', domains: ['aubank.in']);
      expect((await old.connect()).added, 0);

      final updated =
          version(signature: 'v1', domains: ['aubank.in', ...hdfc]);
      final r = await updated.sync();
      expect(r.added, 1);
      final backfill = gmail.queries.last;
      expect(_FakeGmail.fromDomains(backfill), hdfc);
      final since = DateTime(2026, 11, 29, 10)
          .subtract(GmailSyncService.initialLookback);
      expect(backfill, endsWith('after:${since.millisecondsSinceEpoch ~/ 1000}'));

      // Searched once; later syncs search only from the watermark.
      final queries = gmail.queries.length;
      await updated.sync();
      expect(gmail.queries.length, queries + 1);
    });

    test('a mailbox connected before this reads its window once more',
        () async {
      // State an earlier build left: a watermark and read ids, but nothing
      // kept of what it skipped.
      SharedPreferences.setMockInitialValues({
        'gmail_sync_account': 'me@gmail.com',
        'gmail_sync_watermark_ms':
            DateTime(2026, 11, 28, 9).millisecondsSinceEpoch,
        'gmail_sync_seen_ids': ['m1'],
      });
      gmail.messages['m1'] = _message('m1'); // 23 Nov, skipped back then
      final r = await sync.sync();
      expect(r.added, 1);

      // Once only.
      final gets = gmail.gets;
      await sync.sync();
      expect(gmail.gets, gets);
    });

    test('reconnecting forgets what was kept', () async {
      gmail.messages['m1'] = _message('m1');
      await version(signature: 'v1', readsHdfc: false).connect();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('gmail_sync_unread'), ['m1|v1']);
      await sync.disconnect();
      expect(prefs.getStringList('gmail_sync_unread'), isNull);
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
      expect(r.alreadyTracked, 1, reason: 'reported, not "nothing new"');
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

    group('ICICI iMobile: the email and its SMS share the UPI reference', () {
      // The SMS ICICI sent for the payment in icici_alerts.json gives the
      // email's "transaction ID" as "UPI:<ref>" (checked on the real pair,
      // 2026-12-08). Payee, account and reference anonymised as there.
      final sample = ((jsonDecode(
        File('test/fixtures/emails/icici_alerts.json').readAsStringSync(),
      ) as Map<String, dynamic>)['samples'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((s) => s['id'] == 'icici_imobile_upi_payment');
      final html = [
        for (final p in (sample['body'] as String).split('\n\n'))
          '<p>${const HtmlEscape().convert(p)}</p>',
      ].join();
      Map<String, dynamic> email() => _message(
            'i1',
            from: 'ICICI Bank <customernotification@icici.bank.in>',
            auth: 'mx.google.com; dkim=pass header.i=@icici.bank.in; '
                'dmarc=pass (p=REJECT sp=REJECT dis=NONE) '
                'header.from=icici.bank.in',
            html: html,
            received: DateTime(2026, 12, 6, 21, 44, 40),
          );
      TransactionModel iciciSms({String ref = '111400123456'}) =>
          TransactionModel(
            amount: 1000,
            type: TransactionType.debit,
            sender: 'JX-ICICIT-S',
            message: 'ICICI Bank Acct XX417 debited for Rs 1000.00 on '
                '06-Dec-26; ROHAN VASANTRAO credited. UPI:$ref. Call '
                '18002662 for dispute. SMS BLOCK 417 to 9215676766.',
            detectedAt: DateTime(2026, 12, 6, 21, 44, 20),
            accountInfo: 'XX417',
          );
      GmailSyncService december() => GmailSyncService(
            authorizer: auth,
            db: db,
            httpClient: gmail.client,
            now: () => DateTime(2026, 12, 8, 10),
          );

      test('SMS first: the email is not added', () async {
        await db.insertTransaction(iciciSms());
        gmail.messages['i1'] = email();
        final r = await december().connect();
        expect(r.added, 0);
        expect(r.alreadyTracked, 1);
        expect(await db.getAllTransactions(), hasLength(1));
      });

      test('email first: the SMS is recognised as already stored', () async {
        gmail.messages['i1'] = email();
        expect((await december().connect()).added, 1);
        expect(await GmailSyncService.smsHasEmailTwin(db, iciciSms()), isTrue);
      });

      test('another payment of the same amount that minute stays its own',
          () async {
        await db.insertTransaction(iciciSms(ref: '111400999999'));
        gmail.messages['i1'] = email();
        expect((await december().connect()).added, 1);
      });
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

  group('the same payment by app alert and by email is stored once', () {
    // m1 is Rs.100 to SNEHA SUNIL JADHAV from A/c 9463, emailed at 22:05.
    final paidAt = DateTime(2026, 11, 23, 22, 3);
    TransactionModel alert({
      String payee = 'Sneha Sunil Jadhav',
      DateTime? at,
    }) =>
        TransactionModel(
          amount: 100,
          type: TransactionType.debit,
          sender: 'NOTIF-Google Pay',
          message: '₹100 paid to $payee',
          detectedAt: at ?? paidAt,
          merchantName: payee,
        );

    setUp(() {
      SharedPreferences.setMockInitialValues(
          {TransactionReconciler.everEnabledKey: true});
      TransactionReconciler.resetMemoForTest();
    });
    tearDown(TransactionReconciler.resetMemoForTest);

    test('alert first: the email folds into its row', () async {
      final id = await db.insertTransaction(alert());
      gmail.messages['m1'] = _message('m1');
      final r = await sync.connect();
      expect(r.added, 0);
      expect(r.alreadyTracked, 1);

      final row = (await db.getAllTransactions()).single;
      expect(row.id, id, reason: 'the same row, not a replacement');
      expect(row.sender, startsWith(EmailAlertParser.senderPrefix));
      expect(row.accountInfo, contains('9463'),
          reason: 'what only the email knew');
    });

    test('then its SMS is recognised by the reference the email brought',
        () async {
      await db.insertTransaction(alert());
      gmail.messages['m1'] = _message('m1');
      await sync.connect();
      expect(
        await GmailSyncService.smsHasEmailTwin(
          db,
          TransactionModel(
            amount: 100,
            type: TransactionType.debit,
            sender: 'AD-HDFCBK-S',
            message: 'Sent Rs.100.00 From HDFC Bank A/C *9463 '
                'On 23/11/26 Ref 133267766765',
            detectedAt: paidAt,
          ),
        ),
        isTrue,
      );
    });

    test('email first: the alert is dropped', () async {
      gmail.messages['m1'] = _message('m1');
      expect((await sync.connect()).added, 1);
      expect(await TransactionReconciler().shouldDropIncomingNotifTxn(alert()),
          isTrue);
    });

    test('an alert of the same amount to someone else stays its own payment',
        () async {
      await db.insertTransaction(alert(payee: 'Ramesh Auto'));
      gmail.messages['m1'] = _message('m1');
      expect((await sync.connect()).added, 1);
      expect(await db.getAllTransactions(), hasLength(2));
    });

    test('an app alert the person deleted is not brought back by its email',
        () async {
      final id = await db.insertTransaction(alert());
      await db.deleteTransaction(id);
      gmail.messages['m1'] = _message('m1');
      expect((await sync.connect()).added, 0);
      expect(await db.getAllTransactions(), isEmpty);
    });
  });
}
