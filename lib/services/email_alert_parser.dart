import '../models/transaction_model.dart';
import 'sms_parser_service.dart';

/// One bank alert email, as the mail reader hands it over.
class EmailAlert {
  /// The bare sender address ("alerts@hdfcbank.bank.in"), any case.
  final String from;

  final String subject;

  /// The decoded text/html part. HDFC sends nothing else — there is no
  /// text/plain alternative to fall back on.
  final String html;

  /// When the mailbox received it, in local time. Used only when the alert
  /// itself gives no date.
  final DateTime receivedAt;

  /// The value of the Authentication-Results header that Gmail itself added
  /// (the one whose authserv-id is "mx.google.com"), or null when absent.
  /// See [EmailAlertParser.isTrusted] for why only that one counts.
  final String? authenticationResults;

  const EmailAlert({
    required this.from,
    required this.subject,
    required this.html,
    required this.receivedAt,
    this.authenticationResults,
  });
}

/// What reading one alert email produced.
class EmailAlertResult {
  /// The transaction, or null when the email is not one (or not trusted).
  final TransactionModel? transaction;

  /// The 12-digit UPI reference when the alert carries one. The same number
  /// appears in the bank's SMS for the same payment, so it is the exact key
  /// for matching an email to an SMS that already recorded it.
  final String? upiRef;

  /// Why no transaction came out, when none did — for logs and tests.
  final String? skipped;

  const EmailAlertResult._(this.transaction, this.upiRef, this.skipped);

  const EmailAlertResult.skip(String reason) : this._(null, null, reason);

  bool get isTransaction => transaction != null;

  /// Whether a later reader might read this email: it came from a bank's
  /// alert mailbox, but no template fits it yet. GmailSyncService keeps
  /// such emails and reads them again once [EmailAlertParser.signature]
  /// changes. Every other skip (an OTP, a forgery, a card-bill payment) is
  /// settled.
  bool get mightReadLater =>
      skipped == EmailAlertParser.noTemplate ||
      skipped == EmailAlertParser.noAlertText;
}

/// Reads bank alert EMAILS into transactions.
///
/// **Why email at all.** From 1 Jan 2027 HDFC stops sending SMS for UPI
/// payments of ₹500 or less, and RBI's alert rules let any bank do the same:
/// SMS is only mandatory above ₹500, while an email is mandatory for every
/// electronic transaction. The email is the one channel that stays complete.
///
/// **Why a separate reader instead of feeding emails to [SmsParserService].**
/// That was tried first, on 21 real HDFC alerts (test/fixtures/emails). The
/// SMS parser read the amount and direction right on 14 of 15, but named the
/// payee right on none: the emails say "towards VPA x (NAME)", "at MERCHANT
/// on", "Sender: NAME (VPA: …)" — sentence shapes no SMS uses. And the footer
/// every HDFC email carries ("For more details on Service charges and
/// Fees") set off the bank-fee rule, so with it left in, five payees became
/// "Bank Charges" and four transactions vanished. So this reader:
///
/// 1. accepts only a known bank's own domains, and only the mailboxes that
///    bank sends alerts from, and only when Gmail authenticated them
///    ([isTrusted]) — an email From line can be forged; a DLT SMS header
///    cannot;
/// 2. turns the HTML into text and keeps only the alert paragraph
///    ([alertText]);
/// 3. drops the emails that move no money ([_ignoreRules]);
/// 4. reads the bank's own email sentences ([_templates]);
/// 5. skips any email no template fits. Until 2026-11-29 HDFC's unknown
///    shapes went to [SmsParserService] for amount and direction; on the
///    first real sync that read "Your RTGS transfer has been completed…
///    Credited to beneficiary A/c" — money SENT — as ₹2.6 lakh of income.
///    A missed email is a gap (payments over ₹500 still arrive by SMS); a
///    wrong one is a lie. A new shape gets a template, never a guess.
///
/// The templates live here, not in `BankTemplates`, on purpose: that pack is
/// shared with SMS parsing and with the alias keys stored for SMS rows, and
/// nothing about email may change how an SMS reads.
///
/// **Rows this produces must never be re-read by [SmsParserService].** The
/// heal migrations re-parse stored SMS bodies; an email body put through
/// them would lose its payee. Email rows are marked by [senderPrefix].
class EmailAlertParser {
  /// Prefix on the stored sender of every email-sourced row:
  /// "EMAIL:alerts@hdfcbank.bank.in". `BankDirectory.forSender` asks
  /// [bankNameFor] which bank that is, and the prefix tells SMS-only code
  /// paths to leave the row alone.
  static const String senderPrefix = 'EMAIL:';

  /// The banks this reader knows, and how to recognise their alert mail.
  ///
  /// Trust is by DOMAIN, not by exact address: AU sent the same alerts from
  /// five different mailboxes on aubank.in (creditcard.alerts@,
  /// creditcards.alert@, aucreditcard.alerts@ …), and banks are moving to
  /// RBI's .bank.in, so each bank lists its legacy and .bank.in domains.
  /// Every one of these publishes DMARC p=reject (docs/email-alert-formats.md).
  /// A domain alone is still too wide — banks also mail job adverts, lead
  /// notices and statements from it — so each bank also says which mailboxes
  /// carry alerts. Add a bank only with real emails and templates for it.
  /// The banks read, by id. Settings names every one of them
  /// (AppStrings.bankEmailBanks); a test keeps the two in step.
  static List<String> get bankIds => [for (final b in _banks) b.id];

  /// Skip reasons for a trusted bank email this reader cannot read yet
  /// ([EmailAlertResult.mightReadLater]).
  static const String noTemplate = 'no template';
  static const String noAlertText = 'no alert text';

  /// Bump when the reader learns something its patterns don't show (a
  /// builder, [htmlToText]), so that [signature] changes with it.
  static const int _revision = 1;

  /// A fingerprint of what this reader can read: [_revision], every bank's
  /// domains and alert mailboxes, the footer, the ignore rules and every
  /// template. An update that teaches the reader a new email changes it, and
  /// GmailSyncService then reads again the bank emails it had kept for want
  /// of a template — otherwise a format first seen in January would stay
  /// unread in everyone's mailbox even after its template ships.
  static final String signature = _fnv1a([
    '$_revision',
    for (final b in _banks)
      '${b.id}|${b.domains.join(',')}|${b.alertMailbox.pattern}',
    _footer.pattern,
    for (final (reason, rule) in _ignoreRules) '$reason|${rule.pattern}',
    for (final e in _templates.entries)
      for (final t in e.value)
        '${e.key}|${t.rail}|${t.type.name}|${t.skipReason}|'
            '${t.payeeIsNarration}|${t.category}|${t.pattern.pattern}',
  ].join('\n'));

