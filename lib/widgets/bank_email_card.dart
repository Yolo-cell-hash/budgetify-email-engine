import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../l10n/money.dart';
import '../providers/theme_provider.dart';
import '../services/drive_backup_service.dart';
import '../services/gmail_sync_service.dart';
import 'app_dialog.dart';
import 'app_toast.dart';
import 'sheet_insets.dart';

/// Settings → Automatic Scanning: read bank alert emails from Gmail.
///
/// Three states — not connected (a pitch and Connect), connected (the
/// mailbox, when it was last read, Read now and Disconnect) and needing
/// Google again (Reconnect). Connecting always goes through
/// [showGmailDisclosureSheet] first: Google's own screen says the app may
/// "read your email", so the app says plainly beforehand what it actually
/// reads and that nothing leaves the phone.
class BankEmailCard extends StatefulWidget {
  const BankEmailCard({super.key, this.service});

  /// The sync service; the app-wide one unless a test passes its own.
  final GmailSyncService? service;

  @override
  State<BankEmailCard> createState() => _BankEmailCardState();
}

class _BankEmailCardState extends State<BankEmailCard> {
  GmailSyncService get _sync => widget.service ?? GmailSyncService.instance;

  String? _account;
  DateTime? _lastRead;
  bool _needsReconnect = false;
  bool _busy = false;

