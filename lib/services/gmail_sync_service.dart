import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/transaction_model.dart';
import 'app_events.dart';
import 'database_service.dart';
import 'email_alert_parser.dart';
import 'gmail_client.dart';
import 'sms_parser_service.dart';

/// Why a sync could not run.
enum GmailSyncProblem {
  /// Gmail was never connected (or was disconnected).
  notConnected,

  /// Connected once, but Google needs the person again: the access was
  /// revoked, or the grant lapsed. Settings shows "Reconnect".
  needsReconnect,

  /// No network, a timeout, or Gmail answered with an error.
  network,
}

/// What one sync did.
class GmailSyncResult {
  /// Transactions stored.
  final int added;

  /// Bank emails read (alerts, OTPs, notices — everything the search found).
  final int read;

  /// Payment alerts not added because the same payment was already stored
  /// from its SMS. On a first connect this is usually most of them, and
  /// "nothing new" would read as if the emails had not been understood.
  final int alreadyFromSms;

  final GmailSyncProblem? problem;

  const GmailSyncResult(
      {this.added = 0, this.read = 0, this.alreadyFromSms = 0, this.problem});

  const GmailSyncResult.failed(GmailSyncProblem this.problem)
      : added = 0,
        read = 0,
        alreadyFromSms = 0;

  bool get ok => problem == null;
}

/// Reads bank alert emails from the connected Gmail account into
/// transactions — the channel that still carries UPI payments of ₹500 or
/// less after HDFC stops sending SMS for them (1 Jan 2027).
///
/// Everything happens on the phone: the app asks Google for the person's
/// own mail and parses it here. Nothing is sent to any server of ours, and
/// nothing read from Gmail goes into usage statistics.
///
/// What is read: only a Gmail SEARCH for messages from known bank domains
/// ([buildQuery]), and of those only the ones [EmailAlertParser] trusts
/// (an alert mailbox on a bank's own domain, with Gmail's DMARC pass).
/// Each stored row keeps the alert paragraph, as an SMS row keeps its SMS.
///
/// When: on demand (Settings → Sync now), right after connecting, and
/// whenever Home loads if the last sync is older than [minInterval]. Not in
/// the background yet.
class GmailSyncService {
  GmailSyncService({
    GmailAuthorizer? authorizer,
    DatabaseService? db,
    http.Client Function()? httpClient,
    DateTime Function()? now,
  })  : _auth = authorizer ?? GoogleGmailAuthorizer(),
        _db = db ?? DatabaseService(),
        _http = httpClient ?? http.Client.new,
        _now = now ?? DateTime.now;

  static final GmailSyncService instance = GmailSyncService();

  final GmailAuthorizer _auth;
  final DatabaseService _db;
  final http.Client Function() _http;
  final DateTime Function() _now;

  static const String _accountKey = 'gmail_sync_account';
  static const String _watermarkKey = 'gmail_sync_watermark_ms';
  static const String _lastRunKey = 'gmail_sync_last_run_ms';
  static const String _seenKey = 'gmail_sync_seen_ids';

  /// How far back the first sync after connecting reaches.
  static const Duration initialLookback = Duration(days: 30);

  /// How much already-read mail each later sync re-reads: emails can land
  /// late, and Gmail's `after:` is coarse.
  static const Duration overlap = Duration(days: 2);

  /// Home starts a sync only if the last one is older than this.
  static const Duration minInterval = Duration(minutes: 15);

  /// Cap on emails read in one sync, so a first sync on a busy mailbox
  /// can't run unbounded.
  static const int maxPerSync = 500;

  /// Message ids already read, remembered so the overlap is cheap.
  static const int _seenCap = 2000;

  /// The Gmail search: mail from a known bank domain, newer than [after].
  /// Gmail matches a bare domain in `from:` against the sender's domain;
  /// which mailbox it came from is checked afterwards by the parser.
  static String buildQuery(DateTime after) =>
      'from:(${EmailAlertParser.searchDomains.join(' OR ')}) '
      'after:${after.millisecondsSinceEpoch ~/ 1000}';