  /// 32-bit FNV-1a, as 8 hex digits: the same text gives the same value in
  /// every run and every build, which String.hashCode does not promise.
  static String _fnv1a(String s) {
    var h = 0x811c9dc5;
    for (final c in s.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  static final List<_EmailBank> _banks = [
    _EmailBank(
      id: 'HDFC',
      name: 'HDFC Bank',
      // Moved from hdfcbank.net to hdfcbank.bank.in in early 2026; mail
      // from both is still in people's inboxes.
      domains: ['hdfcbank.bank.in', 'hdfcbank.net'],
      alertMailbox: RegExp(r'^alerts$'),
    ),
    _EmailBank(
      id: 'ICICI',
      name: 'ICICI Bank',
      domains: ['icicibank.com', 'icici.bank.in'],
      // Alerts come from several mailboxes (credit_cards@, cards@, and others
      // not yet seen in a real inbox), so this lists only what to keep OUT:
      // statements and offers. A non-alert email from a kept mailbox still
      // has to match one of ICICI's exact alert sentences to count.
      alertMailbox: RegExp(
          r'^(?!e?-?statements?\b)(?!.*(?:offer|newsletter|marketing|promo))'),
    ),
    // SBI and SBI Card (a separate company, its own domain). Both file under
    // "State Bank of India", as their SMS do. Mailboxes as for ICICI: all but
    // statements and offers.
    _EmailBank(
      id: 'SBI',
      name: 'State Bank of India',
      domains: ['sbi.co.in', 'sbi.bank.in'],
      alertMailbox: RegExp(
          r'^(?!e?-?statements?\b)(?!.*(?:offer|newsletter|marketing|promo))'),
    ),
    _EmailBank(
      id: 'SBI Card',
      name: 'State Bank of India',
      domains: ['sbicard.com'],
      alertMailbox: RegExp(
          r'^(?!e?-?statements?\b)(?!.*(?:offer|newsletter|marketing|promo))'),
    ),
    _EmailBank(
      id: 'AU',
      name: 'AU Small Finance Bank',
      domains: ['aubank.in', 'au.bank.in'],
      // Every alert mailbox seen has "alert" in it; estatements@,
      // creditcard@ (applications, KYC) and intimation@ do not.
      alertMailbox: RegExp(r'alert'),
    ),
    // Saraswat Co-operative Bank: alert@saraswatbank.co.in (real emails,
    // Nov–Dec 2026). Its site already lives on saraswat.bank.in, so the
    // mail will follow. Both domains publish DMARC p=reject.
    _EmailBank(
      id: 'Saraswat',
      name: 'Saraswat Co-operative Bank',
      domains: ['saraswatbank.co.in', 'saraswat.bank.in'],
      alertMailbox: RegExp(r'alert'),
    ),
  ];

  static bool isEmailSender(String sender) =>
      sender.startsWith(senderPrefix);

  /// A sender as a person should read it. Email rows store
  /// "EMAIL:alerts@hdfcbank.bank.in" so SMS-only code can tell them apart;
  /// the prefix is plumbing and never belongs on screen. Anything else is
  /// returned unchanged.
  static String displaySender(String sender) => isEmailSender(sender)
      ? sender.substring(senderPrefix.length)
      : sender;

  /// Every domain a known bank sends alerts from — what a mailbox search
  /// for alerts is limited to (GmailSyncService).
  static List<String> get searchDomains =>
      [for (final bank in _banks) ...bank.domains];

  /// The bank an alert address belongs to: its domain is one of the bank's
  /// (or a subdomain of one) and its mailbox is one the bank sends alerts
  /// from. Null for everything else.
  static _EmailBank? _bankFor(String address) {
    final at = address.lastIndexOf('@');
    if (at <= 0) return null;
    final mailbox = address.substring(0, at);
    final domain = address.substring(at + 1);
    for (final bank in _banks) {
      final ownDomain = bank.domains
          .any((d) => domain == d || domain.endsWith('.$d'));
      if (ownDomain && bank.alertMailbox.hasMatch(mailbox)) return bank;
    }
    return null;
  }

  /// The bank's display name for a stored email sender
  /// ("EMAIL:creditcards.alert@aubank.in" → "AU Small Finance Bank"), in the
  /// same spelling `BankDirectory` uses, so email rows file under the same
  /// bank as its SMS rows. Null when the sender is not an email this reader
  /// trusts.
  static String? bankNameFor(String sender) {
    if (!isEmailSender(sender)) return null;
    return _bankFor(sender.substring(senderPrefix.length).trim().toLowerCase())
        ?.name;
  }

  /// Whether an email really came from a bank this reader knows.
  ///
  /// The address must be an alert mailbox on a known bank's domain
  /// ([_banks]), and Gmail must have checked it: [authenticationResults] has
  /// to be Gmail's own header ("mx.google.com; …") saying `dmarc=pass` for
  /// the From domain. Every bank listed publishes DMARC p=reject, so mail
  /// that only pretends to be from one fails that check and never gets this
  /// far.
  ///
  /// Only Gmail's header counts. A sender can put any Authentication-Results
  /// line of its own into a message; the mail reader must pass the one Gmail
  /// added, and this refuses anything not stamped by mx.google.com.
  static bool isTrusted(String from, String? authenticationResults) {
    final address = from.trim().toLowerCase();
    if (_bankFor(address) == null) return false;
    final results = authenticationResults?.trim();
    if (results == null ||
        !results.toLowerCase().startsWith('mx.google.com')) {
      return false;
    }
    final domain = address.substring(address.indexOf('@') + 1);
    final dmarc = RegExp(
      r'\bdmarc=pass\b[^;]*?\bheader\.from=([\w.\-]+)',
      caseSensitive: false,
    ).firstMatch(results);
    return dmarc != null && dmarc.group(1)!.toLowerCase() == domain;
  }

  /// Read one alert email.
  static EmailAlertResult parse(EmailAlert alert) {
    if (!isTrusted(alert.from, alert.authenticationResults)) {
      return const EmailAlertResult.skip('untrusted sender');
    }
    return parseText(
      from: alert.from,
      text: htmlToText(alert.html),
      receivedAt: alert.receivedAt,
    );
  }

  /// Read the text of an alert whose sender has ALREADY been checked with
  /// [isTrusted]. [text] may be the whole email as text; the alert paragraph
  /// is cut out of it here.
  static EmailAlertResult parseText({
    required String from,
    required String text,
    required DateTime receivedAt,
  }) {
    final address = from.trim().toLowerCase();
    final bank = _bankFor(address);
    if (bank == null) return const EmailAlertResult.skip('untrusted sender');

    final body = alertText(text);
    if (body.isEmpty) return const EmailAlertResult.skip(noAlertText);

    for (final (reason, rule) in _ignoreRules) {
      if (rule.hasMatch(body)) return EmailAlertResult.skip(reason);
    }

    final sender = '$senderPrefix$address';
    for (final template in _templates[bank.id] ?? const <_EmailTemplate>[]) {
      final match = template.pattern.firstMatch(body);
      if (match == null) continue;
      final skip = template.skipReason;
      if (skip != null) return EmailAlertResult.skip(skip);
      final built = template.build(match, body, sender, bank.id, receivedAt);
      if (built != null) return built;
    }

    return const EmailAlertResult.skip(noTemplate);
  }

  // ── HTML → text ─────────────────────────────────────────────────────────

  /// Plain text of an HTML email: one line per <br>, a blank line between
  /// table cells and paragraphs, entities decoded. Nothing is fetched —
  /// images and tracking pixels are dropped with the rest of the markup.
  static String htmlToText(String html) {
    var s = html
        .replaceAll(RegExp(r'<!--[\s\S]*?-->'), ' ')
        .replaceAll(
          RegExp(r'<(head|style|script|title)\b[\s\S]*?</\1\s*>',
              caseSensitive: false),
          ' ',
        )
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(
          RegExp(r'</(td|tr|p|div|table|li|h[1-6])\s*>', caseSensitive: false),
          '\n\n',
        )
        .replaceAll(RegExp(r'<[^>]*>'), ' ');
    s = _decodeEntities(s);
    final lines = s
        .split('\n')
        .map((l) => l.replaceAll(RegExp(r'[ \t\r ]+'), ' ').trim())
        .toList();
    return lines.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  static String _decodeEntities(String s) {
    const named = {
      'amp': '&',
      'lt': '<',
      'gt': '>',
      'quot': '"',
      'apos': "'",
      'nbsp': ' ',
      'copy': '©',
      'reg': '®',
      'rsquo': '’',
      'lsquo': '‘',
      'ldquo': '“',
      'rdquo': '”',
      'ndash': '–',
      'mdash': '—',
      'hellip': '…',
      'rupee': '₹',
    };
    return s.replaceAllMapped(
      RegExp(r'&(#x[0-9a-fA-F]+|#\d+|[a-zA-Z]+);'),
      (m) {
        final code = m.group(1)!;
        if (code.startsWith('#x') || code.startsWith('#X')) {
          final v = int.tryParse(code.substring(2), radix: 16);
          return v == null ? m.group(0)! : String.fromCharCode(v);
        }
        if (code.startsWith('#')) {
          final v = int.tryParse(code.substring(1));
          return v == null ? m.group(0)! : String.fromCharCode(v);
        }
        return named[code.toLowerCase()] ?? m.group(0)!;
      },
    );
  }

  // ── The alert paragraph ─────────────────────────────────────────────────

  /// Where the bank's footer starts. Everything from here on is boilerplate
  /// the bank attaches to every email — and the first of these is exactly
  /// the line that made the SMS parser file payees as "Bank Charges".
  static final RegExp _footer = RegExp(
    r'For more details on Service charges|©|\(c\)\s*HDFC Bank'
    // Saraswat's sign-off, before its helpdesk number.
    r'|We advise that you keep this email',
    caseSensitive: false,
  );

  /// The alert itself, on one line: from the greeting ("Dear Customer,",
  /// "Dear Cardholder,", "Dear JAY RAJESH KEER,") to the footer, whitespace
  /// collapsed. Works on [htmlToText] output and on already-flat text.
  static String alertText(String text) {
    var body = text;
    final start = RegExp(r'\bDear\b').firstMatch(body);
    if (start != null) body = body.substring(start.start);
    final end = _footer.firstMatch(body);
    if (end != null) body = body.substring(0, end.start);
    return body.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  // ── Emails that move no money ───────────────────────────────────────────

  /// Checked before any template. Each one is a real HDFC email that names
  /// an amount without that amount leaving or reaching the account.
  static final List<(String, RegExp)> _ignoreRules = [
    // "823354 is the OTP for the transaction of INR 269.00 at …" — the
    // purchase itself arrives as its own email.
    // Only the code itself: "<code> is the OTP for …" / "your OTP is …".
    // Banks' safety footers say "NEVER SHARE your … PIN, OTP …" on real
    // payment alerts (ICICI's debit-card email), so the bare word is not
    // enough.
    (
      'otp',
      RegExp(r'\b\d{4,8} is (?:the|your) OTP\b|\byour OTP is\b',
          caseSensitive: false),
    ),
    // "a transaction using your … Debit Card … could not be completed",
    // "the transaction of Rs. 2369.14 … has declined",
    // "a transaction of Rs. 204.00 … was declined at SWIGGY".
    (
      'failed payment',
      RegExp(r'could not be completed|\bdeclined\b', caseSensitive: false),
    ),
    // "Your Auto-Pay instalment for Recurring Deposit … has failed".
    ('failed payment', RegExp(r'\bhas failed\b', caseSensitive: false)),
    // "Your monthly instalment of INR 2500.00 … is due on 29-JAN-26."
    ('reminder', RegExp(r'\bis due on\b', caseSensitive: false)),
    // The forex markup notice: "Your HDFC Bank Debit Card ending in XX7531
    // was used for an international purchase of INR 474.39 …". It is a
    // SECOND email about a purchase that already had its own alert ("Rs.474.39
    // debited via Debit Card **7531"); reading it would count the spend twice.
    (
      'repeat notice',
      RegExp(r'was used for an international purchase', caseSensitive: false),
    ),
  ];

  // ── HDFC's email sentences ──────────────────────────────────────────────

  static const String _amt = r'(?:Rs\.?|INR)\s*(?:INR\s*)?(?<amount>[\d,]+(?:\.\d+)?)';

  /// ICICI writes dates two ways: "Dec 06, 2026" and "06-Dec-26".
  static const String _iciciDate =
      r'(?<date>[A-Za-z]{3,9} \d{1,2},? \d{4}|\d{1,2}-[A-Za-z]{3}-\d{2,4})';

  /// Per-bank email templates, tried in order on the one-line alert text.
  /// Each comes from a real email in test/fixtures/emails/hdfc_alerts.json,
  /// except those marked PUBLIC: HDFC shapes the developer's mailbox has
  /// never received, taken from github.com/akhilnarang/bank-email-parser
  /// (MIT; its samples are anonymised real alerts) and pinned by
  /// hdfc_public_alerts.json. A real email of each should replace its
  /// sample when one turns up.
  /// Named groups: amount, acct, payee, vpa, date, time, ref.
  static final Map<String, List<_EmailTemplate>> _templates = {
    'HDFC': [
      // "Rs.20.00 is debited from your account ending 9463 towards VPA
      //  **************0425@yesbankltd (INSTANT RETAIL INDIA LIMITED) on
      //  26-10-26. UPI transaction reference no.: 131869869521."
      _EmailTemplate(
        'UPI debit',
        TransactionType.debit,
        '$_amt is debited from your account ending X*(?<acct>\\d{4}) '
            r'towards VPA (?<vpa>\S+) \((?<payee>[^)]*)\) on (?<date>\d{2}-\d{2}-\d{2})'
            r'.*?reference no\.?:?\s*(?<ref>\d{12})',
      ),
      // Template in use until early 2026, from alerts@hdfcbank.net:
      // "Rs.580.00 has been debited from account 9463 to VPA
      //  vyapar.171813587894@hdfcbank SWAD SURUCHI RESTAURANT on 23-03-26.
      //  Your UPI transaction reference number is 120478241050."
      _EmailTemplate(
        'UPI debit',
        TransactionType.debit,
        '$_amt has been debited from account X*(?<acct>\\d{4}) '
            r'to VPA (?<vpa>\S+)(?: (?<payee>.+?))? on (?<date>\d{2}-\d{2}-\d{2})'
            r'.*?reference number is (?<ref>\d{12})',
      ),
      // "Rs.78.00 has been successfully credited to your HDFC Bank account
      //  ending in 9463. Transaction Details: a. Date: 24-11-26 b. Sender:
      //  ANIL KUMAR SHAH (VPA: ******5209@upi) c. UPI Reference No.:
      //  123609948435" — the sender's VPA digits must not be read as the
      //  account, which is what the SMS parser did (XX5209).
      _EmailTemplate(
        'UPI credit',
        TransactionType.credit,
        '$_amt has been successfully credited to your HDFC Bank account '
            r'ending in X*(?<acct>\d{4})\..*?Date: (?<date>\d{2}-\d{2}-\d{2})'
            r'.*?Sender: (?<payee>.+?) \(VPA: (?<vpa>[^)\s]+)\)'
            r'.*?Reference No\.?:?\s*(?<ref>\d{12})',
      ),
      // Until early 2026: "Rs. 1180.36 is successfully credited to your
      // account **9463 by VPA phonepemerchant@yesbank PhonePe on 09-01-26.
      // Your UPI transaction reference number is 600925325419."
      _EmailTemplate(
        'UPI credit',
        TransactionType.credit,
        '$_amt is successfully credited to your account \\**(?<acct>\\d{4}) '
            r'by VPA (?<vpa>\S+)(?: (?<payee>.+?))? on (?<date>\d{2}-\d{2}-\d{2})'
            r'.*?reference number is (?<ref>\d{12})',
      ),
      // PUBLIC. UPI paid from a RuPay credit card:
      // "Rs.500.00 has been debited from your HDFC Bank RuPay Credit Card
      //  XX1234 to merchant@upi Sample Store on 15-01-26." and, with no name
      // on file, "… Credit Card ending 1234 to VPA merchant@upi on 15-01-26."
      _EmailTemplate(
        'RuPay card UPI',
        TransactionType.debit,
        '$_amt has been debited from your HDFC Bank RuPay Credit Card '
            r'(?:ending )?X*(?<acct>\d{4}) to (?:VPA )?(?<vpa>[^\s@]+@\S+)'
            r'(?: (?<payee>.+?))? on (?<date>\d{2}-\d{2}-\d{2,4})',
      ),
      // PUBLIC. "INR 10,000.00 has been debited from your account ending
      //  xxxxxxxxxx1234 on 15-01-26 and credited to the account ending
      //  xxxxxxxxxx5678 via IMPS." The second account is the payee's.
      _EmailTemplate(
        'IMPS',
        TransactionType.debit,
        '$_amt has been debited from your account ending X*(?<acct>\\d{4}) '
            r'on (?<date>\d{2}-\d{2}-\d{2,4}) and credited to the account '
            r'ending X*(?<benef>\d{4}) via IMPS',
        payeeFrom: (m) => 'IMPS to A/c XX${m.namedGroup('benef')}',
      ),
      // PUBLIC. Net-banking payments to a saved payee, with and without the
      // rail named: "Rs. 1234.56 has been deducted from your HDFC Bank
      // account ending in XX0000 for a transfer to payee Sample Payee via
      // NEFT using HDFC Bank Online Banking." / "… from your Account No.
      // ending in XX0000 for a Transfer to payee Sample Payee via HDFC Bank
      // Online Banking."
      _EmailTemplate(
        'Transfer',
        TransactionType.debit,
        '$_amt has been deducted from your (?:HDFC Bank account|Account No\\.?) '
            r'ending in X*(?<acct>\d{4}) for a transfer to payee (?<payee>.+?) '
            r'(?:via (?:NEFT|IMPS|RTGS) using|via) HDFC Bank',
      ),
      // "You have successfully initiated RTGS transaction of Rs. 260000 from
      //  your HDFC Bank A/c XX9463 for a transfer to payee Jay BOI using HDFC
      //  Bank Online Banking." The first of the two emails HDFC sends for a
      // transfer, and the one recorded: it names the user's account and the
      // payee.
      _EmailTemplate(
        'Transfer',
        TransactionType.debit,
        r'initiated (?:an? )?(?:RTGS|NEFT|IMPS) transaction of '
            '$_amt from your HDFC Bank A/c X*(?<acct>\\d{4}) '
            r'for a transfer to payee (?<payee>.+?) using',
      ),
      // "Your RTGS transfer has been completed successfully. … Credited to
      //  beneficiary A/c ending: XX7848 …" — the SECOND email about the same
      // transfer, naming only the beneficiary's account. It was read as the
      // transfer until 2026-12-02 (and, before 2026-11-29, as ₹2.6 lakh of
      // income). Recording it as well as the first would count the money
      // twice: the twin check pairs an email only with an SMS, never with
      // another email.
      _EmailTemplate.skip(
        'repeat notice',
        r'Your (?:RTGS|NEFT|IMPS) transfer has been completed successfully',
      ),
      // Salary and other credits by NEFT or fund transfer: "Rs.INR 51,577.65
      //  has been successfully added to your account ending XX9463 from NEFT
      //  Cr-ICIC0099999-ACME MANUFACTURING CO LTD-JAY RAJESH KEER-INXXXX0282
      //  on 07-APR-2026." PUBLIC adds the "from FT- <narration>" form.
      _EmailTemplate(
        'Deposit',
        TransactionType.credit,
        '$_amt has been successfully added to your account ending '
            r'X*(?<acct>\d{4}) from (?<payee>.+?) on '
            r'(?<date>\d{2}-[A-Za-z]{3}-\d{4})',
        payeeIsNarration: true,
      ),
      // PUBLIC. A cheque the user wrote, paid: "cheque no. 000123 has been
      //  successfully cleared, and an amount of Rs. INR 50,000.00 has been
      //  deducted from your account ending XXXXXXXX1234".
      _EmailTemplate(
        'Cheque',
        TransactionType.debit,
        r'cheque no\.? ?(?<chq>\d+) has been successfully cleared,? and an '
            'amount of $_amt has been deducted from your account ending '
            r'X*(?<acct>\d{4})?',
        payeeFrom: (m) => 'Cheque ${m.namedGroup('chq')}',
      ),
      // PUBLIC. Into the user's own small-savings account: "You have
      //  transferred Rs. 1,00,000.00 to your PPF/Sukanya Samriddhi Yojana
      //  Account No. ending with XX0000 from your A/c No. XX1111, through
      //  Online Banking on 05-06-2026."
      _EmailTemplate(
        'Transfer',
        TransactionType.debit,
        'You have transferred $_amt to your (?<payee>[A-Za-z/ ]+?) Account '
            r'No\.? ending with X*\d{4} from your A/c No\.? X*(?<acct>\d{4}),? '
            r'through .+? on (?<date>\d{2}-\d{2}-\d{4})',
        // The scheme as the bank writes it: name cleaning would make it "Ppf".
        payeeFrom: (m) => m.namedGroup('payee')!.trim(),
        category: 'Investments',
      ),
      // "Rs. INR 1,94,682.00 is deducted from your account ending XX9463 and
      //  added to FLYWIRE TXN RFX 161126FLYT09602 account on 16-NOV-2026."
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        '$_amt is deducted from your account ending X*(?<acct>\\d{4}) '
            r'and added to (?<payee>.+?) account on (?<date>\d{2}-[A-Za-z]{3}-\d{4})',
        payeeIsNarration: true,
      ),
      // "Amount received: INR 30,358.00 Account: XX9463 Date: 02-NOV-2026
      //  Reference Details: RD Closure through Net Banking - XXXXXXXXXX1633"
      _EmailTemplate(
        'Deposit',
        TransactionType.credit,
        r'Amount received: (?:Rs\.?|INR)\s*(?<amount>[\d,]+(?:\.\d+)?) '
            r'Account: X*(?<acct>\d{4}) Date: (?<date>\d{2}-[A-Za-z]{3}-\d{4}) '
            r'Reference Details: (?<payee>.+?)(?: Available Balance|$)',
        payeeIsNarration: true,
      ),
      // "Rs. 269.00 has been debited from your HDFC Bank Credit Card ending
      //  7471 towards FS *SUPERCELLSTORE on 27 Nov, 2026 at 17:24:30."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt has been debited from your HDFC Bank Credit Card ending '
            r'(?<acct>\d{4}) towards (?<payee>.+?) on '
            r'(?<date>\d{1,2} [A-Za-z]{3},? \d{4}) at (?<time>\d{2}:\d{2}:\d{2})',
      ),
      // PUBLIC, seen from July 2026: "Thank you for using your HDFC Bank
      //  Credit Card ending in 1234 .You made a transaction of Rs. 422.00 at
      //  SAMPLE MERCHANT on 06-07-2026 17:18:47 . Authorization code: 123456"
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        r'Thank you for using your HDFC Bank Credit Card ending in '
            r'(?<acct>\d{4})\s*\.\s*You made a transaction of '
            '$_amt at (?<payee>.+?) on '
            r'(?<date>\d{2}-\d{2}-\d{4}) (?<time>\d{2}:\d{2}:\d{2})',
      ),
      // "A transaction reversal of Rs. 484.00 has been initiated to your HDFC
      //  Bank Credit Card ending 7471 From Merchant: MYNTRA Date Time:
      //  20 Aug, 2026 at 23:13:03"
      _EmailTemplate(
        'Credit card refund',
        TransactionType.credit,
        'reversal of $_amt has been initiated to your HDFC Bank Credit Card '
            r'ending (?<acct>\d{4}) From Merchant: (?<payee>.+?) Date Time: '
            r'(?<date>\d{1,2} [A-Za-z]{3},? \d{4}) at (?<time>\d{2}:\d{2}:\d{2})',
        category: 'Refund',
      ),
      // "Rs.349.00 is debited from your HDFC Bank Debit Card ending 7531 at
      //  GOOGLE PLAY on 07 Nov, 2026 at 02:25:13."
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        '$_amt is debited from your HDFC Bank Debit Card ending (?<acct>\\d{4}) '
            r'at (?<payee>.+?) on (?<date>\d{1,2} [A-Za-z]{3},? \d{4}) '
            r'at (?<time>\d{2}:\d{2}:\d{2})',
      ),
      // Older card template: "Thank you for using HDFC Bank Debit Card ending
      // with 7531 for Rs. 2399.00 at ANTHROPIC* CLAUDE SUB on 25-09-2026
      // 09:03:23."
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        r'Thank you for using HDFC Bank Debit Card ending with (?<acct>\d{4}) '
            'for $_amt at (?<payee>.+?) on '
            r'(?<date>\d{2}-\d{2}-\d{4}) (?<time>\d{2}:\d{2}:\d{2})',
      ),
    ],
    // ICICI Bank. Every template here is PUBLIC (see above): ICICI started
    // cuts small-payment SMS from 7 Jan 2027. Public evidence (all in
    // icici_public_alerts.json): two real emails uploaded to Scribd — a
    // debit-card purchase from alert@icicibank.com (Dec 2022) and a card
    // spend from credit_cards@icicibank.com (Nov 2023) — plus a public
    // dataset's account alert with a "UPI/P2A/<ref>/<vpa>" narration.
    'ICICI': [
      // "Your ICICI Bank Account XX214 has been debited with INR 450.00 on
      //  06-Dec-26. Info: UPI/633712345678/SRI SAI TIFFINS/…" — and credited.
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        r'Your (?:ICICI Bank )?Account X*(?<acct>\d{3,6}) has been debited with '
            '$_amt on '
            r'(?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4})(?:.*?Info:\s*(?<payee>.+?)\s*\.(?:\s|$))?',
        payeeFrom: (m) => EmailAlertParser._iciciInfoName(m.namedGroup('payee')),
      ),
      _EmailTemplate(
        'Account credit',
        TransactionType.credit,
        r'Your (?:ICICI Bank )?Account X*(?<acct>\d{3,6}) has been credited with '
            '$_amt on '
            r'(?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4})(?:.*?Info:\s*(?<payee>.+?)\s*\.(?:\s|$))?',
        payeeFrom: (m) => EmailAlertParser._iciciInfoName(m.namedGroup('payee')),
      ),
      // Real (alert@icicibank.com, Dec 2022): "A purchase of INR 3,310.00 has
      //  been made using your Debit Card linked to ICICI Bank Account XX503
      //  on 22-Dec-22. Info: VPS*NANDAS .The available balance in your
      //  account is INR …"
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        r'A purchase of '
            '$_amt has been made using your Debit Card linked to ICICI Bank '
            r'Account X*(?<acct>\d{3,6}) on (?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4})'
            r'(?:.*?Info:\s*(?<payee>.+?)\s*\.(?:\s|The\b|$))?',
        payeeFrom: (m) => EmailAlertParser._iciciInfoName(m.namedGroup('payee')),
      ),
      // "You have made an online IMPS payment of Rs. 1,500.00 towards RAVI
      //  KUMAR on Dec 06, 2026 at 10:15 hours from your ICICI Bank Savings
      //  Account XXXX1234. The Transaction ID is …" (also NEFT, RTGS).
      _EmailTemplate(
        'Transfer',
        TransactionType.debit,
        r'You have made an online (?:IMPS|NEFT|RTGS) payment of '
            '$_amt towards (?<payee>.+?) on $_iciciDate at '
            r'(?<time>\d{1,2}:\d{2}(?::\d{2})?)(?:\s*hours)? from your ICICI '
            r'Bank \w+ Account X*(?<acct>\d{3,4})',
      ),
      // "You have made an online ICICI fund transfer payment of Rs. 500.00
      //  towards PRIYA DESAI from your ICICI Bank Savings Account XXXX1234 on
      //  Dec 06, 2026 at 10:15 am."
      _EmailTemplate(
        'Transfer',
        TransactionType.debit,
        r'You have made an online ICICI fund transfer payment of '
            '$_amt towards (?<payee>.+?) from your ICICI Bank \\w+ Account '
            r'X*(?<acct>\d{3,4}) on '
            '$_iciciDate at '
            r'(?<time>\d{1,2}:\d{2}(?::\d{2})?(?:\s*[ap]\.?m\.?)?)',
      ),
      // Net banking: "You have made an online payment of INR 2,340.00 towards
      //  BESCOM from your Account XX214 on Dec 06, 2026 at 23:02 hours."
      _EmailTemplate(
        'Net banking',
        TransactionType.debit,
        r'You have made an online payment of '
            '$_amt towards (?<payee>.+?) from your Account '
            r'X*(?<acct>\d{3,4}) on '
            '$_iciciDate at '
            r'(?<time>\d{1,2}:\d{2}(?::\d{2})?)',
      ),
      // "Your ICICI Bank Credit Card XX3210 has been used for a transaction
      //  of INR 127.00 on Mar 23, 2023 at 12:40:41. Info: LINGAM VEGETABLES."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        r'Your ICICI Bank Credit Card X*(?<acct>\d{4}) has been used for a '
            'transaction of $_amt on $_iciciDate at '
            r'(?<time>\d{1,2}:\d{2}:\d{2})\.\s*Info:\s*(?<payee>.+?)'
            r'(?:\.\s+(?:The|In case|Available)|\.?\s*$)',
      ),
      // "We have received merchant credit refund on your ICICI Bank Credit
      //  Card XX3210 for INR 499.00 on Dec 06, 2026 from MYNTRA."
      _EmailTemplate(
        'Credit card refund',
        TransactionType.credit,
        r'merchant credit refund on your ICICI Bank Credit Card '
            r'X*(?<acct>\d{4}) for '
            '$_amt on $_iciciDate from (?<payee>.+?)\\.',
        category: 'Refund',
      ),
      // The user paying their own card bill — not income, as for AU:
      // "Payment of INR 5,000.00 towards ICICI Bank Credit Card XX3210 has
      //  been received through UPI…" / "We have received payment of INR …
      //  on your ICICI Bank Credit Card account …".
      _EmailTemplate.skip(
        'card bill payment',
        r'Payment of (?:Rs\.?|INR)\s*[\d,]+(?:\.\d+)? towards ICICI Bank Credit '
            r'Card|received payment of (?:Rs\.?|INR)\s*[\d,]+(?:\.\d+)? on your '
            r'ICICI Bank Credit Card',
      ),
      // A standing instruction on the card: "payment of INR 2130.30 towards
      //  Amazon, with Standing Instruction WMSVxAF024, on 19/01/2026".
      _EmailTemplate(
        'Standing instruction',
        TransactionType.debit,
        r'payment of '
            '$_amt towards (?<payee>.+?), with Standing Instruction \\w+, on '
            r'(?<date>\d{1,2}/\d{1,2}/\d{4})',
      ),
    ],
    // State Bank of India. PUBLIC (see above), from anonymised alerts. SBI
    // emails no UPI payment yet; RBI makes it email every electronic
    // transaction from 1 Jan 2027, and the first real one decides that
    // template. Samples: sbi_public_alerts.json.
    'SBI': [
      // A debit-card purchase: the bank's "Transaction Alert" table, flat.
      // "…using your SBI Debit Card… Terminal Owner Name AMAZON Terminal Id
      //  ABC00000 Date & Time Jan 15, 2026, 15:58 Transaction Number …
      //  Amount (INR) 1234.00 Last 4 Digit of Card X0000 Transaction Type
      //  PURCHASE"
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        r'using your SBI Debit Card.*?Terminal Owner Name (?<payee>.+?) '
            r'Terminal Id.*?Date & Time (?<date>[A-Za-z]{3,9} \d{1,2},? \d{4}),? '
            r'(?<time>\d{1,2}:\d{2}(?::\d{2})?).*?Amount \(INR\) '
            r'(?<amount>[\d,]+(?:\.\d+)?) Last 4 Digit of Card X*(?<acct>\d{4}) '
            r'Transaction Type PURCHASE',
      ),
      // Real (neftinfo.itps@alerts.sbi.co.in, May 2023), the colons often
      // with no space after them:
      // "Your account has been credited for NEFT received as per the details
      //  given below Credited to Your A/c: XX9999 Amount: INR 12,345.00 UTR
      //  No.: SAMP1234A5678901 Date: 15/01/2026 Sent by: Mr SAMPLE SENDER
      //  Sender Bank IFSC: SAMP0001234"
      _EmailTemplate(
        'Deposit',
        TransactionType.credit,
        r'credited for NEFT received.*?Credited to Your A/c:\s*X*(?<acct>\d{4})'
            r'\.?\s*Amount:\s*(?:Rs\.?|INR)\s*(?<amount>[\d,]+(?:\.\d+)?)'
            r'.*?Date:\s*(?<date>\d{2}/\d{2}/\d{4})'
            r'(?:.*?Sent by:\s*(?<payee>.+?)\s*Sender Bank IFSC)?',
      ),
    ],
    // SBI Card. PUBLIC, as above.
    'SBI Card': [
      // "Rs.1,500.00 spent on your SBI Credit Card ending 1234 at SWIGGY on
      //  15/01/26."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt spent on your SBI Credit Card ending (?<acct>\\d{4}) at '
            r'(?<payee>.+?) on (?<date>\d{2}/\d{2}/\d{2,4})',
      ),
      // "Transaction of Rs.200.00 at NETFLIX against E-mandate (SiHub ID -
      //  ABC123DEF4) registered by you at merchant has been debited to your
      //  SBI Credit Card ending 5678 on 15-01-26."
      _EmailTemplate(
        'Card mandate',
        TransactionType.debit,
        'Transaction of $_amt at (?<payee>.+?) against E-mandate'
            r'.*?debited to your SBI Credit Card ending (?<acct>\d{4}) on '
            r'(?<date>\d{2}-\d{2}-\d{2,4})',
      ),
      // Paying the card bill (BillDesk's acknowledgement) — not income.
      _EmailTemplate.skip(
        'card bill payment',
        r'Payment\s+Amount\s*\(Rs\s*Ps\)',
      ),
    ],
    // AU Small Finance Bank credit card; real emails in
    // test/fixtures/emails/au_alerts.json.
    'AU': [
      // "INR 1,001.00 were spent on your AU Bank Credit Card xx5461 at
      //  IXIGOTRAIN on 29-10-2026 at 08:11:33 am." — a 12-hour clock.
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt were spent on your AU Bank Credit Card xx(?<acct>\\d{4}) '
            r'at (?<payee>.+?) on (?<date>\d{2}-\d{2}-\d{4}) '
            r'at (?<time>\d{1,2}:\d{2}:\d{2}\s*[ap]\.?m\.?)',
      ),
      // "Payment of Rs.163.00 was credited to your Card xx5461 on
      //  26/11/2026." — the user paying their own card bill. Not income:
      // the spends were counted as they happened and the money left an
      // account the user owns. The SMS parser drops the Indian
      // equivalent, so this does too.
      _EmailTemplate.skip(
        'card bill payment',
        r'Payment of (?:Rs\.?|INR)\s*[\d,]+(?:\.\d+)? was credited to your Card',
      ),
    ],
    // Saraswat Co-operative Bank; real emails in
    // test/fixtures/emails/saraswat_alerts.json. One table for every
    // account transaction, the direction named twice:
    // "Below is a summary of Credit Transaction: Date, Time : 06-12-2026
    //  09:29:04 Credit Account No: XX0404 Amount: INR 600.00 Particulars: -
    //  UPI/544386767177/PARAG SHAN/SB"
    'Saraswat': [
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        _saraswatTable('Debit'),
        payeeFrom: (m) =>
            EmailAlertParser._saraswatParticulars(m.namedGroup('payee')),
      ),
      _EmailTemplate(
        'Account credit',
        TransactionType.credit,
        _saraswatTable('Credit'),
        payeeFrom: (m) =>
            EmailAlertParser._saraswatParticulars(m.namedGroup('payee')),
      ),
    ],
  };

  /// Saraswat's transaction table, flattened, for one direction.
  static String _saraswatTable(String direction) =>
      'summary of $direction Transaction\\s*:?\\s*'
      r'Date\s*,?\s*Time\s*:?\s*(?<date>\d{2}[-/]\d{2}[-/]\d{4})\s*'
      r'(?<time>\d{1,2}:\d{2}(?::\d{2})?)?\s*'
      '$direction Account No\\.?\\s*:?\\s*X*(?<acct>\\d{3,6})\\s*'
      'Amount\\s*:?\\s*$_amt'
      r'(?:\s*Particulars\s*:?\s*-?\s*(?<payee>.+?))?\s*(?:We advise\b|$)';

  /// The payee in a Saraswat alert's "Particulars".
  /// "UPI/544386767177/PARAG SHAN/SB" → the name after the reference, read
  /// as ICICI's "Info:" narration is; "CRCARD AUTODEBIT 30112026" → the
  /// person's own Saraswat credit-card bill, paid from the account.
  static String? _saraswatParticulars(String? info) {
    if (info == null || info.trim().isEmpty) return null;
    if (RegExp(r'^CR\s*CARD\b', caseSensitive: false).hasMatch(info.trim())) {
      return 'Credit Card Bill';
    }
    return _iciciInfoName(info);
  }

  static String? _upiRefIn(String body) => RegExp(
        r'(?:UPI transaction reference (?:no\.?:?|number is)|UPI Reference No\.?:?'
        // ICICI's narration: "Info: UPI/633712345678/NAME/…", also with the
        // payment kind first: "UPI/P2A/730609020693/…".
        r'|\bUPI[/:-](?:P2[AM][/:-])?)'
        r'\s*(\d{12})',
        caseSensitive: false,
      ).firstMatch(body)?.group(1);

  /// The payee in an ICICI account alert's "Info:" narration.
  /// "UPI/633712345678/SRI SAI TIFFINS/…" → the name after the reference
  /// (a VPA there names its local part); "XX214:Int.Pd:…" → "Interest";
  /// anything else is read as a narration.
  static String? _iciciInfoName(String? info) {
    if (info == null || info.trim().isEmpty) return null;
    final upi = RegExp(r'^UPI[/-](?:P2[AM][/-])?\d{6,}[/-]([^/]+)',
            caseSensitive: false)
        .firstMatch(info.trim());
    if (upi != null) {
      final name = upi.group(1)!.trim();
      return name.contains('@') ? _vpaName(name) : _cleanPayee(name);
    }
    if (RegExp(r'Int\.?\s*Pd', caseSensitive: false).hasMatch(info)) {
      return 'Interest';
    }
    // "BIL*001582495861", "BIL/ONL/…": a bill paid from the account.
    if (RegExp(r'^BIL\b|^BIL[*/]', caseSensitive: false).hasMatch(info.trim())) {
      return 'Bill payment';
    }
    // A card terminal's code before the merchant: "VPS*NANDAS",
    // "IPS*SWIGGY".
    final card = RegExp(r'^[A-Z]{2,4}\*\s*(.+)$').firstMatch(info.trim());
    if (card != null) return _cleanPayee(card.group(1));
    final name = _narrationName(info);
    return name == null ? null : _cleanPayee(name);
  }

  // ── Field readers ───────────────────────────────────────────────────────

  /// "December", "Dec", "dec" → "DEC".
  static String _monthKey(String word) =>
      word.length < 3 ? word.toUpperCase() : word.substring(0, 3).toUpperCase();

  static const Map<String, int> _months = {
    'JAN': 1, 'FEB': 2, 'MAR': 3, 'APR': 4, 'MAY': 5, 'JUN': 6,
    'JUL': 7, 'AUG': 8, 'SEP': 9, 'OCT': 10, 'NOV': 11, 'DEC': 12,
  };

  /// "23-11-26", "16-NOV-2026", "27 Nov, 2026", "25-09-2026", and ICICI's
  /// month-first "Dec 06, 2026" → that day.
  static DateTime? _readDate(String raw) {
    final parts = raw
        .replaceAll(',', ' ')
        .split(RegExp(r'[\s\-/]+'))
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.length != 3) return null;
    if (int.tryParse(parts[0]) == null &&
        _months.containsKey(_monthKey(parts[0])) &&
        int.tryParse(parts[1]) != null) {
      parts.insert(0, parts.removeAt(1));
    }
    parts[1] = int.tryParse(parts[1]) != null ? parts[1] : _monthKey(parts[1]);
    final day = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]) ?? _months[parts[1]];
    var year = int.tryParse(parts[2]);
    if (day == null || month == null || year == null) return null;
    if (year < 100) year += 2000;
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    return DateTime(year, month, day);
  }

  /// When the money moved. A date and time from the alert win; a date alone
  /// keeps the mailbox's clock time (the fingerprint rounds to the hour
  /// anyway); with no readable date the arrival time stands. Emails can
  /// arrive late, so the alert's own date beats the arrival date.
  static DateTime _when(String? date, String? time, DateTime receivedAt) {
    final day = date == null ? null : _readDate(date);
    if (day == null) return receivedAt;
    if (time != null) {
      // "17:24:30", a 12-hour "08:11:33 am" / "02:42:33 pm", or ICICI's
      // minutes-only "23:02" / "10:15 am".
      final m = RegExp(r'(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([ap])?',
              caseSensitive: false)
          .firstMatch(time);
      if (m != null) {
        var hour = int.parse(m.group(1)!);
        final half = m.group(4)?.toLowerCase();
        if (half == 'p' && hour < 12) hour += 12;
        if (half == 'a' && hour == 12) hour = 0;
        return DateTime(day.year, day.month, day.day, hour,
            int.parse(m.group(2)!), int.parse(m.group(3) ?? '0'));
      }
    }
    return DateTime(day.year, day.month, day.day, receivedAt.hour,
        receivedAt.minute, receivedAt.second);
  }

  /// A narration field ("FLYWIRE TXN RFX 161126FLYT09602",
  /// "RD Closure through Net Banking - XXXXXXXXXX1633") reduced to its name:
  /// the leading words, up to a reference keyword, a digit-bearing token,
  /// or a "through"/"-" clause.
  static String? _narrationName(String raw) {
    var text = raw.trim();
    // "NEFT Cr-ICIC0099999-ACME MANUFACTURING CO LTD-JAY RAJESH KEER-…":
    // the remitter is the segment after the IFSC (as in the SMS template).
    final neft = RegExp(r'^(?:NEFT|RTGS|IMPS)\s*Cr-[A-Za-z0-9]+-([^-]+)-',
            caseSensitive: false)
        .firstMatch(text);
    if (neft != null) {
      final name = neft.group(1)!.trim();
      if (name.length >= 2) return name;
    }
    // "XXXXXXXXXX4725- RD Installment-Nov 2026": a masked account number
    // first, then the name.
    text = text.replaceFirst(RegExp(r'^X*\d+\s*-?\s*'), '');
    // "PE - ONLINE DISBURSEMENT - PE31102673509": a short code, then the
    // name.
    // "FT- ACME TRADERS" is the same with no space before the dash.
    text = text.replaceFirst(RegExp(r'^[A-Z]{1,4}\s*-\s+(?=[A-Za-z])'), '');
    final m = RegExp(
      r'^([A-Za-z][A-Za-z&.\x27 ]*?)'
      r'(?:\s+(?:TXN|TRANSACTION|REF|RFX|RRN|UTR|ID|through)\b'
      r'|\s*-|\s+\S*\d|$)',
      caseSensitive: false,
    ).firstMatch(text);
    final name = m?.group(1)?.trim();
    return (name == null || name.length < 2) ? null : name;
  }

  /// The payee name as the email gives it, made presentable: honorifics
  /// dropped ("Mr RAMESH CHANDRA SH"), then the SMS parser's own cleaning
  /// and title-casing so email and SMS rows for one payee read alike.
  static String? _cleanPayee(String? raw) {
    if (raw == null) return null;
    final stripped = raw
        .trim()
        .replaceFirst(
          RegExp(r'^(?:Mr|Mrs|Ms|Miss|Dr|Shri|Smt)\.?\s+', caseSensitive: false),
          '',
        )
        // A merchant's terminal or order number: "PGS* PGSHARP #80983952".
        .replaceFirst(RegExp(r'\s*#\d+$'), '')
        .trim();
    if (stripped.isEmpty) return null;
    return SmsParserService.cleanMerchantName(stripped);
  }

  /// The local part of an unmasked VPA, the way the SMS reader shows one
  /// ("ravi.patil59@okicici" → "Ravi Patil59"). Masked VPAs
  /// ("******5209@upi") name nobody.
  static String? _vpaName(String? vpa) {
    if (vpa == null || vpa.contains('*')) return null;
    final local = vpa.split('@').first.replaceAll(RegExp(r'[._]'), ' ').trim();
    if (local.length < 2 || RegExp(r'^\d+$').hasMatch(local)) return null;
    return SmsParserService.cleanMerchantName(local);
  }
}

