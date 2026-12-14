import 'dart:convert';
import 'dart:io';

import 'package:budget_tracker/l10n/money.dart';
import 'package:budget_tracker/models/transaction_model.dart';
import 'package:budget_tracker/services/bank_directory.dart';
import 'package:budget_tracker/services/email_alert_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// Gmail's own Authentication-Results line for a genuine HDFC alert, as it
/// appears on the real 2026-11-23 UPI email.
const _gmailPass = 'mx.google.com; '
    'dkim=pass header.i=@hdfcbank.bank.in header.s=acls03 header.b=uSfCt2me; '
    'spf=pass (google.com: domain of x@comm2.hdfcbank.bank.in designates '
    '54.240.100.199 as permitted sender) smtp.mailfrom=x@comm2.hdfcbank.bank.in; '
    'dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=hdfcbank.bank.in';

/// The footer every HDFC alert ends with, as text. It is NOT part of the
/// fixture bodies, so each sample is also read with it put back.
const _footer =
    '\n\nFor more details on Service charges and Fees, click here.\n\n© HDFC Bank';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/emails/hdfc_alerts.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final samples = (fixture['samples'] as List).cast<Map<String, dynamic>>();
  final received = DateTime(2026, 11, 28, 9, 15);

  // Every real alert corpus, with the bank its rows must file under,
  // whether its rows are read by a template no real email has confirmed
  // (so each goes to the review queue), and the books' currency it is read
  // into. A sample can override the confirmation with `"unconfirmed"`, and
  // the bank with `"bank"` / `"bankName"`, in its `expected`.
  const corpora = [
    ('hdfc_alerts.json', 'HDFC', 'HDFC Bank', false, AppCurrency.inr),
    // HDFC shapes known only from public, anonymised alerts.
    ('hdfc_public_alerts.json', 'HDFC', 'HDFC Bank', true, AppCurrency.inr),
    // ICICI: the shapes a real email confirmed (iMobile UPI payment), then
    // those known only from public, anonymised alerts.
    ('icici_alerts.json', 'ICICI', 'ICICI Bank', false, AppCurrency.inr),
    ('icici_public_alerts.json', 'ICICI', 'ICICI Bank', true, AppCurrency.inr),
    // SBI and SBI Card, known only from public, anonymised alerts so far.
    ('sbi_public_alerts.json', 'SBI', 'State Bank of India', true,
        AppCurrency.inr),
    ('au_alerts.json', 'AU', 'AU Small Finance Bank', false, AppCurrency.inr),
    ('saraswat_alerts.json', 'Saraswat', 'Saraswat Co-operative Bank', false,
        AppCurrency.inr),
    // The 2026-12-07 batch, every one known only from public alerts.
    ('axis_public_alerts.json', 'Axis', 'Axis Bank', true, AppCurrency.inr),
    ('kotak_public_alerts.json', 'Kotak', 'Kotak Mahindra Bank', true,
        AppCurrency.inr),
    // IndusInd: the UPI account alert a real email confirmed, then the
    // shapes known only from someone else's regexes.
    ('indusind_alerts.json', 'IndusInd', 'IndusInd Bank', false,
        AppCurrency.inr),
    ('indusind_public_alerts.json', 'IndusInd', 'IndusInd Bank', true,
        AppCurrency.inr),
    ('yes_public_alerts.json', 'YES', 'YES Bank', true, AppCurrency.inr),
    ('idfc_public_alerts.json', 'IDFC', 'IDFC FIRST Bank', true,
        AppCurrency.inr),
    ('nkgsb_alerts.json', 'NKGSB', 'NKGSB Co-operative Bank', false,
        AppCurrency.inr),
    // US banks, every one known only from public alerts and read into
    // dollar books only. Each sample names its own bank.
    ('us_public_alerts.json', '', '', true, AppCurrency.usd),
  ];
  for (final (file, corpusBankId, corpusBankName, publicOnly, books)
      in corpora) {
    group('every real alert in $file', () {
      final corpus = ((jsonDecode(
        File('test/fixtures/emails/$file').readAsStringSync(),
      ) as Map<String, dynamic>)['samples'] as List)
          .cast<Map<String, dynamic>>();
      for (final s in corpus) {
        final expected = s['expected'] as Map<String, dynamic>;
        final bankId = (expected['bank'] as String?) ?? corpusBankId;
        final bankName = (expected['bankName'] as String?) ?? corpusBankName;
        for (final withFooter in [false, true]) {
          final label = '${s['id']}${withFooter ? ' (footer left in)' : ''}';
          test(label, () {
            final result = EmailAlertParser.parseText(
              from: s['from'] as String,
              text: '${s['body']}${withFooter ? _footer : ''}',
              receivedAt: received,
              books: books,
            );
            if (expected['kind'] == 'ignore') {
              expect(result.transaction, isNull,
                  reason: expected['why'] as String);
              return;
            }
            final t = result.transaction;
            expect(t, isNotNull, reason: result.skipped);
            expect(t!.type.name, expected['type']);
            expect(t.amount, closeTo((expected['amount'] as num).toDouble(), 0.001));
            expect(t.accountInfo, expected['account']);
            expect(
              t.merchantName?.toLowerCase(),
              contains((expected['payee'] as String).toLowerCase()),
            );
            expect(t.merchantName, isNot('Bank Charges'));
            // A zoned time ("12:41 PM ET") is one instant, wherever the
            // phone is; anything else is a local date.
            if (expected['utc'] != null) {
              expect(t.detectedAt.toUtc(),
                  DateTime.parse(expected['utc'] as String));
            } else {
              final date = DateTime.parse(expected['date'] as String);
              expect(
                DateTime(
                    t.detectedAt.year, t.detectedAt.month, t.detectedAt.day),
                date,
              );
            }
            if (expected['time'] != null) {
              final hms = (expected['time'] as String).split(':').map(int.parse);
              expect(
                [t.detectedAt.hour, t.detectedAt.minute, t.detectedAt.second],
                hms.toList(),
              );
            }
            if (expected['ref'] != null) expect(result.upiRef, expected['ref']);
            // Every template-read row is a clean parse: no review flag but
            // the unconfirmed-format one a public-only template adds, a
            // bank-email provenance line, and an EMAIL: sender that still
            // files under its bank.
            final unconfirmed =
                (expected['unconfirmed'] as bool?) ?? publicOnly;
            expect(
              t.reviewReasons,
              unconfirmed ? ReviewReasons.unconfirmedFormat : isNull,
            );
            // "SBI email · …", or for SBI Card's own mail "SBI Card email · …".
            expect(t.parseSource, startsWith(bankId));
            expect(t.parseSource, contains(' email · '));
            expect(EmailAlertParser.isEmailSender(t.sender), isTrue);
            expect(BankDirectory.forSender(t.sender).name, bankName);
            // Only the alert paragraph is stored — never the footer.
            expect(t.message, isNot(contains('Service charges')));
          });
        }
      }
    });
  }

  group('other banks are refused until they have templates', () {
    // notes/email-alert-formats.md: public samples from other banks, kept
    // for the next templates. Until a bank is added, its
    // emails must produce nothing — and the look-alike marketing never.
    final others = (jsonDecode(
      File('test/fixtures/emails/other_banks.json').readAsStringSync(),
    ) as Map<String, dynamic>)['samples'] as List;
    for (final s in others.cast<Map<String, dynamic>>()) {
      test(s['id'] as String, () {
        final r = EmailAlertParser.parseText(
          from: s['from'] as String,
          text: s['body'] as String,
          receivedAt: received,
        );
        expect(r.transaction, isNull);
        expect(r.skipped, 'untrusted sender');
      });
    }
  });

  group('payee details', () {
    Map<String, dynamic> sample(String id) =>
        samples.firstWhere((s) => s['id'] == id);

    TransactionModel read(String id) => EmailAlertParser.parseText(
          from: sample(id)['from'] as String,
          text: sample(id)['body'] as String,
          receivedAt: received,
        ).transaction!;

    test('honorific is dropped from a truncated UPI name', () {
      expect(read('upi_debit_truncated_name_100').merchantName,
          'Ramesh Chandra Sh');
    });

    test('UPI credit reads the account, not the sender VPA digits', () {
      // The SMS parser took "XX5209" from "(VPA: ******5209@upi)".
      expect(read('upi_credit_new_template_78').accountInfo, 'XX9463');
    });

    test('narration fields keep only the name', () {
      expect(read('account_debit_flywire_lakh_grouping').merchantName,
          'Flywire');
      expect(read('deposit_rd_closure_30358').merchantName, 'Rd Closure');
    });

    test('a person is not filed under a merchant keyword hiding in the name',
        () {
      // "VI " (Vodafone Idea) sits inside "RAVI SURESH".
      expect(read('upi_debit_person_unmasked_vpa').category, isNull);
      expect(read('upi_debit_old_template_580').category, isNull);
    });

    test('a known merchant name is still categorised', () {
      final r = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: 'Dear Customer, Rs.240.00 is debited from your account ending '
            '9463 towards VPA swiggy.stores@axb (SWIGGY LIMITED) on 01-12-26. '
            'UPI transaction reference no.: 133300000002.',
        receivedAt: received,
      );
      expect(r.transaction!.category, 'Food & Dining');
      expect(r.transaction!.isClassified, isTrue);
    });

    test("ICICI's iMobile alert is stored without its helplines", () {
      final s = (jsonDecode(
        File('test/fixtures/emails/icici_alerts.json').readAsStringSync(),
      ) as Map<String, dynamic>)['samples'][0] as Map<String, dynamic>;
      final t = EmailAlertParser.parseText(
        from: s['from'] as String,
        text: s['body'] as String,
        receivedAt: received,
      ).transaction!;
      expect(
        t.message,
        'Dear Customer, You have successfully made a UPI payment of ₹1,000 '
        'using the iMobile app to ROHAN VASANTRAO PATIL. The payment was '
        'initiated from your ICICI bank account XXXXXXXX4417 through '
        'transaction ID 111400123456 on Dec 06, 2026 at 09:44 PM.',
      );
    });

    test('an iMobile payment to a bare VPA is named after the VPA', () {
      final r = EmailAlertParser.parseText(
        from: 'customernotification@icici.bank.in',
        text: 'Dear Customer, You have successfully made a UPI payment of '
            '₹240 using the iMobile app to swiggy.stores@icici. The payment '
            'was initiated from your ICICI bank account XXXXXXXX4417 through '
            'transaction ID 111400123457 on Dec 07, 2026 at 01:05 PM.',
        receivedAt: received,
      );
      final t = r.transaction!;
      expect(t.merchantName?.toLowerCase(), contains('swiggy'));
      expect(t.reviewReasons, isNull);
      expect(r.upiRef, '111400123457');
      expect([t.detectedAt.hour, t.detectedAt.minute], [13, 5]);
    });

    test('a card reversal is a refund credit', () {
      final t = read('credit_card_refund_484');
      expect(t.type, TransactionType.credit);
      expect(t.category, 'Refund');
    });

    test('a UPI alert naming nobody falls back to the payee placeholder', () {
      final r = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: 'Dear Customer, Rs.40.00 is debited from your account ending '
            '9463 towards VPA ******1234@ybl () on 01-12-26. UPI transaction '
            'reference no.: 133300000001.',
        receivedAt: received,
      );
      expect(r.transaction!.merchantName, 'UPI Transfer');
      expect(r.transaction!.reviewReasons, ReviewReasons.payeeUnknown);
    });

    test('an unknown HDFC shape is skipped, not guessed', () {
      // The SMS fallback this replaced read an outgoing RTGS confirmation
      // ("Credited to beneficiary A/c") as ₹2.6 lakh of income.
      final r = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: 'Dear Customer, Rs.450.00 has been debited from your HDFC Bank '
            'account XX9463 for a NEW KIND OF PAYMENT on 01-12-26. Warm '
            'regards, HDFC Bank',
        receivedAt: received,
      );
      expect(r.transaction, isNull);
      expect(r.skipped, 'no template');
    });

    test('an RTGS is recorded once, from its first email', () {
      // HDFC sends two emails per transfer. The first names the user's
      // account and the payee; the second ("completed", naming only the
      // beneficiary's account) was the one read until 2026-12-02. Reading
      // both would count the money twice.
      final t = read('rtgs_initiated_260000');
      expect(t.type, TransactionType.debit);
      expect(t.accountInfo, 'XX9463');
      expect(t.merchantName?.toLowerCase(), 'jay boi');
      expect(t.parseSource, 'HDFC email · Transfer');
      final second = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: samples.firstWhere((s) => s['id'] == 'rtgs_sent_260000')['body']
            as String,
        receivedAt: received,
      );
      expect(second.transaction, isNull);
      expect(second.skipped, 'repeat notice');
    });

    test('money into your own PPF is saving, not spending', () {
      final ppf = ((jsonDecode(File('test/fixtures/emails/hdfc_public_alerts.json')
                      .readAsStringSync()) as Map<String, dynamic>)['samples']
                  as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((s) => s['id'] == 'ppf_transfer');
      final t = EmailAlertParser.parseText(
        from: ppf['from'] as String,
        text: ppf['body'] as String,
        receivedAt: received,
      ).transaction!;
      expect(t.merchantName, 'PPF');
      expect(t.category, 'Investments');
    });

    test('NEFT, RD and PE narrations give the name, not the rail', () {
      expect(read('neft_credit_salary').merchantName,
          isNot(anyOf('Neft', 'NEFT')));
      expect(read('rd_instalment_6000').merchantName?.toLowerCase(),
          'rd installment');
      expect(read('pe_deposit').merchantName?.toLowerCase(),
          'online disbursement');
    });

    test('a VPA in the name slot reads as the VPA name', () {
      final r = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: 'Dear Customer, Rs.500.00 is debited from your account ending '
            '9463 towards VPA ravi.patil59@okaxis (ravi.patil59@okaxis) on '
            '01-12-26. UPI transaction reference no.: 133300000003.',
        receivedAt: received,
      );
      expect(r.transaction!.merchantName, 'Ravi Patil59');
    });

    test("a merchant's order number is dropped from the name", () {
      final r = EmailAlertParser.parseText(
        from: 'alerts@hdfcbank.bank.in',
        text: 'Dear Customer, Rs. 99.00 has been debited from your HDFC Bank '
            'Credit Card ending 7471 towards PGS* PGSHARP #80983952 on 02 '
            'Nov, 2026 at 10:11:12.',
        receivedAt: received,
      );
      expect(r.transaction!.merchantName, isNot(contains('#')));
      expect(r.transaction!.merchantName, isNot(contains('8098')));
    });
  });

  group('IndusInd (real mail, 2026-12-08)', () {
    final real = ((jsonDecode(
      File('test/fixtures/emails/indusind_alerts.json').readAsStringSync(),
    ) as Map<String, dynamic>)['samples'] as List)
        .cast<Map<String, dynamic>>();
    final debit = real.firstWhere((s) => s['id'] == 'indusind_upi_debit');
    final debitBody = debit['body'] as String;

    EmailAlertResult read(String body) => EmailAlertParser.parseText(
          from: 'indusind_bank@indusind.com',
          text: body,
          receivedAt: received,
        );

    test('the stored alert stops at the balance', () {
      final message = read(debitBody).transaction!.message;
      expect(message, endsWith('INR 2,450.10.'));
      expect(message, isNot(contains('Relationship Manager')));
      expect(message, isNot(contains('reachus@indusind.com')));
      expect(message, isNot(contains('nearest branch')));
    });

    test('the update-your-details banner is cut wherever it sits', () {
      const banner = 'Please visit your nearest branch or call 1860 267 '
          '7777/ 91 22 4406 6666 to update your details.';
      // Above the greeting, and between the alert and the sign-off.
      final above = read('$banner\n\n$debitBody').transaction!;
      expect(above.message, startsWith('Dear Customer'));
      final alert = debitBody.substring(0, debitBody.indexOf('\n\nFor any'));
      final between = read('$alert\n\n$banner').transaction!;
      expect(between.message, isNot(contains('nearest branch')));
      expect(between.amount, 6000.0);
    });

    test('both spellings of the alert mailbox are trusted', () {
      final pass = _gmailPass.replaceAll('hdfcbank.bank.in', 'indusind.com');
      for (final from in [
        'indusind_bank@indusind.com',
        'IndusInd_Bank@indusind.com',
      ]) {
        expect(EmailAlertParser.isTrusted(from, pass), isTrue, reason: from);
      }
    });

    test('a masked VPA leaves the cut name to name the payee', () {
      final t = read(debitBody.replaceFirst(
              'sk4410-3@okaxis', '******4410@okaxis'))
          .transaction!;
      expect(t.merchantName?.toLowerCase(), 'amit');
      expect(t.reviewReasons, isNull);
    });

    test('a NEFT narration is still read by the unconfirmed template', () {
      final t = read(debitBody.replaceFirst(
              'UPI/634100067890/DR/amit/MAHB/sk4410-3@okaxis',
              'N/SAMPN52026011512345/HDFC0001234/ACME TRADERS'))
          .transaction!;
      expect(t.amount, 6000.0);
      expect(t.merchantName?.toLowerCase(), 'acme traders');
      expect(t.reviewReasons, ReviewReasons.unconfirmedFormat);
    });
  });

  group('HTML', () {
    final html =
        File('test/fixtures/emails/hdfc_upi_debit.html').readAsStringSync();

    test('the alert paragraph is cut out of the real template', () {
      expect(
        EmailAlertParser.alertText(EmailAlertParser.htmlToText(html)),
        "Dear Customer, Greetings from HDFC Bank! Rs.100.00 is debited from "
        "your account ending 9463 towards VPA *********jad3@okaxis (SNEHA "
        "SUNIL JADHAV) on 23-11-26. UPI transaction reference no.: "
        "133267766765. If you did not authorize this transaction, please "
        "report it immediately at: a. When in India (Toll free): 1800 258 "
        "6161 b. When abroad: 9122 61606160 c. Or SMS 'BLOCK UPI' to "
        "7308080808. We're here to support you in every step of the way. "
        "Warm regards, HDFC Bank",
      );
    });

    test('a trusted HTML email reads end to end', () {
      final r = EmailAlertParser.parse(EmailAlert(
        from: 'alerts@hdfcbank.bank.in',
        subject: '❗ You have done a UPI txn. Check details!',
        html: html,
        receivedAt: DateTime(2026, 11, 23, 22, 5),
        authenticationResults: _gmailPass,
      ));
      final t = r.transaction!;
      expect(t.amount, 100);
      expect(t.type, TransactionType.debit);
      expect(t.merchantName, 'Sneha Sunil Jadhav');
      expect(t.accountInfo, 'XX9463');
      expect(t.detectedAt, DateTime(2026, 11, 23, 22, 5));
      expect(r.upiRef, '133267766765');
    });

    test('entities are decoded and markup never leaks', () {
      expect(
        EmailAlertParser.htmlToText(
            '<p>Rs.&nbsp;10&#46;00 to A&amp;B<br/>&#x20B9;5 &copy;</p>'),
        'Rs. 10.00 to A&B\n₹5 ©',
      );
    });
  });

  group('sender trust', () {
    String passFor(String domain) => _gmailPass
        .replaceAll('hdfcbank.bank.in', domain);

    test('trust is by domain: every AU alert mailbox is accepted', () {
      for (final mailbox in [
        'creditcard.alerts',
        'creditcards.alert',
        'aucreditcard.alerts',
        'aucreditcards.alerts',
        'creditcardsalerts',
      ]) {
        expect(
          EmailAlertParser.isTrusted(
              '$mailbox@aubank.in', passFor('aubank.in')),
          isTrue,
          reason: mailbox,
        );
      }
      // RBI's .bank.in twin of the same bank.
      expect(
        EmailAlertParser.isTrusted(
            'creditcard.alerts@au.bank.in', passFor('au.bank.in')),
        isTrue,
      );
    });

    test("a bank domain's non-alert mailboxes are refused", () {
      // Statements, card applications, newsletters: same domain, not alerts.
      for (final address in [
        'estatements@aubank.in',
        'creditcard@aubank.in',
        'intimation@aubank.in',
        'hdfcbank@hdfcbank.net',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
    });

    test('look-alike domains are refused', () {
      for (final address in [
        'alerts@notaubank.in',
        'alerts@aubank.in.example.com',
        'alerts@hdfcbank-alerts.net',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
    });

    test('a subdomain counts only with DMARC for that subdomain', () {
      const address = 'alerts@mail.hdfcbank.net';
      expect(EmailAlertParser.isTrusted(address, passFor('mail.hdfcbank.net')),
          isTrue);
      expect(EmailAlertParser.isTrusted(address, passFor('hdfcbank.net')),
          isFalse);
    });

    test('Saraswat: alert@ on either domain is trusted, other mailboxes '
        'and look-alikes are not', () {
      for (final domain in ['saraswatbank.co.in', 'saraswat.bank.in']) {
        expect(EmailAlertParser.isTrusted('alert@$domain', passFor(domain)),
            isTrue,
            reason: domain);
      }
      for (final address in [
        'estatement@saraswatbank.co.in',
        'noreply@saraswatbank.co.in',
        'alert@saraswatbank.co.in.example.com',
        'alert@mysaraswatbank.co.in',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
      expect(BankDirectory.forSender('EMAIL:alert@saraswatbank.co.in').name,
          'Saraswat Co-operative Bank');
    });

    test('Saraswat: only the table is kept, never the helpdesk sign-off', () {
      final s = ((jsonDecode(File('test/fixtures/emails/saraswat_alerts.json')
              .readAsStringSync()) as Map<String, dynamic>)['samples'] as List)
          .cast<Map<String, dynamic>>()
          .first;
      final t = EmailAlertParser.parseText(
        from: s['from'] as String,
        text: s['body'] as String,
        receivedAt: received,
      ).transaction!;
      expect(t.message, endsWith('UPI/544386767177/PARAG SHAN/SB'));
      expect(t.message, isNot(contains('022-41572070')));
      expect(t.parseSource, 'Saraswat email · Account credit');
    });

    test('Saraswat: a UPI payment out reads the same table', () {
      // The SMS for the same rail says "towards UPI/340983713462/HUSAIN M
      // N/SR."; the email's Particulars carry the same narration.
      final r = EmailAlertParser.parseText(
        from: 'alert@saraswatbank.co.in',
        text: 'Dear Customer, Below is a summary of Debit Transaction: '
            'Date, Time : 07-12-2026 10:02:11 Debit Account No: XX0404 '
            'Amount: INR 45.00 Particulars: - UPI/634112345678/HUSAIN M N/SR '
            'We advise that you keep this email as a reference of your '
            'transaction.',
        receivedAt: received,
      );
      final t = r.transaction!;
      expect(t.type, TransactionType.debit);
      expect(t.amount, 45.0);
      expect(t.merchantName, 'Husain M N');
      expect(r.upiRef, '634112345678');
    });

    test('AU never guesses: an unknown AU shape is skipped, not read', () {
      final r = EmailAlertParser.parseText(
        from: 'creditcard.alerts@aubank.in',
        text: 'Dear Jay, Namaskar! Rs.500.00 has been debited from your AU '
            'Bank Credit Card xx5461 towards SOMETHING NEW on 01-12-2026.',
        receivedAt: received,
      );
      expect(r.transaction, isNull);
      expect(r.skipped, 'no template');
    });

    test('the EMAIL: storage prefix never reaches the screen', () {
      expect(EmailAlertParser.displaySender('EMAIL:alerts@hdfcbank.bank.in'),
          'alerts@hdfcbank.bank.in');
      // SMS headers are shown exactly as received.
      expect(EmailAlertParser.displaySender('AD-HDFCBK-S'), 'AD-HDFCBK-S');
    });

    test('email rows file under the bank whose domain sent them', () {
      expect(
        BankDirectory.forSender('EMAIL:creditcards.alert@aubank.in').name,
        'AU Small Finance Bank',
      );
      expect(BankDirectory.forSender('EMAIL:alerts@hdfcbank.bank.in').name,
          'HDFC Bank');
      expect(EmailAlertParser.bankNameFor('EMAIL:estatements@aubank.in'),
          isNull);
    });

    test('Gmail-authenticated HDFC address is trusted', () {
      expect(
          EmailAlertParser.isTrusted('Alerts@HDFCBank.bank.in', _gmailPass),
          isTrue);
    });

    test('a lookalike address is refused even with a passing header', () {
      expect(
        EmailAlertParser.isTrusted(
          'alerts@hdfcbank-secure.com',
          _gmailPass.replaceAll('hdfcbank.bank.in', 'hdfcbank-secure.com'),
        ),
        isFalse,
      );
    });

    test('DMARC failure is refused', () {
      expect(
        EmailAlertParser.isTrusted('alerts@hdfcbank.bank.in',
            _gmailPass.replaceFirst('dmarc=pass', 'dmarc=fail')),
        isFalse,
      );
    });

    test('DMARC passing for a different From domain is refused', () {
      expect(
        EmailAlertParser.isTrusted('alerts@hdfcbank.bank.in',
            _gmailPass.replaceFirst('header.from=hdfcbank.bank.in',
                'header.from=evil.example')),
        isFalse,
      );
    });

    test('a header not written by Gmail is refused', () {
      // A sender can put its own Authentication-Results line in a message.
      expect(
        EmailAlertParser.isTrusted('alerts@hdfcbank.bank.in',
            _gmailPass.replaceFirst('mx.google.com', 'mail.evil.example')),
        isFalse,
      );
      expect(
          EmailAlertParser.isTrusted('alerts@hdfcbank.bank.in', null), isFalse);
    });

    test('an untrusted email produces nothing', () {
      final html =
          File('test/fixtures/emails/hdfc_upi_debit.html').readAsStringSync();
      final r = EmailAlertParser.parse(EmailAlert(
        from: 'alerts@hdfcbank.bank.in',
        subject: 'UPI txn',
        html: html,
        receivedAt: received,
      ));
      expect(r.transaction, isNull);
      expect(r.skipped, 'untrusted sender');
    });

    test('NKGSB: alerts@ on either domain is trusted, look-alikes are not',
        () {
      for (final domain in ['nkgsb-bank.com', 'nkgsb.bank.in']) {
        expect(EmailAlertParser.isTrusted('alerts@$domain', passFor(domain)),
            isTrue,
            reason: domain);
      }
      for (final address in [
        'alerts@nkgsb-bank.com.example.com',
        'alerts@nkgsbbank.com',
        'noreply@nkgsb-bank.com',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
      // NKGSB publishes p=quarantine: a fake can reach spam, never the books.
      expect(
        EmailAlertParser.isTrusted('alerts@nkgsb-bank.com',
            passFor('nkgsb-bank.com').replaceFirst('dmarc=pass', 'dmarc=fail')),
        isFalse,
      );
      expect(BankDirectory.forSender('EMAIL:alerts@nkgsb-bank.com').name,
          'NKGSB Co-operative Bank');
    });

    test('NKGSB: the alert ends at the balance, never the helpline', () {
      final s = ((jsonDecode(File('test/fixtures/emails/nkgsb_alerts.json')
              .readAsStringSync()) as Map<String, dynamic>)['samples'] as List)
          .cast<Map<String, dynamic>>()
          .first;
      final t = EmailAlertParser.parseText(
        from: s['from'] as String,
        text: s['body'] as String,
        receivedAt: received,
      ).transaction!;
      expect(t.message, endsWith('Clr bal Rs.9257.37.'));
      expect(t.message, isNot(contains('18002671917')));
    });

    test('Chase, Citi and Capital One: a look-alike is refused', () {
      for (final address in [
        'no.reply.alerts@chase.com.example.com',
        'alerts@citi-alerts.com',
        'capitalone@capitalone-notification.com',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
      expect(
        EmailAlertParser.isTrusted(
            'no.reply.alerts@chase.com', passFor('chase.com')),
        isTrue,
      );
    });
  });

  group('Amex and U.S. Bank', () {
    String passFor(String domain) => _gmailPass
        .replaceAll('hdfcbank.bank.in', domain);

    test('Amex: only the alert address is trusted', () {
      expect(
        EmailAlertParser.isTrusted(
            'AmericanExpress@welcome.americanexpress.com',
            passFor('welcome.americanexpress.com')),
        isTrue,
      );
      for (final address in [
        // Amex's own offer domains, and look-alikes.
        'americanexpress@email.americanexpress.com',
        'americanexpress@response.americanexpress.com',
        'offers@welcome.americanexpress.com',
        'americanexpress@welcome.americanexpress.com.example.com',
        'americanexpress@welcome-americanexpress.com',
      ]) {
        final domain = address.split('@').last;
        expect(EmailAlertParser.isTrusted(address, passFor(domain)), isFalse,
            reason: address);
      }
      expect(
        BankDirectory.forSender(
                'EMAIL:americanexpress@welcome.americanexpress.com')
            .name,
        'American Express',
      );
    });

    test('Amex: the alert threshold is never read as the purchase', () {
      final t = EmailAlertParser.parseText(
        from: 'AmericanExpress@welcome.americanexpress.com',
        text: 'Account Ending: 61009 Dear ALEX, As you requested, we\'re '
            'letting you know that this purchase was more than \$2,000.00. '
            'You can change the dollar amount of these large purchase '
            'notifications online. HILTON GARDEN INN \$2,318.44* '
            'Fri, Dec 04, 2026',
        receivedAt: received,
        books: AppCurrency.usd,
      ).transaction!;
      expect(t.amount, 2318.44);
      expect(t.accountInfo, 'XX61009');
      expect(t.merchantName?.toLowerCase(), contains('hilton'));
    });

    test('U.S. Bank: an alert that names no merchant is kept, not guessed',
        () {
      final r = EmailAlertParser.parseText(
        from: 'usbank@notifications.usbank.com',
        text: 'A debit of \$45.00 posted to your credit card account.',
        receivedAt: received,
        books: AppCurrency.usd,
      );
      expect(r.transaction, isNull);
      expect(r.skipped, 'no template');
      expect(
        EmailAlertParser.isTrusted('usbank@notifications.usbank.com',
            passFor('notifications.usbank.com')),
        isTrue,
      );
      expect(
        EmailAlertParser.isTrusted(
            'usbank@usbank.com', passFor('usbank.com')),
        isFalse,
      );
    });
  });

  group("books' currency", () {
    const chase = 'no.reply.alerts@chase.com';
    const chaseAlert = r'You made a $9.50 transaction Account Chase Freedom '
        r'(...1234) Date Jul 15, 2026 at 11:40 AM ET Merchant STARBUCKS '
        r'Amount $9.50';
    const nkgsbAlert = 'NKGSB a/c X024 is DEBITED INR 500.00 on 06-12-2026 '
        'ATM 06-12-2026 202425 SRNABHYUDAY NAGAR.Clr bal is INR 9257.37.';

    test('a US bank is never read into rupee books', () {
      final r = EmailAlertParser.parseText(
          from: chase, text: chaseAlert, receivedAt: received,
          books: AppCurrency.inr);
      expect(r.transaction, isNull);
      expect(r.skipped, EmailAlertParser.otherCurrency);
    });

    test('an Indian bank is never read into dollar or pound books', () {
      for (final books in [AppCurrency.usd, AppCurrency.gbp]) {
        final r = EmailAlertParser.parseText(
            from: 'alerts@nkgsb-bank.com', text: nkgsbAlert,
            receivedAt: received, books: books);
        expect(r.transaction, isNull, reason: books.code);
        expect(r.skipped, EmailAlertParser.otherCurrency, reason: books.code);
      }
    });

    test("only the books' banks are searched for", () {
      final rupees = EmailAlertParser.searchDomainsFor(AppCurrency.inr);
      final dollars = EmailAlertParser.searchDomainsFor(AppCurrency.usd);
      expect(rupees, containsAll(['hdfcbank.bank.in', 'nkgsb-bank.com']));
      expect(rupees, isNot(contains('chase.com')));
      expect(dollars, containsAll(['chase.com', 'discover.com']));
      expect(dollars, isNot(contains('hdfcbank.bank.in')));
      expect(EmailAlertParser.bankIdsFor(AppCurrency.usd), [
        'Chase',
        'Bank of America',
        'Wells Fargo',
        'Citi',
        'Capital One',
        'Discover',
        'Amex',
        'U.S. Bank',
      ]);
      // Only the alert subdomains: Amex's marketing domains are never read.
      expect(
          dollars,
          containsAll(
              ['welcome.americanexpress.com', 'notifications.usbank.com']));
      expect(dollars, isNot(contains('americanexpress.com')));
      // No bank reads pounds yet: the Gmail card is not offered there.
      expect(EmailAlertParser.searchDomainsFor(AppCurrency.gbp), isEmpty);
      expect(EmailAlertParser.readsFor(AppCurrency.gbp), isFalse);
      expect(EmailAlertParser.readsFor(AppCurrency.usd), isTrue);
    });

    test('"ET" in July is daylight time (UTC-4)', () {
      final t = EmailAlertParser.parseText(
          from: chase, text: chaseAlert, receivedAt: received,
          books: AppCurrency.usd).transaction!;
      expect(t.detectedAt.toUtc(), DateTime.utc(2026, 7, 15, 15, 40));
      expect(t.merchantName, 'Starbucks');
      expect(t.reviewReasons, ReviewReasons.unconfirmedFormat);
    });
  });
}