  /// The connected mailbox, or null when not connected. Read from storage
  /// every time, so it is right in any isolate (the SMS receiver runs in a
  /// background one).
  static Future<String?> connectedAccount() async =>
      (await SharedPreferences.getInstance()).getString(_accountKey);

  static Future<DateTime?> lastSync() async {
    final ms = (await SharedPreferences.getInstance()).getInt(_lastRunKey);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Ask for Gmail access (Google's account picker and consent screen),
  /// remember the mailbox, and run the first sync. Throws when the person
  /// cancels or Google refuses — the caller says so. [onAuthorized] runs
  /// once Google's screens are gone and the first read begins, for a caller
  /// with no card of its own to show progress on (Home's HDFC note).
  Future<GmailSyncResult> connect({VoidCallback? onAuthorized}) async {
    final token = await _auth.interactiveToken();
    final client = _http();
    try {
      final email = await GmailClient(client, token).profileEmail();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_accountKey, email ?? '');
      await prefs.remove(_watermarkKey);
      await prefs.remove(_seenKey);
    } finally {
      client.close();
    }
    onAuthorized?.call();
    return sync();
  }

  /// Stop reading Gmail: withdraw the access at Google and forget the
  /// mailbox. Transactions already read stay, like SMS rows do when SMS
  /// access is turned off.
  Future<void> disconnect() async {
    try {
      final token = await _auth.silentToken();
      if (token != null) {
        await _auth.revoke(token);
        await _auth.forgetToken(token);
      }
    } catch (e) {
      debugPrint('GmailSync: revoke failed: $e');
    }
    final prefs = await SharedPreferences.getInstance();
    for (final key in [_accountKey, _watermarkKey, _lastRunKey, _seenKey]) {
      await prefs.remove(key);
    }
  }

  /// [sync], but only when connected and the last sync is older than
  /// [minInterval]. For Home.
  Future<GmailSyncResult?> syncIfDue() async {
    if (await connectedAccount() == null) return null;
    final last = await lastSync();
    if (last != null && _now().difference(last) < minInterval) return null;
    return sync();
  }

  bool _running = false;

  /// Read new bank alert emails into transactions.
  Future<GmailSyncResult> sync() async {
    if (await connectedAccount() == null) {
      return const GmailSyncResult.failed(GmailSyncProblem.notConnected);
    }
    if (_running) return const GmailSyncResult();
    _running = true;
    try {
      return await _syncOnce(retryOnExpiry: true);
    } finally {
      _running = false;
    }
  }

  Future<GmailSyncResult> _syncOnce({required bool retryOnExpiry}) async {
    final String? token;
    try {
      token = await _auth.silentToken();
    } catch (e) {
      debugPrint('GmailSync: silent authorization failed: $e');
      return const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    }
    if (token == null) {
      return const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    }

    final prefs = await SharedPreferences.getInstance();
    final now = _now();
    final watermarkMs = prefs.getInt(_watermarkKey);
    final after = watermarkMs == null
        ? now.subtract(initialLookback)
        : DateTime.fromMillisecondsSinceEpoch(watermarkMs).subtract(overlap);
    final seen = (prefs.getStringList(_seenKey) ?? const <String>[]).toSet();

    final client = _http();
    var added = 0;
    var read = 0;
    var alreadyFromSms = 0;
    var newest = watermarkMs ?? 0;
    final newlySeen = <String>[];
    try {
      final gmail = GmailClient(client, token);
      final ids = <String>[];
      String? page;
      do {
        final result =
            await gmail.listIds(buildQuery(after), pageToken: page);
        ids.addAll(result.ids.where((id) => !seen.contains(id)));
        page = result.nextPage;
      } while (page != null && ids.length < maxPerSync);

      // Oldest first, so a sync cut short still moves the watermark forward
      // over everything it did read.
      for (final id in ids.take(maxPerSync).toList().reversed) {
        final alert = await gmail.getAlert(id);
        read++;
        newlySeen.add(id);
        if (alert == null) continue;
        final at = alert.receivedAt.millisecondsSinceEpoch;
        if (at > newest) newest = at;
        switch (await _store(alert)) {
          case _Stored.added:
            added++;
          case _Stored.alreadyFromSms:
            alreadyFromSms++;
          case _Stored.skipped:
            break;
        }
      }
    } on GmailAuthExpired {
      await _auth.forgetToken(token);
      if (retryOnExpiry) return _syncOnce(retryOnExpiry: false);
      return const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
    } catch (e) {
      debugPrint('GmailSync: $e');
      await _remember(prefs, seen, newlySeen, newest);
      if (added > 0) notifyAppDataChanged();
      return GmailSyncResult(
          added: added,
          read: read,
          alreadyFromSms: alreadyFromSms,
          problem: GmailSyncProblem.network);
    } finally {
      client.close();
    }

    await _remember(prefs, seen, newlySeen, newest);
    await prefs.setInt(_lastRunKey, now.millisecondsSinceEpoch);
    if (added > 0) notifyAppDataChanged();
    return GmailSyncResult(
        added: added, read: read, alreadyFromSms: alreadyFromSms);
  }

  Future<void> _remember(SharedPreferences prefs, Set<String> seen,
      List<String> newlySeen, int newest) async {
    final all = [...seen, ...newlySeen];
    final kept =
        all.length > _seenCap ? all.sublist(all.length - _seenCap) : all;
    await prefs.setStringList(_seenKey, kept);
    if (newest > 0) await prefs.setInt(_watermarkKey, newest);
  }

  /// Parse one email and store it the way an SMS is stored: the user's
  /// mutes, payee aliases, direction overrides and rules all apply, a
  /// deleted row stays deleted, and the same payment already stored from
  /// its SMS is not added twice.
  Future<_Stored> _store(EmailAlert alert) async {
    final result = EmailAlertParser.parse(alert);
    var txn = result.transaction;
    if (txn == null) return _Stored.skipped;

    if (await _db.isMessageMuted(txn.sender, txn.message)) {
      return _Stored.skipped;
    }
    txn = await _db.applyPayeeAlias(txn);
    txn = SmsParserService.classifyFromMerchantName(txn);
    txn = await _db.applyTypeOverride(txn);
    txn = txn.withFingerprint();

    if (await _db.transactionExists(txn.message, txn.detectedAt,
        fingerprint: txn.fingerprint)) {
      return _Stored.skipped;
    }
    if (await _db.hasChannelTwin(
      type: txn.type,
      amount: txn.amount,
      at: txn.detectedAt,
      incomingIsEmail: true,
      upiRef: result.upiRef,
      accountInfo: txn.accountInfo,
    )) {
      return _Stored.alreadyFromSms;
    }

    final rule = await _db.findMatchingRule(txn.merchantName, txn.type);
    if (rule != null) {
      txn = txn.copyWith(
          category: rule.category, notes: rule.notes, isClassified: true);
    }
    await _db.insertTransaction(txn);
    return _Stored.added;
  }

  /// For the SMS pipeline: whether this SMS's payment is already stored
  /// from its email. Only asks the database when Gmail is connected, so
  /// nothing changes for anyone who never connects it.
  static Future<bool> smsHasEmailTwin(
    DatabaseService db,
    TransactionModel sms,
  ) async {
    if (await connectedAccount() == null) return false;
    final ref = RegExp(r'(?<!\d)\d{12}(?!\d)').firstMatch(sms.message);
    return db.hasChannelTwin(
      type: sms.type,
      amount: sms.amount,
      at: sms.detectedAt,
      incomingIsEmail: false,
      upiRef: ref?.group(0),
      accountInfo: sms.accountInfo,
    );
  }
}

/// What happened to one email in [GmailSyncService._store].
enum _Stored { added, alreadyFromSms, skipped }
