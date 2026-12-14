import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/money.dart';
import '../models/transaction_model.dart';
import 'app_events.dart';
import 'database_service.dart';
import 'drive_backup_service.dart';
import 'email_alert_parser.dart';
import 'gmail_client.dart';
import 'sms_parser_service.dart';
import 'transaction_reconciler.dart';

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
  /// from its SMS or an app alert. On a first connect this is usually most
  /// of them, and "nothing new" would read as if the emails had not been
  /// understood.
  final int alreadyTracked;

  final GmailSyncProblem? problem;

  /// The rows stored, ids set, oldest first — what a background read
  /// notifies about. [added] counts the same rows.
  final List<TransactionModel> rows;

  const GmailSyncResult({
    this.added = 0,
    this.read = 0,
    this.alreadyTracked = 0,
    this.problem,
    this.rows = const [],
  });

  const GmailSyncResult.failed(GmailSyncProblem this.problem)
      : added = 0,
        read = 0,
        alreadyTracked = 0,
        rows = const [];

  bool get ok => problem == null;
}

/// Reads bank alert emails from the connected Gmail account into
/// transactions — the channel that still carries UPI payments of ₹500 or
/// less after HDFC stops sending SMS for them (1 Jan 2027). For dollar books
/// it reads US banks' purchase alerts instead: which banks are searched
/// follows the books' currency (EmailAlertParser.searchDomainsFor).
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
/// When: on demand (Settings → Read now), right after connecting, whenever
/// Home loads, and every half hour in the background while a mailbox is
/// connected (BackgroundService.gmailSyncTaskName) — each skipped when the
/// last sync is younger than [minInterval]. A background read that stores
/// anything notifies about it the way the SMS scan does.
///
/// Nothing is lost to an older reader. A bank email no template fits yet is
/// kept (by id) and read again when an update changes
/// [EmailAlertParser.signature]; a bank an update adds has its mail read
/// back to the start of this mailbox's window, not just from the last sync.
/// From 1 Jan 2027 banks start emailing shapes nobody has seen, and their
/// templates can only follow.
class GmailSyncService {
  GmailSyncService({
    GmailAuthorizer? authorizer,
    DatabaseService? db,
    http.Client Function()? httpClient,
    DateTime Function()? now,
    EmailAlertResult Function(EmailAlert alert)? parse,
    String? readerSignature,
    List<String>? searchDomains,
  })  : _auth = authorizer ?? GoogleGmailAuthorizer(),
        _db = db ?? DatabaseService(),
        _http = httpClient ?? http.Client.new,
        _now = now ?? DateTime.now,
        _parse = parse ?? EmailAlertParser.parse,
        _signature = readerSignature ?? EmailAlertParser.signature,
        _domainsOverride = searchDomains;

  static final GmailSyncService instance = GmailSyncService();

  /// Told when a mailbox is connected (true) or disconnected (false), so the
  /// periodic background read runs only while there is a mailbox to read.
  /// BackgroundService sets it when the app starts; left unset (tests, the
  /// background isolate) nothing is scheduled. Failing to schedule never
  /// fails a connect: the next app start schedules again.
  static Future<void> Function(bool connected)? onConnectionChanged;

  static Future<void> _connectionChanged(bool connected) async {
    try {
      await onConnectionChanged?.call(connected);
    } catch (e) {
      debugPrint('GmailSync: could not (un)schedule background reads: $e');
    }
  }

  final GmailAuthorizer _auth;
  final DatabaseService _db;
  final http.Client Function() _http;
  final DateTime Function() _now;

  /// The reader: [EmailAlertParser] in the app; replaceable in tests, which
  /// need a reader that learns something between two syncs.
  final EmailAlertResult Function(EmailAlert alert) _parse;
  final String _signature;

  /// The bank domains to search, for tests; otherwise those of the banks
  /// read for the books' currency, worked out at each sync
  /// ([EmailAlertParser.searchDomainsFor]) so a change of currency is
  /// followed without a restart.
  final List<String>? _domainsOverride;

  static const String _accountKey = 'gmail_sync_account';
  static const String _watermarkKey = 'gmail_sync_watermark_ms';
  static const String _lastRunKey = 'gmail_sync_last_run_ms';
  static const String _seenKey = 'gmail_sync_seen_ids';

  /// Bank emails kept for a later reader, as "id|signature": from a bank's
  /// alert mailbox, but no template of the reader with that signature fitted.
  static const String _unreadKey = 'gmail_sync_unread';

  /// The bank domains whose mail since [_sinceKey] has all been listed. A
  /// domain an update adds is missing here, and its mail is read back.
  static const String _domainsKey = 'gmail_sync_domains';

  /// Where this mailbox's window starts: the first sync's lookback.
  static const String _sinceKey = 'gmail_sync_since_ms';

  /// Cap on kept unreadable emails; the oldest go first.
  static const int _unreadCap = 500;

