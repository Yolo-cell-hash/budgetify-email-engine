import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/money.dart';
import 'database_service.dart';
import 'gmail_sync_service.dart';

/// Whether Home owes this person the one-time HDFC note: from 1 January
/// 2027 HDFC Bank stops texting UPI payments of ₹500 or less, but still
/// emails every one, so connecting Gmail keeps them in the books.
///
/// Due for someone it matters to, once: Indian books, Gmail not connected
/// yet, and an HDFC SMS among their transactions of the last
/// [recentWindow] (an old HDFC account they have since left doesn't count).
/// Once shown it never comes back, whatever the answer — the offer stands
/// in Settings → Automatic Scanning → Bank alert emails.
class HdfcEmailNote {
  HdfcEmailNote._();

  static const String shownKey = 'hdfc_email_note_shown';

  /// How far back an HDFC SMS still makes someone an HDFC customer.
  static const Duration recentWindow = Duration(days: 90);

  static Future<bool> isDue({DatabaseService? db, DateTime? now}) async {
    if (!Money.indiaFeatures) return false;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(shownKey) ?? false) return false;
    if (await GmailSyncService.connectedAccount() != null) return false;
    final since = (now ?? DateTime.now()).subtract(recentWindow);
    return (db ?? DatabaseService()).hasRecentSmsFrom('HDFC', since: since);
  }

  /// Recorded as the note goes up, not when it is answered: an app killed
  /// with the sheet open has still shown it.
  static Future<void> markShown() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(shownKey, true);
  }
}