/// One registered email sentence for a bank.
class _EmailTemplate {
  /// Label for the parse-source line: "HDFC email · UPI debit".
  final String rail;
  final TransactionType type;
  final RegExp pattern;

  /// The payee group is a narration with reference tokens after the name.
  final bool payeeIsNarration;

  /// A category the shape itself settles (a card reversal is a refund).
  final String? category;

  /// Set when this shape is recognised only to be skipped (a card-bill
  /// payment): matching it ends the read with this reason.
  final String? skipReason;

  /// Builds the payee from the match when no single group holds a name
  /// ("RTGS to A/c XX7848").
  final String? Function(RegExpMatch m)? payeeFrom;

  _EmailTemplate(
    this.rail,
    this.type,
    String pattern, {
    this.payeeIsNarration = false,
    this.category,
    this.payeeFrom,
  })  : pattern = RegExp(pattern, caseSensitive: false),
        skipReason = null;

  /// A shape that is a bank alert but not a transaction to record.
  _EmailTemplate.skip(String reason, String pattern)
      : rail = reason,
        type = TransactionType.credit,
        pattern = RegExp(pattern, caseSensitive: false),
        payeeIsNarration = false,
        category = null,
        payeeFrom = null,
        skipReason = reason;

  String? _group(RegExpMatch m, String name) =>
      m.groupNames.contains(name) ? m.namedGroup(name) : null;

