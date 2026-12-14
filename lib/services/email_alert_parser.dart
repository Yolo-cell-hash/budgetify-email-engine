import '../l10n/money.dart';
import '../models/transaction_model.dart';
import 'global_merchants.dart';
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
  /// Every one of these publishes DMARC p=reject (notes/email-alert-formats.md).
  /// A domain alone is still too wide — banks also mail job adverts, lead
  /// notices and statements from it — so each bank also says which mailboxes
  /// carry alerts. Add a bank only with real emails and templates for it.
  /// The banks read, by id, whatever their currency. Settings names the
  /// ones for the books' currency ([bankIdsFor]; AppStrings.bankEmailBanks
  /// and bankEmailBanksUs); a test keeps them in step.
  static List<String> get bankIds => [for (final b in _banks) b.id];

  /// For a bank whose alert mailboxes aren't all known: every mailbox but
  /// statements and offers. A non-alert email from one still has to match
  /// one of the bank's exact alert sentences to count.
  static final RegExp _notStatementsOrOffers = RegExp(
      r'^(?!e?-?statements?\b)(?!.*(?:offer|newsletter|marketing|promo))');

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
      '${b.id}|${b.currency.code}|${b.domains.join(',')}|'
          '${b.alertMailbox.pattern}',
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
      // Alerts come from several mailboxes (credit_cards@, cards@,
      // customernotification@ for iMobile payments, and others not yet
      // seen in a real inbox), so this lists only what to keep OUT:
      // statements and offers. A non-alert email from a kept mailbox still
      // has to match one of ICICI's exact alert sentences to count.
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    // SBI and SBI Card (a separate company, its own domain). Both file under
    // "State Bank of India", as their SMS do. Mailboxes as for ICICI: all but
    // statements and offers.
    _EmailBank(
      id: 'SBI',
      name: 'State Bank of India',
      domains: ['sbi.co.in', 'sbi.bank.in'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    _EmailBank(
      id: 'SBI Card',
      name: 'State Bank of India',
      domains: ['sbicard.com'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    // Axis, Kotak, IndusInd, YES and IDFC FIRST (added 2026-12-07): every
    // template is PUBLIC, so every row goes to the review queue until a
    // real email confirms it. Senders seen in public samples: alerts@ on
    // axis.bank.in and axisbank.com, bankalerts@ and no-reply@kotak.com;
    // none published for YES and IDFC FIRST. IndusInd's account alerts come
    // from indusind_bank@indusind.com (real mail, 2026-12-08; sometimes
    // spelled IndusInd_Bank@). Mailboxes as for ICICI.
    _EmailBank(
      id: 'Axis',
      name: 'Axis Bank',
      domains: ['axis.bank.in', 'axisbank.com'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    _EmailBank(
      id: 'Kotak',
      name: 'Kotak Mahindra Bank',
      domains: ['kotak.bank.in', 'kotak.com'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    _EmailBank(
      id: 'IndusInd',
      name: 'IndusInd Bank',
      domains: ['indusind.bank.in', 'indusind.com'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    _EmailBank(
      id: 'YES',
      name: 'YES Bank',
      domains: ['yes.bank.in', 'yesbank.in'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
    ),
    _EmailBank(
      id: 'IDFC',
      name: 'IDFC FIRST Bank',
      domains: ['idfcfirst.bank.in', 'idfcfirstbank.com'],
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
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
    // NKGSB Co-operative Bank: alerts@nkgsb-bank.com (real emails, Dec
    // 2026), and nkgsb.bank.in for when the mail moves. Both publish DMARC
    // p=quarantine, not reject; trust still needs Gmail's dmarc=pass.
    _EmailBank(
      id: 'NKGSB',
      name: 'NKGSB Co-operative Bank',
      domains: ['nkgsb-bank.com', 'nkgsb.bank.in'],
      alertMailbox: RegExp(r'alert'),
    ),

    // ── US banks (USD books only) ─────────────────────────────────────────
    // The largest US consumer banks by assets (FDIC data, Oct 2026) whose
    // alert wording is published. Senders as the banks send them (Skwad's
    // and Bankless Budget's setup guides, 2026); every domain publishes
    // DMARC p=reject except Discover and U.S. Bank's notifications.
    // subdomain (quarantine). Every template is PUBLIC,
    // so every row goes to the review queue until a real email confirms it.
    // Mail no template fits is kept and read again when one ships.
    _EmailBank(
      id: 'Chase',
      name: 'Chase',
      domains: ['chase.com'],
      alertMailbox: RegExp(r'alert'), // no.reply.alerts@
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    _EmailBank(
      id: 'Bank of America',
      name: 'Bank of America',
      domains: ['bankofamerica.com'], // onlinebanking@ealerts.
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    _EmailBank(
      id: 'Wells Fargo',
      name: 'Wells Fargo',
      domains: ['wellsfargo.com'], // alerts@notify.
      alertMailbox: RegExp(r'alert'),
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    // Filed as "Citibank", the name BankDirectory gives Citi's mentions.
    _EmailBank(
      id: 'Citi',
      name: 'Citibank',
      domains: ['citi.com', 'citibank.com'], // alerts@info6.citi.com
      alertMailbox: RegExp(r'alert'),
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    _EmailBank(
      id: 'Capital One',
      name: 'Capital One',
      domains: ['capitalone.com'], // capitalone@notification.
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    _EmailBank(
      id: 'Discover',
      name: 'Discover',
      domains: ['discover.com'], // discover@services.
      alertMailbox: _notStatementsOrOffers,
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    // Amex sends its "Large Purchase Approved" alerts from the address its
    // own marketing uses, AmericanExpress@welcome.americanexpress.com, so
    // only that subdomain is trusted or searched: its other mail domains
    // (email., response., member. …) carry nothing but offers.
    _EmailBank(
      id: 'Amex',
      name: 'American Express',
      domains: ['welcome.americanexpress.com'],
      alertMailbox: RegExp(r'^americanexpress$'),
      confirmed: false,
      currency: AppCurrency.usd,
    ),
    // U.S. Bank's alerts come from usbank@notifications.usbank.com, a
    // subdomain with its own DMARC record (p=quarantine).
    _EmailBank(
      id: 'U.S. Bank',
      name: 'U.S. Bank',
      domains: ['notifications.usbank.com'],
      alertMailbox: RegExp(r'^usbank$'),
      confirmed: false,
      currency: AppCurrency.usd,
    ),
  ];

  /// The banks read for books kept in [currency], by id. An Indian bank's
  /// alerts are never read into dollar books, nor a US bank's into rupees.
  static List<String> bankIdsFor(AppCurrency currency) => [
        for (final b in _banks)
          if (b.currency == currency) b.id,
      ];

  /// Whether any bank's alerts can be read into books kept in [currency]:
  /// where the Gmail card is offered at all.
  static bool readsFor(AppCurrency currency) =>
      _banks.any((b) => b.currency == currency);

  /// Skip reason for a trusted bank email in another currency than the
  /// books'. Settled: the same email in the same books never reads.
  static const String otherCurrency = 'other currency';

  static bool isEmailSender(String sender) =>
      sender.startsWith(senderPrefix);

  /// A sender as a person should read it. Email rows store
  /// "EMAIL:alerts@hdfcbank.bank.in" so SMS-only code can tell them apart;
  /// the prefix is plumbing and never belongs on screen. Anything else is
  /// returned unchanged.
  static String displaySender(String sender) => isEmailSender(sender)
      ? sender.substring(senderPrefix.length)
      : sender;

  /// Every domain a bank read for the books' currency sends alerts from —
  /// what a mailbox search for alerts is limited to (GmailSyncService).
  static List<String> get searchDomains => searchDomainsFor(Money.currency);

  /// [searchDomains] for books kept in [currency].
  static List<String> searchDomainsFor(AppCurrency currency) => [
        for (final bank in _banks)
          if (bank.currency == currency) ...bank.domains,
      ];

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
  /// the From domain. Every bank listed publishes DMARC (p=reject, or
  /// p=quarantine for NKGSB, Discover and U.S. Bank's alert subdomain), so
  /// mail that only pretends to be from one fails that check and never gets
  /// this far. Quarantined fakes can still reach the mailbox's spam folder;
  /// `dmarc=fail` refuses them here all the same.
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

  /// Read one alert email into books kept in [books] (the current books'
  /// currency when null).
  static EmailAlertResult parse(EmailAlert alert, {AppCurrency? books}) {
    if (!isTrusted(alert.from, alert.authenticationResults)) {
      return const EmailAlertResult.skip('untrusted sender');
    }
    return parseText(
      from: alert.from,
      text: htmlToText(alert.html),
      receivedAt: alert.receivedAt,
      books: books,
    );
  }

  /// Read the text of an alert whose sender has ALREADY been checked with
  /// [isTrusted]. [text] may be the whole email as text; the alert paragraph
  /// is cut out of it here. A bank whose alerts are in another currency than
  /// [books] (the current books' when null) is refused: see
  /// [_EmailBank.currency].
  static EmailAlertResult parseText({
    required String from,
    required String text,
    required DateTime receivedAt,
    AppCurrency? books,
  }) {
    final address = from.trim().toLowerCase();
    final bank = _bankFor(address);
    if (bank == null) return const EmailAlertResult.skip('untrusted sender');
    if (bank.currency != (books ?? Money.currency)) {
      return const EmailAlertResult.skip(otherCurrency);
    }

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
      final built = template.build(match, body, sender, bank.id, receivedAt,
          confirmedBank: bank.confirmed, currency: bank.currency);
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
    r'|We advise that you keep this email'
    // ICICI's, before its NRI helpline and the never-share-your-OTP note.
    r'|In case you did not initiate this (?:request|transaction)'
    // NKGSB's "Not You?Call 18002671917", right after the balance, and
    // the quote mark some of its alerts open it with.
    r'|"?\s*Not You\s*\?\s*Call'
    // IndusInd's, right after the balance, and its banner asking people
    // to update their details.
    r'|For any further assistance or guidance'
    r'|Please visit your nearest branch or call 1860'
    // Chase's line after the alert table.
    r'|You are receiving this alert because'
    // Capital One's note on pending authorizations, after the sentence.
    r"|Note: You'll receive this notification"
    // Amex's footnote to the starred amount, after the date.
    r'|\*?\s*The amount above may not reflect the final amount',
    caseSensitive: false,
  );

  /// The alert itself, on one line: from the greeting ("Dear Customer,",
  /// "Dear Cardholder,", "Dear JAY RAJESH KEER,") to the footer, whitespace
  /// collapsed. Works on [htmlToText] output and on already-flat text.
  static String alertText(String text) {
    var body = text;
    // Amex prints the card ("Account Ending: 51006") above the greeting;
    // whichever comes first starts the alert.
    final start =
        RegExp(r'\bDear\b|\bAccount Ending: ?\d{5}\b').firstMatch(body);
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

  /// "Rs.20.00", "Rs. INR 1,94,682.00", "INR 58210", "₹2,500.50" (Kotak),
  /// and YES Bank's leading-dot "INR .05".
  static const String _amt =
      r'(?:Rs\.?|INR|₹)\s*(?:INR\s*)?(?<amount>\d[\d,]*(?:\.\d+)?|\.\d+)';

  /// ICICI writes dates two ways: "Dec 06, 2026" and "06-Dec-26".
  static const String _iciciDate =
      r'(?<date>[A-Za-z]{3,9} \d{1,2},? \d{4}|\d{1,2}-[A-Za-z]{3}-\d{2,4})';

  /// A US bank's dollars: "$64.18", "$1,250.00" and Chase's older "($USD)
  /// 7.84". Wells Fargo's "24.23 USD" puts the code last; its template reads
  /// that itself.
  static const String _usd =
      r'(?:\$|\(\$?USD\))\s*(?<amount>\d[\d,]*(?:\.\d{1,2})?)';

  /// A US date: "Oct 14, 2026", "December 6, 2026", "08/29/2026" (month
  /// first, read so by the bank's currency).
  static const String _usDate =
      r'(?<date>[A-Za-z]{3,9}\.? \d{1,2},? \d{4}|\d{1,2}/\d{1,2}/\d{4})';

  /// A US clock time with the zone the bank wrote it in: "6:12 PM ET",
  /// "4:04:23 PM EDT", "11:40 AM ET". [_when] turns it into the phone's time.
  static const String _usTime =
      r'(?<time>\d{1,2}:\d{2}(?::\d{2})?\s*[AP]\.?M\.?(?:\s*[ECMP][SD]?T)?)';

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
        confirmed: false,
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
        confirmed: false,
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
        confirmed: false,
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
        confirmed: false,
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
        confirmed: false,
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
        confirmed: false,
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
      // REAL (customernotification@icici.bank.in, 6 Dec 2026), subject
      // "Alert for transaction through ICICI Bank iMobile": "You have
      //  successfully made a UPI payment of ₹1,000 using the iMobile app to
      //  ROHAN VASANTRAO PATIL. The payment was initiated from your ICICI
      //  bank account XXXXXXXX4417 through transaction ID 111400123456 on
      //  Dec 06, 2026 at 09:44 PM." ICICI emails a UPI payment made in its
      //  own app. Sample: icici_alerts.json.
      // The transaction ID is the UPI reference ICICI's SMS for the same
      // payment gives as "UPI:<12 digits>" (checked on the real pair,
      // 2026-12-08), so the two rows pair by reference. A payee with no
      // name on file is assumed to appear as its VPA; the build names its
      // local part.
      _EmailTemplate(
        'UPI debit',
        TransactionType.debit,
        r'You have successfully made a UPI payment of '
            '$_amt using (?:the )?iMobile(?: Pay)?(?: app)? to '
            r'(?<payee>.+?)\.\s*The payment was initiated from your ICICI '
            r'Bank account X*\d*?(?<acct>\d{3,4}) through transaction ID:?\s*'
            r'(?:(?<ref>\d{12})\b|\S+) on '
            '$_iciciDate'
            r'(?: at (?<time>\d{1,2}:\d{2}(?::\d{2})?\s*[ap]\.?m\.?))?',
        confirmed: true,
      ),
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
    // NKGSB Co-operative Bank; real emails in
    // test/fixtures/emails/nkgsb_alerts.json. One sentence, the narration
    // after the date and the balance after it:
    // "Sent Rs.210.00 from NKGSB Bank A/C X024 on 06-12-26
    //  UPI/DEBIT/634038082808/7020166556@upi/Master HARSH.Clr bal Rs.9257.37."
    // "NKGSB a/c X024 is DEBITED INR 10000.00 on 06-12-2026 ATM 06-12-2026
    //  202425 SRNABHYUDAY NAGAR.Clr bal is INR 9257.37."
    'NKGSB': [
      _EmailTemplate(
        'UPI debit',
        TransactionType.debit,
        'Sent $_amt from NKGSB Bank A/C X*(?<acct>\\d{3,6}) on $_nkgsbUpi',
        payeeFrom: (m) =>
            EmailAlertParser._nkgsbNarration(m.namedGroup('payee')),
      ),
      _EmailTemplate(
        'UPI credit',
        TransactionType.credit,
        'Received $_amt in NKGSB Bank A/C X*(?<acct>\\d{3,6}) on $_nkgsbUpi',
        payeeFrom: (m) =>
            EmailAlertParser._nkgsbNarration(m.namedGroup('payee')),
      ),
      // Everything else on the account: an ATM withdrawal so far.
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        'NKGSB a/c X*(?<acct>\\d{3,6}) is DEBITED $_amt on $_nkgsbNarrated',
        payeeFrom: (m) =>
            EmailAlertParser._nkgsbNarration(m.namedGroup('payee')),
      ),
      // Not seen yet: assumed to mirror the debit, so its rows go to review.
      _EmailTemplate(
        'Account credit',
        TransactionType.credit,
        'NKGSB a/c X*(?<acct>\\d{3,6}) is CREDITED $_amt on $_nkgsbNarrated',
        payeeFrom: (m) =>
            EmailAlertParser._nkgsbNarration(m.namedGroup('payee')),
        confirmed: false,
      ),
    ],
    // ── Banks known only from public samples (2026-12-07) ────────────────
    // Every template below is PUBLIC: from github.com/akhilnarang/
    // bank-email-parser (MIT; anonymised real alerts in its tests) or from
    // emails people posted, pinned by <bank>_public_alerts.json. The bank is
    // `confirmed: false`, so each row goes to the review queue. Foreign-
    // currency card spends (IDFC's "SGD 100.00") match nothing on purpose:
    // the row would store the figure as rupees.
    'Axis': [
      // Today's account alert, a label/value table: "Amount Debited: INR
      //  20.00 Account Number: XX3113 Date & Time: 07-12-25, 19:12:55 IST
      //  Transaction Info: UPI/P2M/534127047337/Guddo". "Amount Credited"
      // is assumed to mirror it.
      for (final (dir, type) in [
        ('Debited', TransactionType.debit),
        ('Credited', TransactionType.credit),
      ])
        _EmailTemplate(
          'Account ${dir == 'Debited' ? 'debit' : 'credit'}',
          type,
          'Amount $dir\\s*:\\s*$_amt\\s*Account Number\\s*:\\s*X*\\d*?'
              r'(?<acct>\d{4})\s*Date\s*&\s*Time\s*:\s*'
              r'(?<date>\d{2}-\d{2}-\d{2,4}),?\s*(?<time>\d{1,2}:\d{2}:\d{2})'
              r'(?:\s*IST)?\s*Transaction Info\s*:\s*(?<payee>.+?)'
              r'(?:\s+(?:Available|If this|If you|Please|Call|Regards|Always|'
              r'Thank|Team|In case|For any)\b|$)',
          payeeFrom: (m) =>
              EmailAlertParser._iciciInfoName(m.namedGroup('payee')),
        ),
      // The older sentence: "We wish to inform you that INR 3000.00 has been
      //  debited from your A/c no. XX138884 on 29-11-2025 23:33:41 at
      //  PUR/CAU REVENUE".
      for (final (dir, type) in [
        ('debited from', TransactionType.debit),
        ('credited to', TransactionType.credit),
      ])
        _EmailTemplate(
          'Account ${dir.startsWith('debit') ? 'debit' : 'credit'}',
          type,
          '$_amt has been $dir your A/c no\\.? X*\\d*?(?<acct>\\d{4}) on '
              r'(?<date>\d{2}-\d{2}-\d{4}) (?<time>\d{1,2}:\d{2}:\d{2}) at '
              r'(?<payee>.+?)(?:\.\s|\.?$|\s+(?:Available|Please|If |Call)\b)',
          // "PUR/" (a card purchase) and similar codes come before the
          // merchant; a UPI narration keeps its own reader.
          payeeFrom: (m) => EmailAlertParser._iciciInfoName(m
              .namedGroup('payee')!
              .replaceFirst(RegExp(r'^(?!UPI/)[A-Z]{2,5}/(?=[A-Za-z])'), '')),
        ),
      // Credit card, label/value card. A reversal carries "Transaction
      // Status: REVERSED"; a spend carries no status at all. A status this
      // reader doesn't know matches neither, so it is never guessed into a
      // spend (the other parser's lesson: a reversal booked as a spend
      // counts the money twice).
      _EmailTemplate(
        'Credit card refund',
        TransactionType.credit,
        r'Transaction Amount\s*:\s*' '$_amt'
            r'\s*Merchant Name\s*:\s*(?<payee>.+?)\s*Axis Bank Credit Card No\.?'
            r'\s*X*(?<acct>\d{4})\s*Date\s*&\s*Time\s*:\s*'
            r'(?<date>\d{2}-\d{2}-\d{2,4}),?\s*(?<time>\d{1,2}:\d{2}:\d{2})'
            r'(?:\s*IST)?\s*Transaction Status\s*:\s*REVERSED\b',
        category: 'Refund',
      ),
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        r'^(?!.*\bTransaction Status\b).*?Transaction Amount\s*:\s*'
            '$_amt'
            r'\s*Merchant Name\s*:\s*(?<payee>.+?)\s*Axis Bank Credit Card No\.?'
            r'\s*X*(?<acct>\d{4})\s*Date\s*&\s*Time\s*:\s*'
            r'(?<date>\d{2}-\d{2}-\d{2,4}),?\s*(?<time>\d{1,2}:\d{2}:\d{2})',
      ),
    ],
    'Kotak': [
      // Kotak811 UPI payment. From the other parser's regex only, no sample:
      // "You have successfully made a UPI payment of Rs.250.00 towards
      //  SAMPLE STORE through the Kotak811 App." The reference, when the
      // email has one ("UPI Reference Number: …"), is read by [_upiRefIn].
      _EmailTemplate(
        'UPI debit',
        TransactionType.debit,
        'successfully made a UPI payment of $_amt towards (?<payee>.+?) '
            r'through the Kotak811 App(?:.*?\bDate\s*:\s*'
            r'(?<date>\d{2}/\d{2}/\d{4}))?',
      ),
      // "You've received a UPI Credit in your Kotak A/c (XX9999). Here's the
      //  summary of your transaction: Date: 15-Mar-26 Amount: ₹2500.50
      //  Sender: SAMPLE PERSON NAME UPI Reference Number (RRN): 999888777666"
      _EmailTemplate(
        'UPI credit',
        TransactionType.credit,
        r'received a UPI Credit in your Kotak A/c\s*\(\s*X*(?<acct>\d{3,6})\s*\)'
            r'.*?\bDate\s*:\s*(?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4})\s*'
            r'\bAmount\s*:\s*' '$_amt'
            r'\s*\bSender\s*:\s*(?<payee>.{1,80}?)\s*'
            r'UPI Reference Number\s*\(RRN\)\s*:\s*(?<ref>\d{12})',
      ),
      // "Rs. 300.00 is credited to your Kotak Bank Account XXXXXX5678 for
      //  reversal of UPI transaction NA-…. This message was sent by the
      //  System :01/04/26 03:17" — a failed UPI payment's money back.
      _EmailTemplate(
        'UPI reversal',
        TransactionType.credit,
        '$_amt is credited to your Kotak Bank Account X*(?<acct>\\d{3,6}) '
            r'for reversal of UPI transaction \S+?\.?'
            r'(?:.*?sent by the System\s*:\s*(?<date>\d{2}/\d{2}/\d{2})\s+'
            r'(?<time>\d{2}:\d{2}))?',
        payeeFrom: (_) => 'UPI Reversal',
        category: 'Refund',
      ),
      // "your account xx4521 is credited by Rs. 25000.00 on 12-Apr-2026 for
      //  IMPS transaction. … Sender Name: Test Sender Sender Mobile No: …"
      _EmailTemplate(
        'IMPS credit',
        TransactionType.credit,
        r'your account X*(?<acct>\d{3,6}) is credited by '
            '$_amt on '
            r'(?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4}) for IMPS transaction'
            r'(?:.*?Sender Name\s*:\s*(?<payee>.+?)\s*'
            r'(?:Sender Mobile|IMPS Reference|Remarks|$))?',
      ),
      // "Rs. 50000 has been credited to your Kotak Bank a/c XX5678 on
      //  31-MAR-26 via NEFT transaction from Acme Corp."
      _EmailTemplate(
        'NEFT credit',
        TransactionType.credit,
        '$_amt has been credited to your Kotak Bank a/c X*(?<acct>\\d{3,6}) '
            r'on (?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4}) via NEFT transaction '
            r'from (?<payee>.+?)\.(?:\s|$)',
      ),
      // "Your account XXXXXXXX5678 has been debited towards NACH/ECS
      //  transaction as per details below. Beneficiary: IDFC FIRST BANK UMRN
      //  Number: … Amount: Rs.5,000.00 Transaction date : 03/04/2026"
      _EmailTemplate(
        'NACH debit',
        TransactionType.debit,
        r'Your account X*(?<acct>\d{3,6}) has been debited towards NACH/ECS '
            r'transaction.*?(?:Beneficiary\s*:\s*(?<payee>.+?)\s+UMRN Number'
            r'.*?)?Amount\s*:\s*' '$_amt'
            r'(?:.*?Transaction date\s*:\s*(?<date>\d{2}/\d{2}/\d{4}))?',
      ),
      // "As requested, Rs. 550.00 has been debited from your Account No.
      //  XX8293 on 15-APR-25 through Kotak Mahindra Payment Gateway vide Ref
      //  No. 0227805998 against merchant OSPAYU."
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        '$_amt has been debited from your Account No\\.? X*(?<acct>\\d{3,6}) '
            r'on (?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4}) through .+? vide Ref '
            r'No\.? \S+ against merchant (?<payee>.+?)\.?(?:\s|$)',
      ),
      // Debit card: "Your transaction of Rs.711.00 on Blinkit using Kotak
      //  Bank Debit Card XX4455 on 11/04/2026 15:13:27 from your account
      //  XX9912 has been processed." The card is the account, as for HDFC's
      //  debit-card email, so the SMS for the same spend pairs with it.
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        'Your transaction of $_amt (?:on|at) (?<payee>.+?) using Kotak Bank '
            r'(?:Debit|Credit) Card X*(?<acct>\d{4}) on '
            r'(?<date>\d{2}/\d{2}/\d{2,4}) (?<time>\d{1,2}:\d{2}:\d{2})'
            r'(?: [A-Z]{2,4})? from your account X*\d{3,6} has been processed',
      ),
      // "The amount of Rs. 24.00 has been credited to your Kotak Bank Account
      //  XXXXXX3782 against your recent Debit Card transaction with RRN …"
      _EmailTemplate(
        'Debit card refund',
        TransactionType.credit,
        r'The amount of '
            '$_amt has been credited to your Kotak Bank Account '
            r'X*(?<acct>\d{3,6}) against your recent Debit Card transaction'
            r'(?:.*?sent by the System\s*:\s*(?<date>\d{2}/\d{2}/\d{2})\s+'
            r'(?<time>\d{2}:\d{2}))?',
        payeeFrom: (_) => 'Card Refund',
        category: 'Refund',
      ),
      // Credit card: "INR 58 spent at Sample Store on 09/04/26 at 09:01:05
      //  using your Kotak Credit Card x5544." (also "spent on Swiggy").
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt spent (?:at|on) (?<payee>.+?) on (?<date>\\d{2}/\\d{2}/\\d{2,4}) '
            r'at (?<time>\d{1,2}:\d{2}:\d{2}) using your Kotak (?:Credit|Debit) '
            r'Card X*(?<acct>\d{4})',
      ),
      // Paying a card bill from the Kotak account through Kotak811: "Your
      //  credit card bill was paid successfully! Bank: ICICI Credit card Card
      //  no: **** 4242 Bill amount: ₹2,345 Paid on: 14 March 2024". Money
      // leaving the account, read as Saraswat's card autodebit is.
      _EmailTemplate(
        'Card bill',
        TransactionType.debit,
        r'credit card bill was paid successfully!?\s*Bank\s*:\s*.+?\s*'
            r'Card no\s*:\s*[*X\s]*\d{4}\s*Bill amount\s*:\s*'
            '$_amt'
            r'\s*Paid on\s*:\s*(?<date>\d{1,2} [A-Za-z]+ \d{4})',
        payeeFrom: (_) => 'Credit Card Bill',
      ),
      // Paying the Kotak credit card itself — not income, as for AU: "Thank
      //  you for your payment of Rs.2537.75 for your Kotak Credit Card ending
      //  with xx7291 on 14-Mar-2025."
      _EmailTemplate.skip(
        'card bill payment',
        r'Thank you for your payment of (?:Rs\.?|INR|₹)\s*[\d,.]+ for your '
            r'Kotak Credit Card',
      ),
      // Not read: Kotak811's "Your transaction for INR 4321.00 has been
      // processed successfully" and its "Transaction Successful" grid. The
      // other parser books the first as a debit and the second as a credit;
      // they name no direction, so they wait for a real email.
    ],
    // IndusInd: the UPI account alert is real (both directions, forwarded
    // 2026-12-08); every other shape is still built from the other parser's
    // regex alone, and stays in the review queue.
    'IndusInd': [
      // "Your IndusInd Bank Account No. 10XXXXXX4821 has been Debited for
      //  INR 6,000.00 towards UPI/634100067890/DR/amit/MAHB/sk4410-3@okaxis .
      //  The balance available in your Account is INR …"
      // The narration is UPI/<ref>/<DR|CR>/<name>/<other bank>/<VPA>, a
      // credit's with "/UPI" after it, and a space before the full stop.
      // The name is cut to four letters ("ROHI", "amit"), so the VPA names
      // the payee, as it does in IndusInd's SMS for the same account. No
      // date: the row takes the email's time, sent within the minute.
      for (final (dir, type) in [
        ('Debited', TransactionType.debit),
        ('Credited', TransactionType.credit),
      ])
        _EmailTemplate(
          'UPI ${dir == 'Debited' ? 'debit' : 'credit'}',
          type,
          r'IndusInd (?:Bank )?Account (?:No\.\s*)?[\dX]*?(?<acct>\d{4}) '
              'has been $dir for $_amt towards '
              r'(?<payee>UPI/(?<ref>\d{12})/(?:DR|CR)/(?<name>[^/]*)/[^/]*/'
              r'(?<vpa>[^/\s]+@[^/\s]+)(?:/[^/\s]*)*)'
              r'\s*\.\s*(?:The balance|Call\s|$)',
          payeeFrom: (m) =>
              EmailAlertParser._vpaName(m.namedGroup('vpa')) ??
              EmailAlertParser._cleanPayee(m.namedGroup('name')),
          confirmed: true,
        ),
      // Any other narration ("N/<UTR>/<IFSC>/<NAME>" for NEFT): the same
      // sentence, but how IndusInd spells it is still a guess.
      for (final (dir, type) in [
        ('Debited', TransactionType.debit),
        ('Credited', TransactionType.credit),
      ])
        _EmailTemplate(
          'Account ${dir == 'Debited' ? 'debit' : 'credit'}',
          type,
          r'IndusInd (?:Bank )?Account (?:No\.\s*)?[\dX]*?(?<acct>\d{4}) '
              'has been $dir for $_amt towards (?<payee>.+?)'
              r'\.\s*(?:The balance|Call\s|$)',
          payeeFrom: (m) =>
              EmailAlertParser._indusindNarration(m.namedGroup('payee')),
        ),
      // "A transaction on your IndusInd Bank Credit Card ending 1234 for INR
      //  500.00 on 15-01-2026 10:30:00 am at SAMPLE MERCHANT is Approved."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        r'transaction on your IndusInd Bank Credit Card ending (?<acct>\d{4}) '
            'for $_amt on '
            r'(?<date>\d{2}-\d{2}-\d{4}) (?<time>\d{1,2}:\d{2}:\d{2}\s*[ap]\.?m\.?) '
            r'at (?<payee>.+?) is Approved',
      ),
      _EmailTemplate.skip(
        'card bill payment',
        r'Payment of (?:Rs\.?|INR|₹)\s*[\d,.]+ towards your IndusInd Bank '
            r'Credit Card',
      ),
    ],
    'YES': [
      // "INR 1,234.56 has been spent on your YES BANK Credit Card ending with
      //  1234 at SAMPLE MERCHANT on 15-01-2026 at 08:30:15 pm."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt has been spent on your YES BANK Credit Card ending with '
            r'(?<acct>\d{4}) at (?<payee>.+?) on (?<date>\d{2}-\d{2}-\d{4}) at '
            r'(?<time>\d{1,2}:\d{2}:\d{2}\s*[ap]\.?m\.?)',
      ),
      // "An amount of INR 4,321.00 has been credited to your A/C. No. XX9999
      //  on 15-JAN-2026 09:15:45 on account of NEFT:SAMP0000000000/From:Mr.
      //  JANE DOE. Available Balance on …" — and "debited to your A/C".
      for (final (dir, type) in [
        ('debited', TransactionType.debit),
        ('credited', TransactionType.credit),
      ])
        _EmailTemplate(
          'Account ${dir == 'debited' ? 'debit' : 'credit'}',
          type,
          'An amount of $_amt has been $dir (?:to|from) your\\s+A/C\\.?\\s*'
              r'No\.?\s*X*(?<acct>\d{3,6}) on '
              r'(?<date>\d{1,2}-[A-Za-z]{3}-\d{2,4})(?:\s+(?<time>\d{2}:\d{2}:\d{2}))?'
              r' on account of (?<payee>.+?)(?:\.?\s+(?:Available Balance|For any '
              r'clarifications|This service)|\.?$)',
          payeeFrom: (m) => EmailAlertParser._yesNarration(m.namedGroup('payee')),
        ),
      // The second email about an RTGS the account alert already recorded:
      // "RTGS Transaction with reference number … for INR 12,345.00 has been
      //  credited to the beneficiary account number …". As HDFC's.
      _EmailTemplate.skip(
        'repeat notice',
        r'RTGS Transaction with reference number \S+ for INR [\d,.]+ has been '
            r'credited to the beneficiary',
      ),
    ],
    'IDFC': [
      // "Transaction Successful! INR 100.00 spent on your IDFC FIRST BANK
      //  Credit Card ending XX0000 at SAMPLE MERCHANT on 01 SEP 2026."
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        '$_amt spent on your IDFC FIRST BANK Credit Card ending '
            r'X*(?<acct>\d{4}) at (?<payee>.+?) on '
            r'(?<date>\d{1,2} [A-Za-z]{3,9} \d{4})',
      ),
      // "Transaction of INR 500.00 done at SAMPLE MERCHANT on 15 JAN 2026 has
      //  been reversed to your IDFC FIRST Bank Credit Card ending XX0000."
      _EmailTemplate(
        'Credit card refund',
        TransactionType.credit,
        'Transaction of $_amt done at (?<payee>.+?) on '
            r'(?<date>\d{1,2} [A-Za-z]{3,9} \d{4}) has been reversed to your '
            r'IDFC FIRST Bank Credit Card ending X*(?<acct>\d{4})',
        category: 'Refund',
      ),
      // Account alerts. From the other parser's regex and docstring only, no
      // sample: "Your A/C XXXXXXX1234 has been credited with INR 50,000.00 on
      //  15-01-2026 10:30:00 vide RTGS payment reference … received from
      //  ACME LTD." / "… debited by INR … paid to …". A 12-digit reference
      // is a UPI one, kept for pairing with the SMS.
      _EmailTemplate(
        'Account credit',
        TransactionType.credit,
        r'Your A/C X*\d*?(?<acct>\d{4}) has been credited with '
            '$_amt on '
            r'(?<date>\d{2}-\d{2}-\d{4})\s+(?<time>\d{2}:\d{2}:\d{2}) vide \w+ '
            r'payment reference (?:(?<ref>\d{12})\b|\S+) received from '
            r'(?<payee>.+?)\.(?:\s|$)',
      ),
      _EmailTemplate(
        'Account debit',
        TransactionType.debit,
        r'Your A/C X*\d*?(?<acct>\d{4}) has been debited by '
            '$_amt on '
            r'(?<date>\d{2}-\d{2}-\d{4})\s+(?<time>\d{2}:\d{2}:\d{2}) vide \w+ '
            r'payment reference (?:(?<ref>\d{12})\b|\S+) paid to '
            r'(?<payee>.+?)\.(?:\s|$)',
      ),
      // Paying the IDFC card itself: "Payment of Rs. 1,234.56 was received on
      //  your FIRST Wealth Credit Card…" / "… was credited towards your IDFC
      //  FIRST Bank Credit Card…". Not income.
      _EmailTemplate.skip(
        'card bill payment',
        r'Payment of (?:Rs\.?|INR|₹)\s*[\d,.]+ was (?:received on|credited '
            r'towards) your .{0,40}?Credit Card',
      ),
      // "Your beneficiary NAME has received ₹12,345.00 … via NEFT UTR …": the
      // second email about a transfer the account alert (or SMS) recorded.
      _EmailTemplate.skip(
        'repeat notice',
        r'Your beneficiary .+? has received (?:Rs\.?|INR|₹)',
      ),
    ],

    // ── US banks (USD books only), every template PUBLIC ─────────────────
    // Pinned by us_public_alerts.json, whose samples keep each bank's
    // wording with invented merchants, amounts and card digits. Dates are
    // month first; a time with a US zone ("ET") becomes the phone's time.
    'Chase': [
      // Today's alert, the same layout in public samples from Apr 2023 and
      // Oct 2026: "You made a $64.18 transaction Account Chase Freedom
      //  Unlimited Visa (...1234) Date Oct 14, 2026 at 6:12 PM ET Merchant
      //  GREEN VALLEY MARKET Amount $64.18".
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        'You made an? $_usd transaction'
            r'\s*Account\s*.+?\(\.{3}(?<acct>\d{4})\)\s*Date\s*'
            '$_usDate at $_usTime'
            r'\s*Merchant\s*(?<payee>.+?)\s*Amount\b',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
      // The older wording (2018 samples): "…your credit card account ending
      //  in 0000. … A charge of ($USD) 7.84 at Subway Restaurant has been
      //  authorized on 08/29/2018 4:04:23 PM EDT."
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'account ending in (?<acct>\d{4})\b.*?A charge of '
            '$_usd'
            r' at (?<payee>.+?) has been authorized on '
            '$_usDate $_usTime',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
      // "…your account ending in 1234. A $0.75 debit card transaction to
      //  SUBWAY RESTAURANT on 08/29/2018 4:05:01 PM EDT exceeded your $0.00
      //  set Alert limit."
      _EmailTemplate(
        'Debit card',
        TransactionType.debit,
        r'account ending in (?<acct>\d{4})\b.*?\bA '
            '$_usd'
            r' debit card transaction to (?<payee>.+?) on '
            '$_usDate $_usTime'
            r'\s*exceeded',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Bank of America': [
      // "…a credit card transaction was made above your chosen alert limit
      //  Amount: $29.53 Credit card: Bank of America Credit Visa ending in -
      //  3273 Where: at SUPERS #240 SHERWOOD WI Type: RETAIL … Transaction
      //  date: August 29, 2018". A debit card is assumed to say so.
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'(?:credit|debit) card transaction was made above your chosen alert '
            r'limit\s*Amount:\s*'
            '$_usd'
            r'\s*(?:Credit|Debit) card:\s*.+? ending in\s*-?\s*(?<acct>\d{4})'
            r'\s*Where:\s*(?:at\s+)?(?<payee>.+?)\s*Type:.*?Transaction date:\s*'
            '$_usDate',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Wells Fargo': [
      // The older purchase alert (2018 sample): "Credit card
      //  XXXX-XXXX-XXXX-1111 Purchase amount 24.23 USD Purchase location at
      //  TRUE VALUE #0023 in DESTIN USA Date 08/30/2018". Skwad reports (Dec
      //  2026) that today's alert names no merchant; it has no template yet.
      _EmailTemplate(
        'Credit card',
        TransactionType.debit,
        r'Credit card\W*(?:X{4}-){3}(?<acct>\d{4})\W*Purchase amount\W*\$?'
            r'(?<amount>\d[\d,]*(?:\.\d{1,2})?)\s*USD\W*Purchase location\W*'
            r'(?:at\s+)?(?<payee>.+?)(?:\s+in\s+[A-Z][A-Z .]*?)?\W*Date\W*'
            '$_usDate',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Citi': [
      // The older alert (2018 sample): "Account #: XXXX3184 $2.04 at CORNER
      //  STORE 1234 HOUSTON US on 08/29/2018, 11:40 AM ET exceeds the $0.00
      //  transaction amount you've specified." Skwad reports today's names
      //  no merchant; it has no template yet.
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'Account #:\s*X*(?<acct>\d{4})\s*'
            '$_usd'
            r' at (?<payee>.+?) on '
            '$_usDate'
            r',?\s*'
            '$_usTime'
            r'\s*exceeds',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Capital One': [
      // "As requested, we're notifying you that on June 03, 2025, at UNITED
      //  AIRLINES, a pending authorization or purchase in the amount of
      //  $2,169.00 was placed or charged on your Capital One VENTURE
      //  account." — the wording copies of it in 2025 phishing reproduce.
      // The card's last four, when the alert names them, are read too.
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'notifying you that on '
            '$_usDate'
            r',? at (?<payee>.+?), a pending authorization or purchase in the '
            r'amount of '
            '$_usd'
            r' was placed or charged on your Capital One\b'
            r'(?:[^.]*?ending in (?<acct>\d{4}))?',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Discover': [
      // The older alert (2018 sample): "…your Discover card purchase or cash
      //  advance exceeds the amount you have set Merchant: SUBWAY RESTAURANT
      //  E Amount: $2.93 Date: August 30, 2018".
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'Discover card purchase or cash advance exceeds the amount you have '
            r'set\s*Merchant:\s*(?<payee>.+?)\s*Amount:\s*'
            '$_usd'
            r'\s*Date:\s*'
            '$_usDate',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'Amex': [
      // "Large Purchase Approved" (a real alert forwarded as text, Sep 2026,
      //  in a public test file; the same layout in a printed one, Nov 2025):
      //  "Account Ending: 51006 There was a large purchase on your Card Dear
      //  …, As you requested, we're letting you know that this purchase was
      //  more than $1.00. You can change the dollar amount of these large
      //  purchase notifications online. ISLAND PACKERS $144.00* Sun, Sep 27,
      //  2026". The $1.00 is the person's alert threshold, not the purchase:
      //  the purchase is the figure with the footnote star. The card number
      //  has five digits and comes before the greeting (see alertText).
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'(?:Account Ending: ?(?<acct>\d{4,5})\b.*?)?'
            r'letting you know that this purchase was more than \$[\d,.]+'
            r'.*?large purchase notifications online\.?\W*'
            r'(?<payee>.+?)\s*\$\s*(?<amount>\d[\d,]*\.\d{2})\s*\*\s*'
            r'(?:[A-Za-z]{3},\s*)?'
            '$_usDate',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
    'U.S. Bank': [
      // Known only from one person's working parser (2025), which reads
      //  "charged $12.34 at MERCHANT. A…" out of these alerts; the sentence
      //  around it is not published, so neither card digits nor a date are
      //  read (the row keeps the mailbox's clock). An alert that names no
      //  merchant does not fit and is kept for a later reader.
      _EmailTemplate(
        'Card purchase',
        TransactionType.debit,
        r'\bcharged \$(?<amount>\d[\d,]*\.\d{2})\s*at (?<payee>.+?)\.(?:\s|$)',
        payeeFrom: (m) => EmailAlertParser._usPayee(m.namedGroup('payee')),
      ),
    ],
  };

  /// The payee in a YES Bank account alert's "on account of …":
  /// "NEFT:SAMP0000000000/From:Mr. JANE DOE", "IMPS:600000000000/Mr JANE
  /// DOE", "RTGS:YESBR…/Mr JANE DOE" → the name; anything else ("CHQ DEP
  /// TESTBANK 14-JAN-26 …") is read as a narration.
  static String? _yesNarration(String? info) {
    if (info == null || info.trim().isEmpty) return null;
    final rail = RegExp(r'^(?:RTGS|NEFT|IMPS):[A-Z0-9]{8,}/(?:From:)?(.+)$',
            caseSensitive: false)
        .firstMatch(info.trim());
    if (rail != null) return _cleanPayee(rail.group(1));
    return _iciciInfoName(info);
  }

  /// The payee in an IndusInd account alert's "towards …":
  /// "UPI/612345678901/DR/RAVI KUM/HDFC/ravi@okhdfc" → the (cut) name;
  /// `N/<UTR>/<IFSC>/<NAME>` (NEFT) → the name; anything else is read as a
  /// narration.
  static String? _indusindNarration(String? info) {
    if (info == null || info.trim().isEmpty) return null;
    final s = info.trim();
    final upi = RegExp(r'^UPI/\d{6,}/(?:DR|CR)/([^/]+)', caseSensitive: false)
        .firstMatch(s);
    if (upi != null) return _cleanPayee(upi.group(1));
    final neft = RegExp(r'^N/[^/]+/[A-Z]{4}0[A-Z0-9]{6}/([^/]+)',
            caseSensitive: false)
        .firstMatch(s);
    if (neft != null) return _cleanPayee(neft.group(1));
    return _iciciInfoName(s);
  }

  /// The rest of an NKGSB UPI alert after "on": the date, then
  /// `UPI/DEBIT|CREDIT/<12-digit ref>/<VPA>/<name>`, then the balance.
  static const String _nkgsbUpi = r'(?<date>\d{2}-\d{2}-\d{2,4}) '
      r'(?<payee>UPI/(?:DEBIT|CREDIT)/(?<ref>\d{12})/(?<vpa>[^/\s]*)'
      r'(?:/.*?)?)\.?\s*Clr bal';

  /// The rest of any other NKGSB account alert after "on": the date, the
  /// narration ("ATM 06-12-2026 202425 SRNABHYUDAY NAGAR"), the balance.
  static const String _nkgsbNarrated =
      r'(?<date>\d{2}-\d{2}-\d{2,4}) (?<payee>.+?)\.?\s*Clr bal';

  /// The payee in an NKGSB alert's narration.
  /// "UPI/DEBIT/634038082808/7020166556@upi/Master HARSH" → the name after
  /// the VPA ("Master" is UPI's title for a minor's account, dropped); with
  /// no name, null, and the template's VPA names it. An ATM narration
  /// (`ATM <date> <id> <place>`) → "ATM", as the SMS reader names a
  /// withdrawal. Anything else is read as a narration.
  static String? _nkgsbNarration(String? info) {
    if (info == null || info.trim().isEmpty) return null;
    final s = info.trim();
    final upi = RegExp(r'^UPI/(?:DEBIT|CREDIT)/\d{6,}/[^/]*/(.*)$',
            caseSensitive: false)
        .firstMatch(s);
    if (upi != null) {
      final name = upi
          .group(1)!
          .replaceFirst(RegExp(r'^Master\s+', caseSensitive: false), '')
          .trim();
      return name.isEmpty ? null : _cleanPayee(name);
    }
    if (RegExp(r'^UPI/', caseSensitive: false).hasMatch(s)) return null;
    if (RegExp(r'^ATM\b', caseSensitive: false).hasMatch(s)) {
      return SmsParserService.payeeAtm;
    }
    return _iciciInfoName(s);
  }

  /// A US card alert's merchant, as the statement importer shows the same
  /// descriptor: the brand's own name when it is a listed one, otherwise the
  /// line without its store number and location ("SUPERS #240 SHERWOOD WI"
  /// → "Supers", "TST* LEYE - ABA - CH" → the restaurant).
  static String? _usPayee(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    return GlobalMerchants.displayName(raw.trim()) ?? _cleanPayee(raw);
  }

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
        // Kotak: "UPI Reference Number (RRN): 999888777666".
        r'|UPI Reference Number(?:\s*\(RRN\))?\s*:?'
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
  /// month-first "Dec 06, 2026" → that day. All-number dates are day first,
  /// or month first ("08/29/2026") for a bank in [monthFirst] country.
  static DateTime? _readDate(String raw, {bool monthFirst = false}) {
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
    } else if (monthFirst &&
        int.tryParse(parts[0]) != null &&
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
  ///
  /// [us] is a US bank's alert: all-number dates are month first, and a
  /// time in a US zone ("6:12 PM ET") is moved to the phone's own clock, so
  /// a Californian's lunch is not filed three hours late.
  static DateTime _when(String? date, String? time, DateTime receivedAt,
      {bool us = false}) {
    final day = date == null ? null : _readDate(date, monthFirst: us);
    if (day == null) return receivedAt;
    if (time != null) {
      // "17:24:30", a 12-hour "08:11:33 am" / "02:42:33 pm", or ICICI's
      // minutes-only "23:02" / "10:15 am"; a US "4:04:23 PM EDT".
      final m = RegExp(
              r'(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(?:([ap])\.?m?\.?)?'
              r'(?:\s*\b([ECMP])([SD])?T\b)?',
              caseSensitive: false)
          .firstMatch(time);
      if (m != null) {
        var hour = int.parse(m.group(1)!);
        final half = m.group(4)?.toLowerCase();
        if (half == 'p' && hour < 12) hour += 12;
        if (half == 'a' && hour == 12) hour = 0;
        final wall = DateTime(day.year, day.month, day.day, hour,
            int.parse(m.group(2)!), int.parse(m.group(3) ?? '0'));
        final zone = m.group(5);
        return us && zone != null ? _fromUsZone(wall, zone, m.group(6)) : wall;
      }
    }
    return DateTime(day.year, day.month, day.day, receivedAt.hour,
        receivedAt.minute, receivedAt.second);
  }

  /// Hours behind UTC, in standard time, of the US zones alerts name.
  static const Map<String, int> _usZoneHours = {
    'E': 5, 'C': 6, 'M': 7, 'P': 8,
  };

  /// [wall], a time on the clock of US zone [letter] ("E" for ET), as the
  /// phone's local time. "EDT" and "EST" say which half of the year; a bare
  /// "ET" follows the US rule. Worked out in UTC throughout: a local
  /// date's own DST change must not move the answer by an hour.
  static DateTime _fromUsZone(DateTime wall, String letter, String? sd) {
    final behind = _usZoneHours[letter.toUpperCase()]!;
    final summer =
        sd == null ? _usSummerTime(wall) : sd.toUpperCase() == 'D';
    return DateTime.utc(wall.year, wall.month, wall.day, wall.hour,
            wall.minute, wall.second)
        .add(Duration(hours: behind - (summer ? 1 : 0)))
        .toLocal();
  }

  /// Whether a US wall-clock time falls in daylight saving time: from 2 am
  /// on the second Sunday of March to 2 am on the first Sunday of November.
  static bool _usSummerTime(DateTime wall) {
    DateTime sunday(int month, int nth) {
      final first = DateTime.utc(wall.year, month);
      final day = 1 + (DateTime.sunday - first.weekday) % 7 + 7 * (nth - 1);
      return DateTime.utc(wall.year, month, day, 2);
    }

    final at = DateTime.utc(
        wall.year, wall.month, wall.day, wall.hour, wall.minute);
    return !at.isBefore(sunday(3, 2)) && at.isBefore(sunday(11, 1));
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

  /// Whether a real email has confirmed this shape. Null (the default)
  /// leaves it to [_EmailBank.confirmed]. False marks a PUBLIC shape in a
  /// bank whose other templates come from real email; true, a shape a real
  /// email confirmed in a bank still known mostly from public samples
  /// (ICICI's iMobile UPI payment). Rows of an unconfirmed shape go to the
  /// review queue ([ReviewReasons.unconfirmedFormat]).
  final bool? confirmed;

  _EmailTemplate(
    this.rail,
    this.type,
    String pattern, {
    this.payeeIsNarration = false,
    this.category,
    this.payeeFrom,
    this.confirmed,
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
        confirmed = true,
        skipReason = reason;

  String? _group(RegExpMatch m, String name) =>
      m.groupNames.contains(name) ? m.namedGroup(name) : null;

  EmailAlertResult? build(
    RegExpMatch m,
    String body,
    String sender,
    String bank,
    DateTime receivedAt, {
    bool confirmedBank = true,
    AppCurrency currency = AppCurrency.inr,
  }) {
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
    // A built payee ("RTGS to A/c XX7848") names no merchant to read. A
    // merchant abroad is looked up among merchants abroad only, as the
    // statement importer does: Indian keywords hide in US names.
    final india = currency.indiaFeatures;
    final category = this.category ??
        ((named == null || rawPayee == null)
            ? null
            : india
                ? SmsParserService.detectCategoryForName(rawPayee)
                : GlobalMerchants.categoryFor(rawPayee));
    final reasons = [
      if (payeeUnknown) ReviewReasons.payeeUnknown,
      // Read with a shape known only from someone else's email: it goes to
      // the review queue until a real one confirms the template.
      if (!(confirmed ?? confirmedBank)) ReviewReasons.unconfirmedFormat,
    ];

    return EmailAlertResult._(
      TransactionModel(
        amount: amount,
        type: type,
        sender: sender,
        message: body,
        detectedAt: EmailAlertParser._when(
            _group(m, 'date'), _group(m, 'time'), receivedAt,
            us: currency == AppCurrency.usd),
        accountInfo: acct == null ? null : 'XX$acct',
        merchantName: payee,
        category: category,
        isClassified: category != null,
        parseSource: '$bank email · $rail',
        reviewReasons: reasons.isEmpty ? null : reasons.join(','),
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

  /// False while the templates of this bank come from someone else's
  /// published email, not from a real one in a Budgetify user's mailbox:
  /// their rows go to the review queue. A template a real email confirmed
  /// says `confirmed: true` itself. Set this true when real mail confirms
  /// the bank's everyday shapes (and mark any still unconfirmed one by one).
  final bool confirmed;

  /// The currency its alerts are in, and so the books they may be read into:
  /// amounts are stored without a unit, so a US bank's $40 read into rupee
  /// books would be ₹40.
  final AppCurrency currency;

  const _EmailBank({
    required this.id,
    required this.name,
    required this.domains,
    required this.alertMailbox,
    this.confirmed = true,
    this.currency = AppCurrency.inr,
  });
}
