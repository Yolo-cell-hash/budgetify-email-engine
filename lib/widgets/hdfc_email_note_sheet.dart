import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../providers/theme_provider.dart';
import '../services/gmail_sync_service.dart';
import '../services/hdfc_email_note.dart';
import 'bank_email_card.dart';
import 'sheet_insets.dart';

/// The one-time note for HDFC customers, on Home (HomeScreen decides when,
/// [HdfcEmailNote] decides whether): HDFC stops texting small UPI payments,
/// still emails them, and Gmail can fill the gap.
///
/// Connect Gmail goes on to the same disclosure the Settings card shows
/// before Google's screen — never straight to Google. Not now, back, or a
/// swipe down all just close it; it is recorded as shown either way and the
/// offer stays in Settings.
Future<void> showHdfcEmailNoteSheet(
  BuildContext context, {
  GmailSyncService? service,
}) async {
  await HdfcEmailNote.markShown();
  if (!context.mounted) return;
  final connect = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: AppColors.of(context).surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => const _HdfcEmailNoteSheet(),
  );
  if (connect != true || !context.mounted) return;
  await connectGmailWithToasts(context, service: service);
}

class _HdfcEmailNoteSheet extends StatelessWidget {
  const _HdfcEmailNoteSheet();

  @override
  Widget build(BuildContext context) {
    final colors = AppColors.of(context);
    final l10n = context.l10n;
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
          Row(
            children: [
              Icon(Icons.sms_failed_outlined, color: colors.brandAccent),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  l10n.hdfcNoteTitle,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: colors.text,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            l10n.hdfcNoteBody,
            style: TextStyle(
                fontSize: 14, height: 1.45, color: colors.textSecondary),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.mail_outline_rounded,
                  size: 18, color: colors.brandAccent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.hdfcNoteEmail,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                    color: colors.text,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: ElevatedButton(
              key: const ValueKey('hdfc-note-connect'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.bankEmailConnect),
            ),
          ),
          Center(
            child: TextButton(
              key: const ValueKey('hdfc-note-later'),
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.notNow,
                  style: TextStyle(color: colors.textSecondary)),
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: Text(
              l10n.hdfcNoteLater,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: colors.textTertiary),
            ),
          ),
        ],
      ),
    );
  }
}