  EmailAlertResult? build(
    RegExpMatch m,
    String body,
    String sender,
    String bank,
    DateTime receivedAt,
  ) {
    final amount =
        double.tryParse((_group(m, 'amount') ?? '').replaceAll(',', ''));
    if (amount == null || amount <= 0) return null;

    final rawPayee = _group(m, 'payee');
    final String? named;
    if (payeeFrom != null) {
      named = payeeFrom!(m);
    } else if (payeeIsNarration) {
      named = EmailAlertParser._cleanPayee(
          rawPayee == null ? null : EmailAlertParser._narrationName(rawPayee));
    } else if (rawPayee != null && rawPayee.contains('@')) {
      // HDFC puts the VPA in the name slot when the payee has no name on
      // file: "towards VPA jaykeer6-1@okaxis (jaykeer6-1@okaxis)".
      named = EmailAlertParser._vpaName(rawPayee.trim());
    } else {
      named = EmailAlertParser._cleanPayee(rawPayee);
    }
    // A UPI alert with no readable name still has the VPA; with a masked
    // VPA too, it is the same nameless "UPI Transfer" the SMS reader uses.
    final vpa = _group(m, 'vpa');
    final payee = named ??
        EmailAlertParser._vpaName(vpa) ??
        (vpa != null ? SmsParserService.payeeUpiTransfer : null);
    final payeeUnknown =
        payee == null || payee == SmsParserService.payeeUpiTransfer;

    final acct = _group(m, 'acct');
    // A built payee ("RTGS to A/c XX7848") names no merchant to read.
    final category = this.category ??
        ((named == null || rawPayee == null)
            ? null
            : SmsParserService.detectCategoryForName(rawPayee));

    return EmailAlertResult._(
      TransactionModel(
        amount: amount,
        type: type,
        sender: sender,
        message: body,
        detectedAt: EmailAlertParser._when(
            _group(m, 'date'), _group(m, 'time'), receivedAt),
        accountInfo: acct == null ? null : 'XX$acct',
        merchantName: payee,
        category: category,
        isClassified: category != null,
        parseSource: '$bank email · $rail',
        reviewReasons: payeeUnknown ? ReviewReasons.payeeUnknown : null,
      ),
      _group(m, 'ref') ?? EmailAlertParser._upiRefIn(body),
      null,
    );
  }
}

/// A bank this reader knows: where its alerts come from.
class _EmailBank {
  /// Template-pack key and parse-source label: "HDFC", "AU".
  final String id;

  /// Display name, spelled as `BankDirectory` spells it.
  final String name;

  /// Domains the bank mails from, legacy and .bank.in. Subdomains count.
  final List<String> domains;

  /// Which mailboxes on those domains send transaction alerts.
  final RegExp alertMailbox;

  const _EmailBank({
    required this.id,
    required this.name,
    required this.domains,
    required this.alertMailbox,
  });
}