  /// What the card says while a read runs: a first read covers
  /// [GmailSyncService.initialLookback] of mail and takes up to a minute,
  /// which a bare spinner made look stuck.
  String? _readingNote;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final account = await GmailSyncService.connectedAccount();
    final last = await GmailSyncService.lastSync();
    // A lapse a background read found: its notice sends the person here,
    // so the card must offer Reconnect without a read of its own first.
    final lapsed = await GmailSyncService.needsReconnect();
    if (!mounted) return;
    setState(() {
      _account = account;
      _lastRead = last;
      _needsReconnect = lapsed;
    });
  }

  Future<void> _run(Future<GmailSyncResult> Function() action) async {
    final l10nNow = context.l10nRead;
    setState(() {
      _busy = true;
      _readingNote = _lastRead == null
          ? l10nNow.bankEmailReadingFirst(
              GmailSyncService.initialLookback.inDays)
          : l10nNow.bankEmailReading;
    });
    GmailSyncResult? result;
    try {
      result = await action();
    } catch (_) {
      // Cancelled at Google's screen, or Google refused the app.
      if (mounted) {
        showAppToast(context,
            message: context.l10nRead.bankEmailConnectFailed,
            type: AppToastType.error);
      }
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _readingNote = null;
      _needsReconnect = result?.problem == GmailSyncProblem.needsReconnect;
    });
    if (result == null) return;
    // Reconnect and not-connected need no toast: the card itself now says so.
    showGmailResultToast(context, result);
  }

  Future<void> _connect() async {
    if (!await showGmailDisclosureSheet(context)) return;
    if (!mounted) return;
    await _run(_sync.connect);
  }

  Future<void> _disconnect() async {
    // Google keeps one grant per app: withdrawing Gmail's withdraws
    // Drive's too, so automatic backup would pause with it.
    final driveToo = await DriveBackupService.isEnabled();
    if (!mounted) return;
    final l10n = context.l10nRead;
    final ok = await showAppDialog<bool>(
      context,
      builder: (ctx) => AppDialog(
        icon: Icons.link_off_rounded,
        title: l10n.gmailDisconnectTitle,
        subtitle: driveToo
            ? '${l10n.gmailDisconnectBody} ${l10n.gmailDisconnectDriveToo}'
            : l10n.gmailDisconnectBody,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.commonCancel),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.bankEmailDisconnect),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    await _sync.disconnect();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _needsReconnect = false;
    });
    await _load();
  }

  String _lastReadLabel() {
    final l10n = context.l10n;
    final last = _lastRead;
    if (last == null) return '';
    final ago = DateTime.now().difference(last);
    if (ago.inMinutes < 1) return l10n.bankEmailReadJustNow;
    if (ago.inHours < 1) return l10n.bankEmailReadMinutesAgo(ago.inMinutes);
    if (ago.inDays < 1) return l10n.bankEmailReadHoursAgo(ago.inHours);
    return l10n.bankEmailReadDaysAgo(ago.inDays);
  }

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final l10n = context.l10n;
    final connected = _account != null;
    // Sized like the list rows around it (Material 3 ListTile: bodyLarge
    // title, 14 pt supporting text).
    final subtle = TextStyle(color: colors.textSecondary, fontSize: 14);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.mark_email_read_outlined, color: colors.brandAccent),
              const SizedBox(width: 14),
              Expanded(
                child: Text(l10n.bankEmailTitle,
                    style: Theme.of(context)
                        .textTheme
                        .bodyLarge
                        ?.copyWith(color: colors.text)),
              ),
              if (_busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (!connected) ...[
            // Rupee books read Indian banks; dollar books, US banks.
            Text(
                Money.indiaFeatures
                    ? l10n.bankEmailPitch
                    : l10n.bankEmailPitchUs,
                style: subtle),
            const SizedBox(height: 4),
            Text(
                Money.indiaFeatures
                    ? l10n.bankEmailBanks
                    : l10n.bankEmailBanksUs,
                style: subtle),
          ] else ...[
            Text(
              l10n.bankEmailConnectedAs(
                  _account!.isEmpty ? 'Gmail' : _account!),
              style: subtle,
            ),
            if (_lastRead != null) Text(_lastReadLabel(), style: subtle),
            if (_needsReconnect) ...[
              const SizedBox(height: 6),
              Text(l10n.bankEmailReconnectNeeded,
                  style: TextStyle(color: colors.warning, fontSize: 14)),
            ],
          ],
          if (_readingNote != null) ...[
            const SizedBox(height: 6),
            Text(_readingNote!,
                key: const ValueKey('gmail-reading-note'),
                style: TextStyle(color: colors.brandAccent, fontSize: 14)),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              if (!connected)
                ElevatedButton.icon(
                  key: const ValueKey('gmail-connect'),
                  onPressed: _busy ? null : _connect,
                  icon: const Icon(Icons.link_rounded, size: 18),
                  label: Text(l10n.bankEmailConnect),
                )
              else ...[
                if (_needsReconnect)
                  ElevatedButton(
                    key: const ValueKey('gmail-reconnect'),
                    onPressed: _busy ? null : () => _run(_sync.connect),
                    child: Text(l10n.bankEmailReconnect),
                  )
                else
                  OutlinedButton(
                    key: const ValueKey('gmail-read-now'),
                    onPressed: _busy ? null : () => _run(_sync.sync),
                    child: Text(l10n.bankEmailReadNow),
                  ),
                TextButton(
                  key: const ValueKey('gmail-disconnect'),
                  onPressed: _busy ? null : _disconnect,
                  // An explicit colour overrides the disabled one, so dim
                  // it by hand while a read runs.
                  child: Text(l10n.bankEmailDisconnect,
                      style: TextStyle(
                          color: _busy
                              ? colors.textTertiary
                              : colors.textSecondary)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// The toast after a read: what it found, or that the phone is offline.
/// Silent when Google needs the person again or nothing is connected — the
/// Settings card shows those itself, and Home's HDFC note never meets them
/// (it has just connected).
void showGmailResultToast(BuildContext context, GmailSyncResult result) {
  final l10n = context.l10nRead;
  switch (result.problem) {
    case null:
      showAppToast(context,
          message: result.added > 0
              ? l10n.bankEmailAdded(result.added)
              : result.alreadyTracked > 0
                  ? l10n.bankEmailAlreadyTracked(result.alreadyTracked)
                  : l10n.bankEmailNothingNew,
          type: result.added > 0 ? AppToastType.success : AppToastType.info);
    case GmailSyncProblem.network:
      showAppToast(context,
          message: l10n.bankEmailOffline, type: AppToastType.error);
    case GmailSyncProblem.needsReconnect:
    case GmailSyncProblem.notConnected:
      break;
  }
}

/// Connect Gmail from somewhere other than the Settings card (Home's HDFC
/// note): the same disclosure first, then Google's screens, then toasts in
/// place of the card's own progress line — one when the first read starts
/// (it can take a minute), one with what it found. Rows land on Home
/// through notifyAppDataChanged, like any read.
Future<void> connectGmailWithToasts(BuildContext context,
    {GmailSyncService? service}) async {
  final sync = service ?? GmailSyncService.instance;
  if (!await showGmailDisclosureSheet(context)) return;
  if (!context.mounted) return;
  final GmailSyncResult result;
  try {
    result = await sync.connect(onAuthorized: () {
      if (!context.mounted) return;
      showAppToast(context,
          message: context.l10nRead
              .bankEmailReadingFirst(GmailSyncService.initialLookback.inDays),
          type: AppToastType.info);
    });
  } catch (_) {
    // Cancelled at Google's screen, or Google refused the app.
    if (context.mounted) {
      showAppToast(context,
          message: context.l10nRead.bankEmailConnectFailed,
          type: AppToastType.error);
    }
    return;
  }
  if (context.mounted) showGmailResultToast(context, result);
}

/// The disclosure shown before Google's own consent screen: why the app
/// wants Gmail, exactly what it reads, that nothing leaves the phone, and
/// that Google's screen will word it more broadly. True to go on.
Future<bool> showGmailDisclosureSheet(BuildContext context) async {
  final go = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: AppColors.of(context).surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => const _GmailDisclosureSheet(),
  );
  return go == true;
}

class _GmailDisclosureSheet extends StatelessWidget {
  const _GmailDisclosureSheet();

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final l10n = context.l10n;
    Widget point(IconData icon, String text, {bool strong = false}) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: colors.brandAccent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(text,
                    style: TextStyle(
                        fontSize: 14,
                        height: 1.4,
                        fontWeight: strong ? FontWeight.w600 : FontWeight.w400,
                        color: strong ? colors.text : colors.textSecondary)),
              ),
            ],
          ),
        );
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 18,
        bottom: sheetBottomInset(context) + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.gmailDisclosureTitle,
              style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: colors.text)),
          const SizedBox(height: 12),
          point(
              Icons.mail_outline_rounded,
              Money.indiaFeatures
                  ? l10n.bankEmailPitch
                  : l10n.bankEmailPitchUs),
          point(Icons.search_rounded, l10n.gmailDisclosureWhat),
          point(Icons.lock_outline_rounded, l10n.gmailDisclosureNever,
              strong: true),
          point(Icons.info_outline_rounded, l10n.gmailDisclosureGoogle),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              key: const ValueKey('gmail-disclosure-continue'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.gmailDisclosureContinue),
            ),
          ),
          Center(
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.notNow,
                  style: TextStyle(color: colors.textSecondary)),
            ),
          ),
        ],
      ),
    );
  }
}