  /// Set when a read found that Google wants the person again, cleared by
  /// the next read that works (or a connect / disconnect). Lets Settings
  /// show "Reconnect" for a lapse a background read found.
  static const String _needsReconnectKey = 'gmail_sync_needs_reconnect';

  /// Whether the last read found Google wanting the person again.
  static Future<bool> needsReconnect() async =>
      (await SharedPreferences.getInstance()).getBool(_needsReconnectKey) ??
      false;

  static Future<GmailSyncResult> _lapsed() async {
    await (await SharedPreferences.getInstance())
        .setBool(_needsReconnectKey, true);
    return const GmailSyncResult.failed(GmailSyncProblem.needsReconnect);
  }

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
  static String buildQuery(DateTime after, [List<String>? domains]) =>
      'from:(${(domains ?? EmailAlertParser.searchDomains).join(' OR ')}) '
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
      for (final key in [
        _watermarkKey,
        _seenKey,
        _unreadKey,
        _domainsKey,
        _sinceKey,
        _needsReconnectKey,
      ]) {
        await prefs.remove(key);
      }
    } finally {
      client.close();
    }
    await _connectionChanged(true);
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
        // Revoking withdraws the app's whole grant, Drive's share too.
        await DriveBackupService.markGrantWithdrawn();
      }
    } catch (e) {
      debugPrint('GmailSync: revoke failed: $e');
    }
    final prefs = await SharedPreferences.getInstance();
    for (final key in [
      _accountKey,
      _watermarkKey,
      _lastRunKey,
      _seenKey,
      _unreadKey,
      _domainsKey,
      _sinceKey,
      _needsReconnectKey,
    ]) {
      await prefs.remove(key);
    }
    await _connectionChanged(false);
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
      return _lapsed();
    }
    if (token == null) return _lapsed();

    // The books' currency decides which banks are read (an Indian bank's
    // rupees must never land in dollar books). The background isolate has
    // no AppPreferences, so read it from storage here, every time.
    final books = await Money.load();
    final domains = _domainsOverride ?? EmailAlertParser.searchDomainsFor(books);
    if (domains.isEmpty) return const GmailSyncResult();

    final prefs = await SharedPreferences.getInstance();
    final now = _now();
    final watermarkMs = prefs.getInt(_watermarkKey);
    var seen = (prefs.getStringList(_seenKey) ?? const <String>[]).toSet();
    var sinceMs = prefs.getInt(_sinceKey);
    if (sinceMs == null) {
      sinceMs = now.subtract(initialLookback).millisecondsSinceEpoch;
      if (watermarkMs != null) {
        // Connected before unreadable emails were kept: what earlier
        // readers skipped was forgotten. Read the window once more; rows
        // already stored are recognised and not added twice.
        seen = {};
        await prefs.remove(_seenKey);
      }
      await prefs.setInt(_sinceKey, sinceMs);
    }
    final since = DateTime.fromMillisecondsSinceEpoch(sinceMs);
    final after = watermarkMs == null
        ? since
        : DateTime.fromMillisecondsSinceEpoch(watermarkMs).subtract(overlap);
    final covered =
        (prefs.getStringList(_domainsKey) ?? const <String>[]).toSet();
    final uncovered = [
      for (final d in domains)
        if (!covered.contains(d)) d,
    ];
    final unread = _loadUnread(prefs);

    final client = _http();
    final stored = <TransactionModel>[];
    var read = 0;
    var alreadyTracked = 0;
    var newest = watermarkMs ?? 0;
    final newlySeen = <String>[];
    var domainsDone = uncovered.isEmpty;
    try {
      final gmail = GmailClient(client, token);
      // New mail first: it is what the person is waiting for.
      final fresh =
          await _listNew(gmail, buildQuery(after, domains), seen, maxPerSync);
      var budget = maxPerSync - fresh.ids.length;

      // Emails an older reader could not read, if this one is different.
      // They are in [seen] (read once already), so only this sync's own
      // new mail is left out here.
      final freshIds = fresh.ids.toSet();
      final retry = [
        for (final e in unread.entries)
          if (e.value != _signature && !freshIds.contains(e.key)) e.key,
      ].take(budget).toList();
      final taken = {...seen, ...freshIds, ...retry};
      budget -= retry.length;

      // Banks this mailbox has not been searched for since its window
      // began: added by an update, or a first read cut off at the cap.
      var backfill = <String>[];
      if (!domainsDone) {
        if (!after.isAfter(since)) {
          domainsDone = fresh.complete; // that search started at the start
        } else if (budget > 0) {
          final found =
              await _listNew(gmail, buildQuery(since, uncovered), taken, budget);
          backfill = found.ids;
          domainsDone = found.complete;
        }
      }

      // Oldest first within each list, so a sync cut short still moves the
      // watermark forward over everything it did read.
      for (final id in [
        ...fresh.ids.reversed,
        ...retry,
        ...backfill.reversed,
      ]) {
        final EmailAlert? alert;
        try {
          alert = await gmail.getAlert(id);
        } on GmailApiException catch (e) {
          // Deleted from the mailbox since it was listed or kept.
          if (e.status != 404) rethrow;
          unread.remove(id);
          continue;
        }
        read++;
        newlySeen.add(id);
        unread.remove(id);
        if (alert == null) continue;
        final at = alert.receivedAt.millisecondsSinceEpoch;
        if (at > newest) newest = at;
        // In the one queue with SMS and app alerts: each looks for the
        // others' copy of the payment before saving its own.
        switch (await TransactionReconciler.oneAtATime(
            () => _store(alert!, stored))) {
          case _Stored.added:
            break;
          case _Stored.alreadyTracked:
            alreadyTracked++;
          case _Stored.unreadable:
            unread[id] = _signature;
          case _Stored.skipped:
            break;
        }
      }
    } on GmailAuthExpired {
      await _auth.forgetToken(token);
      if (retryOnExpiry) return _syncOnce(retryOnExpiry: false);
      return _lapsed();
    } catch (e) {
      debugPrint('GmailSync: $e');
      await _remember(prefs, seen, newlySeen, newest, unread);
      if (stored.isNotEmpty) notifyAppDataChanged();
      return GmailSyncResult(
          added: stored.length,
          read: read,
          alreadyTracked: alreadyTracked,
          problem: GmailSyncProblem.network,
          rows: stored);
    } finally {
      client.close();
    }

    await _remember(prefs, seen, newlySeen, newest, unread);
    if (domainsDone) await prefs.setStringList(_domainsKey, domains);
    await prefs.setInt(_lastRunKey, now.millisecondsSinceEpoch);
    await prefs.remove(_needsReconnectKey);
    if (stored.isNotEmpty) notifyAppDataChanged();
    return GmailSyncResult(
        added: stored.length,
        read: read,
        alreadyTracked: alreadyTracked,
        rows: stored);
  }

  /// Ids [query] finds that are not in [skip], newest first, at most
  /// [limit]. [complete] when nothing it found was left out.
  Future<({List<String> ids, bool complete})> _listNew(
    GmailClient gmail,
    String query,
    Set<String> skip,
    int limit,
  ) async {
    final ids = <String>[];
    String? page;
    do {
      final result = await gmail.listIds(query, pageToken: page);
      ids.addAll(result.ids.where((id) => !skip.contains(id)));
      page = result.nextPage;
    } while (page != null && ids.length < limit);
    return (
      ids: ids.take(limit).toList(),
      complete: page == null && ids.length <= limit,
    );
  }

  /// Kept unreadable emails, id → the signature of the reader that last
  /// tried them, oldest kept first.
  static Map<String, String> _loadUnread(SharedPreferences prefs) {
    final unread = <String, String>{};
    for (final entry in prefs.getStringList(_unreadKey) ?? const <String>[]) {
      final bar = entry.indexOf('|');
      if (bar > 0) unread[entry.substring(0, bar)] = entry.substring(bar + 1);
    }
    return unread;
  }

  Future<void> _remember(SharedPreferences prefs, Set<String> seen,
      List<String> newlySeen, int newest, Map<String, String> unread) async {
    final all = [...seen, ...newlySeen];
    final kept =
        all.length > _seenCap ? all.sublist(all.length - _seenCap) : all;
    await prefs.setStringList(_seenKey, kept);
    if (newest > 0) await prefs.setInt(_watermarkKey, newest);
    final entries = [for (final e in unread.entries) '${e.key}|${e.value}'];
    await prefs.setStringList(
      _unreadKey,
      entries.length > _unreadCap
          ? entries.sublist(entries.length - _unreadCap)
          : entries,
    );
  }

  /// Parse one email and store it the way an SMS is stored: the user's
  /// mutes, payee aliases, direction overrides and rules all apply, a
  /// deleted row stays deleted, and the same payment already stored from
  /// its SMS or an app alert is not added twice. A stored row is appended to
  /// [into].
  Future<_Stored> _store(EmailAlert alert, List<TransactionModel> into) async {
    final result = _parse(alert);
    var txn = result.transaction;
    if (txn == null) {
      return result.mightReadLater ? _Stored.unreadable : _Stored.skipped;
    }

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
      return _Stored.alreadyTracked;
    }
    // Already here as an app alert ("₹250 paid to Swiggy"): the email folds
    // into that row as its SMS would, bringing the account and the reference.
    // Inert until app alerts are first switched on.
    if (await TransactionReconciler().absorbIntoNotifTwin(txn)) {
      return _Stored.alreadyTracked;
    }

    final rule = await _db.findMatchingRule(txn.merchantName, txn.type);
    if (rule != null) {
      txn = txn.copyWith(
          category: rule.category, notes: rule.notes, isClassified: true);
    }
    final id = await _db.insertTransaction(txn);
    into.add(txn.copyWith(id: id));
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
enum _Stored {
  added,

  /// The same payment is already stored, from its SMS or from an app alert.
  alreadyTracked,

  /// A bank alert no template fits yet: kept for a later reader.
  unreadable,
  skipped,
}
