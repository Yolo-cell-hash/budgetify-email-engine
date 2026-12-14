# Bank alert emails beyond HDFC — research notes

Researched 2026-11-28/29 (updated 2026-12-02) for `EmailAlertParser`, which now reads **HDFC**
(accounts and cards) and **AU Small Finance Bank** (credit card), and trusts
senders per bank domain (section 2). Two
sources: the developer's own Gmail (real emails — only HDFC and AU Small
Finance Bank send alerts there) and public material (open-source parsers,
emails people published, forum reports). Wording marked **public** is from
someone else's email and needs a real sample before its template is marked
verified.

Fixtures: `hdfc_alerts.json` and `au_alerts.json` (real, read, tested per
sample); `hdfc_public_alerts.json` (HDFC shapes known only from public,
anonymised alerts — read and tested the same way);
`other_banks.json` (not read yet — a test pins that these senders are
refused until their templates exist).

## 1. Which banks email every transaction — the coverage problem

The plan to read email rests on RBI's rule that banks must email every
electronic transaction to customers with a registered email. In practice
banks implement it unevenly:

| Bank | Emails each UPI payment? | Evidence |
|---|---|---|
| HDFC | **Yes** (debit and credit, any amount) | 1,319 alerts in the developer's Gmail |
| ICICI | **Yes** for iMobile payments; other apps unverified | a real iMobile UPI payment email (2026-12-08); forum: "never missed any sms or email alerts"; credit-card emails verified in public samples |
| Axis | **Yes** | public samples of UPI P2M debits, subject "INR 20.00 was debited from your A/c no. XX…" |
| Kotak | Payment-gateway debits **yes**; UPI **unverified** | one public sample (gateway); the developer has a Kotak account and no Kotak email at all |
| AU Small Finance | Credit card **yes** | developer's Gmail |
| Saraswat Co-operative | **Yes** (UPI credits ₹150/₹600, card-bill autodebit ₹390) | developer's Gmail, Nov–Dec 2026 |
| NKGSB Co-operative | **Yes** (UPI ₹210 debit, ₹10,000 credit, ATM ₹10,000) | developer's Gmail, 6 Dec 2026 |
| **SBI** | **No** — debit card and YONO only | forum (TechnoFino): "not for UPI and netbanking transactions"; developer has an SBI account and no SBI alert emails |
| **Bank of Baroda** | **No** | forum: "BOB sends no transactional emails, except for the Person-to-Person transfers through netbanking" |
| PNB, Canara, Union, others | Unknown | nothing found |

**Consequence (as of 2026-11-29):** email closes the ≤₹500 gap for private
banks (HDFC, ICICI, Axis, likely Kotak) but **not for SBI or Bank of Baroda**
— the banks with the most UPI users.

**Announced cut-offs (banks' own SMS):** HDFC 1 Jan 2027 (UPI ≤₹500); ICICI 7 Jan 2027 (all electronic ≤₹500); TJSB Sahakari Bank 1 Jan 2027 (digital ≤₹500; asks customers to register an email at a branch). TJSB emails: format unknown, not read.

**Update 2026-12-02 — the table above describes 2026, not 2027.** RBI's
(Commercial Banks – Responsible Business Conduct) Third Amendment
Directions, 2026 (RBI/2026-27/167, 24 June 2026) apply to electronic
transactions from **1 January 2027**, read on rbi.org.in:

- para 76D: an instant SMS is mandatory only **above ₹500**; at ₹500 or
  less it is the bank's choice, and free if sent;
- para 76E: an **email alert for every electronic transaction**, at any
  value, wherever the customer has given an email address;
- para 76F: each alert carries account/card number, amount, date, time,
  channel and payee or point of transaction.

So from January SBI, Bank of Baroda and every other commercial bank must
email UPI payments to customers with a registered email, and any of them may
stop the ≤₹500 SMS. Only HDFC has announced that so far (Mint, 27 Nov 2026).
A draft of the same rule exists for small finance banks (AU). Their new
emails do not exist yet: collect the first real ones in January.

Also: an email only arrives if the customer registered an email with the
bank, and the parser only sees it if it lands in the Gmail account the user
connects.

## 2. Trusting the sender

Every bank domain checked publishes **DMARC `p=reject`** (`dig TXT _dmarc.<domain>`,
2026-11-29), so Gmail rejects mail that forges them, except NKGSB, Discover
and U.S. Bank's alert subdomain (`p=quarantine`, checked 2026-12-07): a forgery of those can reach the spam
folder, but Gmail still stamps it `dmarc=fail`, and `isTrusted` needs
`dmarc=pass`. Subdomains with no record of their own inherit the parent policy.

| Bank | Domains (legacy → `.bank.in`) | Policy |
|---|---|---|
| HDFC | `hdfcbank.net` → `hdfcbank.bank.in` | reject |
| ICICI | `icicibank.com` → `icici.bank.in` | reject |
| Axis | `axisbank.com` → `axis.bank.in` | reject |
| Kotak | `kotak.com` → `kotak.bank.in` | reject |
| SBI | `sbi.co.in` (`alerts.sbi.co.in`, inherits) → `sbi.bank.in` | reject |
| SBI Card | `sbicard.com` | reject |
| AU Small Finance | `aubank.in` → `au.bank.in` | reject |
| Saraswat Co-operative | `saraswatbank.co.in` → `saraswat.bank.in` (checked 2026-12-07) | reject |
| NKGSB Co-operative | `nkgsb-bank.com` → `nkgsb.bank.in` (checked 2026-12-07) | **quarantine** |
| IDFC First | `idfcfirstbank.com` → `idfcfirst.bank.in` | reject |
| Yes | `yesbank.in` → `yes.bank.in` | reject |
| IndusInd | `indusind.com` → `indusind.bank.in` | reject |
| Bank of Baroda | `bankofbaroda.co.in` → `bankofbaroda.bank.in` | reject |
| PNB / Canara / Union | `pnb.bank.in`, `canarabank.bank.in`, `unionbankofindia.bank.in` | reject |
| Federal | `federalbank.co.in` → `federal.bank.in` | reject |
| HSBC | `hsbc.co.in` (`mail.hsbc.co.in`, inherits) | reject |
| RBL | `rblbank.com` | reject |
| Chase (US) | `chase.com` | reject |
| Bank of America (US) | `bankofamerica.com` (`ealerts.`, inherits) | reject |
| Wells Fargo (US) | `wellsfargo.com` (`notify.`, inherits) | reject |
| Citi (US) | `citi.com` (`info6.`, inherits), `citibank.com` | reject |
| Capital One (US) | `capitalone.com` (`notification.`, inherits) | reject |
| Discover (US) | `discover.com` (`services.`, inherits) | **quarantine** |
| American Express (US) | `welcome.americanexpress.com` (own record) | reject |
| U.S. Bank (US) | `notifications.usbank.com` (own record) | **quarantine** |

What the parser does with this (`EmailAlertParser._banks`):

- **Trust by domain, not by exact address.** AU sent the same alerts from
  `creditcard.alerts@`, `creditcards.alert@`, `aucreditcard.alerts@`,
  `aucreditcards.alerts@` and `creditcardsalerts@` — all `aubank.in`. An
  exact-address list would miss most of them.
- **Keep both domains per bank.** Banks are moving to RBI's `.bank.in` (HDFC
  switched alerts in early 2026; AU's links already point at `au.bank.in`).
- **Domain trust is not enough on its own.** Bank domains also send job
  adverts ("Complete your job application at IDFC FIRST Bank"), lead
  notifications and OTPs; only an email matching a bank template, after the
  ignore rules, becomes a transaction.
- **Look-alike marketing is real.** The developer's inbox has
  `noreply@swiggy.in` "Your A/C XXXX1234 credited…" and
  `greetings@travel.e-redbus.in` "Jay Keer, your A/C ***********8789 is
  credited!". Both pass DMARC for their own domains; only the bank-domain
  list keeps them out.

## 3. Formats

### AU Small Finance Bank — credit card (real, developer's Gmail) — **supported**

Sender: `*alert*@aubank.in` (rotating local part). Greeting "Dear <first name>, Namaskar!".

- Spend — subject "AU Bank Credit Card Transaction Alert":
  `INR 1,001.00 were spent on your AU Bank Credit Card xx5461 at IXIGOTRAIN on 29-10-2026 at 08:11:33 am.`
  (12-hour time with am/pm.)
- Card bill paid — subject "AU Bank Credit Card Payment Alert":
  `Payment of Rs.163.00 was credited to your Card xx5461 on 26/11/2026.`
  **Not income:** it is the user paying their own card, and the matching
  debit already arrives from their bank. Skipped, as the SMS parser skips
  the Indian equivalent.
- OTP — subject "OTP for Secure Online AU Bank Credit Card Transaction": ignore.
- Statements from `estatements@aubank.in`: ignore.

### Saraswat Co-operative Bank — account (real, developer's Gmail) — **supported (2026-12-07)**

Sender: `alert@saraswatbank.co.in` (mailboxes with "alert" are trusted, on
that domain and `saraswat.bank.in`, where its website already lives). One
table for every account transaction, the direction named twice:

```
Dear Customer,
Below is a summary of Credit Transaction:
Date, Time : 06-12-2026 09:29:04
Credit Account No: XX0404
Amount: INR 600.00
Particulars: - UPI/544386767177/PARAG SHAN/SB
We advise that you keep this email as a reference of your transaction.
```

- Particulars `UPI/<12-digit ref>/<NAME>/<bank code>` give the payee and the
  UPI reference (the same narration as Saraswat's SMS, so the two dedupe).
- `CRCARD AUTODEBIT <ddmmyyyy>` is the person's own Saraswat credit-card bill
  taken from the account: read as a debit with payee "Credit Card Bill",
  as the SMS parser counts the bank-side debit of a card bill.
- "We advise that you keep this email…" starts the sign-off and helpdesk
  number; the stored text stops there.
- Not yet seen: a UPI debit email (the same table is assumed, pinned by a
  test), NEFT/IMPS particulars, and Saraswat credit-card (card-rail) emails.
  Samples: `saraswat_alerts.json`.

### NKGSB Co-operative Bank — account (real, developer's Gmail) — **supported (2026-12-07)**

Sender: `alerts@nkgsb-bank.com`, subject "NKGSB Bank - Transaction Alert"
(mailboxes with "alert" are trusted, on that domain and `nkgsb.bank.in`).
One sentence per alert, the bank's narration after the date and the
balance after it:

```
Sent Rs.210.00 from NKGSB Bank A/C X024 on 06-12-26 UPI/DEBIT/634038082808/7020166556@upi/Master HARSH.Clr bal Rs.9257.37.
Received Rs.10000.00 in NKGSB Bank A/C X024 on 06-12-26 UPI/CREDIT/634009582305/parthdb19-1@okaxis/BANDIWA.Clr bal Rs.19257.37.
NKGSB a/c X024 is DEBITED INR 10000.00 on 06-12-2026 ATM 06-12-2026 202425 SRNABHYUDAY NAGAR.Clr bal is INR 9257.37.
```

- UPI narration `UPI/DEBIT|CREDIT/<12-digit ref>/<VPA>/<name>` gives the
  payee and the UPI reference. "Master" before a name is UPI's title for a
  minor's account and is dropped ("Master HARSH" → "Harsh"). With no name,
  the VPA names the row.
- `ATM <date> <terminal> <place>` is a cash withdrawal: payee "ATM", as the
  SMS parser files them. Other narrations go through the same name tidying
  as ICICI's `Info:`.
- "Not You?Call 18002671917" follows the balance, sometimes after an opening
  quote mark; the stored text stops before both.
- No alert carries a time, so the row keeps the mailbox's clock time.
- Not yet seen: "is CREDITED" on the narrated shape (template assumed by
  symmetry, `confirmed: false`), NEFT/IMPS narrations, card alerts. NKGSB is
  not in the SMS sender list, so for now email is its only automatic route.
  Samples: `nkgsb_alerts.json`.

### Public-only banks go to the review queue (2026-12-07)

A bank or template no real email has confirmed is marked
`confirmed: false` in `EmailAlertParser` (the comments say PUBLIC). Every
row it reads carries `ReviewReasons.unconfirmedFormat`, so it shows in
Tidy Up as "Read from a bank email format we haven't confirmed yet" until
the user looks at it. That covers ICICI, SBI and SBI Card, Axis, Kotak,
IndusInd, YES and IDFC FIRST wholesale, and HDFC's PUBLIC templates. When
a real email confirms a template, move its sample to the bank's real
fixture and mark the template `confirmed: true` (a template's own flag
beats its bank's), or set the whole bank confirmed once its everyday
shapes are all seen. ICICI's iMobile UPI payment is the first done this
way (2026-12-08).

### Axis Bank — **supported from public samples (2026-12-07)**

Sender `alerts@axis.bank.in` (older: `alerts@axisbank.com`). Subject
`INR 20.00 was debited from your A/c no. XX3113`. Current body is a
label/value table — after HTML→text:

`Amount Debited: INR 20.00 Account Number: XX3113 Date & Time: 07-12-25, 19:12:55 IST Transaction Info: UPI/P2M/534127047337/Guddo`

The UPI reference and payee are inside the `UPI/<P2M|P2A>/<ref>/<name>`
narration. Older body: `We wish to inform you that INR 3000.00 has been
debited from your A/c no. XX138884 on 29-11-2025 23:33:41 at <narration>`
(a card purchase narrates as `PUR/<merchant>`; the code is dropped).
Templates: both account shapes (debit and an assumed "Amount Credited"
mirror), and the credit-card label/value card (spend; "Transaction Status:
REVERSED" as a refund; any other status is left unread, never guessed into
a spend). Samples: `axis_public_alerts.json`.

### ICICI Bank — **supported from public samples (2026-12-06)**

ICICI's own SMS to customers (seen 2026-12-06): "From 07-Jan-27, SMS alerts
for Electronic Banking transactions of Rs 500 and below will be
discontinued. Email alerts will continue for all amounts." So the cut-off is
7 Jan 2027 and covers all electronic transactions, not only UPI. `EmailAlertParser` now reads ICICI (domains `icicibank.com`,
`icici.bank.in`; every mailbox except statements/offers) with PUBLIC
templates for: savings-account credit/debit ("Info: UPI/<ref>/<name>/…"),
IMPS/NEFT/RTGS, fund transfer, net banking, card spend, card refund and
standing instruction; card-bill payments are skipped. Samples:
`icici_public_alerts.json`. Note (Reddit): ICICI may email UPI payments
only when made in its own app, not via GPay/PhonePe.

**First real ICICI email (2026-12-08): an iMobile UPI payment**, confirmed
and read without the review flag. From `customernotification@icici.bank.in`,
subject "Alert for transaction through ICICI Bank iMobile", 6 Dec 2026:

`You have successfully made a UPI payment of ₹1,000 using the iMobile app to <NAME>. The payment was initiated from your ICICI bank account XXXXXXXX1234 through transaction ID 1113XXXXXXXX on Dec 06, 2026 at 09:44 PM.`

- It names the app, which fits the Reddit note: the email exists because
  the payment was made in iMobile.
- The "transaction ID" is the UPI reference: the SMS ICICI sent for the
  same payment carries the same 12 digits as "UPI:<ref>" (checked on the
  real pair, 2026-12-08). The email and SMS rows pair by reference, so the
  payment is stored once (test: gmail_sync_test, "ICICI iMobile").
- The sign-off starts "In case you did not initiate this request"; the
  stored text stops there.
- A payee with no name on file is assumed to appear as its VPA.
- Not seen yet: an iMobile credit, or a UPI payment made in another app.

Sample (payee, account and ID anonymised): `icici_alerts.json`.

### Real ICICI and SBI emails found online (2026-12-06)

- **ICICI debit-card purchase**, from `alert@icicibank.com`, subject
  "Transaction alert for your ICICI Bank debit card" (Scribd 937668206,
  Dec 2022): "A purchase of INR 3,310.00 has been made using your Debit Card
  linked to ICICI Bank Account XX503 on 22-Dec-22. Info: VPS*NANDAS .The
  available balance…". Its footer says "NEVER SHARE your Card number, CVV,
  PIN, OTP…", which the old bare-"OTP" ignore rule dropped: that rule now
  needs "<code> is the OTP" / "your OTP is".
- **ICICI card spend**, from `credit_cards@icicibank.com` (Scribd 694497780,
  Nov 2023): matches the existing card template exactly.
- **ICICI account alert** narration "UPI/P2A/<ref>/<vpa>" (Hugging Face
  gandharvbakshi/SMS-dataset-sample-10k); older wording without "ICICI
  Bank": "your Account XX9052 has been debited with INR … Info: BIL*…"
  (Stack Overflow 59434140).
- **SBI NEFT credit**, from `neftinfo.itps@alerts.sbi.co.in` (Scribd
  685370817, May 2023; 839284171): colons often without a space
  ("Amount:INR 58,285.00", "Sent by:…"), sometimes "A/c:XX2134.".
- Senders in a working Gmail parser (github.com/rajat1401/expense-tracker):
  `credit_cards@`, `no-reply@`, `statements@icicibank.com`;
  `donotreply.sbiatm@alerts.sbi.co.in`; `cards@sbicard.com`. SBI on X:
  `cbssbi.cas@alerts.sbi.co.in` sends **statements**.
- Not found anywhere: an ICICI or SBI **UPI** alert email in current wording.
  (ICICI's iMobile UPI payment email turned up on 2026-12-08; see above.)

### SBI and SBI Card — **supported from public samples (2026-12-06)**

Domains `sbi.co.in` / `sbi.bank.in` (State Bank) and `sbicard.com` (SBI
Card, a separate company); both file under "State Bank of India" like
their SMS. PUBLIC templates: debit-card purchase (the "Transaction Alert"
table, flattened), NEFT credit, SBI Card spend (INR) and e-mandate debit;
card-bill payments skipped, declined SIs ignored. **No UPI template**: SBI
emails no UPI payment today; RBI makes it email every electronic
transaction from 1 Jan 2027, so the first real SBI UPI email decides it.
The Gmail card's "Reads:" line leaves SBI out until UPI works; the privacy
policy lists it because its domains are searched. Samples:
`sbi_public_alerts.json`.

### ICICI Bank — credit card (public)

Sender `credit_cards@icicibank.com`:
`Your ICICI Bank Credit Card XX3210 has been used for a transaction of INR 127.00 on Mar 23, 2023 at 12:40:41. Info: LINGAM VEGETABLES. The Available Credit Limit on your card is INR 1,50,321.18`
— the available limit is a second amount; read the one after "transaction of".

Standing instruction (sender `cards@icicibank.com`):
`payment of INR 2130.30 towards Amazon, with Standing Instruction WMSVxAF024, on 19/01/2026`.

Savings-account UPI email wording: **not found** — needs a real sample.

### Kotak Mahindra Bank — **supported from public samples (2026-12-07)**

Sender `bankalerts@kotak.com` (others assumed; domains `kotak.com`,
`kotak.bank.in`):
`Rs. 550.00 has been debited from your Account No. XX8293 on 15-APR-25 through Kotak Mahindra Payment Gateway vide Ref No. 0227805998 against merchant OSPAYU.`
Templates, from that and akhilnarang/bank-email-parser: payment gateway,
Kotak811 UPI payment (built from its regex, no sample), UPI credit with the
RRN, UPI reversal, IMPS and NEFT credits, NACH debit, debit-card spend and
refund, credit-card spend, card bill paid through 811. Kotak's own card
bill payment is skipped. The Kotak811 "Your transaction for INR … has been
processed successfully" names no direction, so it has no template.
Samples: `kotak_public_alerts.json`.

### IndusInd, YES Bank, IDFC FIRST — **supported from public samples (2026-12-07)**

All from akhilnarang/bank-email-parser; none publishes a sender address,
so the alert mailboxes are left open (statements and offers excluded).

- **IndusInd** (`indusind.com`, `indusind.bank.in`): account
  "Debited/Credited for INR … towards <narration>", narration
  `UPI/<ref>/<DR|CR>/<name>/…` or `N/<UTR>/<IFSC>/<name>`; credit-card
  spend "… is Approved"; card payment skipped. **No published email at
  all**: every sample in `indusind_public_alerts.json` is built from the
  other parser's regexes. The weakest of the batch. The account alert
  carries no date; the row takes the email's arrival day.
- **YES** (`yesbank.in`, `yes.bank.in`): credit-card spend (12-hour time),
  account "An amount of … has been debited/credited … on account of
  <narration>" (`NEFT|IMPS|RTGS:<ref>/<name>` reads the name). The second
  RTGS email ("… credited to the beneficiary account") is skipped as a
  repeat. Samples: `yes_public_alerts.json`.
- **IDFC FIRST** (`idfcfirstbank.com`, `idfcfirst.bank.in`): credit-card
  spend and reversal; account credit/debit "vide <rail> payment reference
  … received from / paid to <name>" (built from the regex, no sample);
  card bill payments and the "Your beneficiary … has received" notice are
  skipped. Foreign-currency spends ("SGD 100.00") match nothing: read as
  rupees they would store the wrong amount. Samples:
  `idfc_public_alerts.json`.

### HSBC India — credit card (public)

Sender `hsbc@mail.hsbc.co.in`:
`…has been used for INR 11599.00 for payment to URBANCLAP TECHNOLOGIES on 18 Jan 2026 at 20:59`
(foreign spends carry USD/EUR/… in place of INR).

### akhilnarang/bank-email-parser (public, checked 2026-12-02)

An MIT-licensed Python parser of Indian bank alert emails, maintained
(last commit 25 Nov 2026), one module per bank, each shape documented with
an anonymised real alert. What it adds over the samples above:

- **HDFC:** RuPay credit card UPI, IMPS, NEFT / online payee transfers, the
  RTGS "initiated" email, FT- credits, cheque clearing, PPF/SSY transfers,
  the July 2026 credit-card wording. All are templates now (marked PUBLIC,
  pinned by `hdfc_public_alerts.json`).
- **ICICI savings account:** "Your ICICI Bank Account XX… has been
  credited/debited with INR … on 30-Jun-26. Info: <narration>", plus
  IMPS/NEFT/RTGS and net-banking debits, card spends, refunds.
- **Kotak811 UPI:** payments ("successfully made a UPI payment of … towards
  … through the Kotak811 App"), credits with the RRN, reversals; IMPS/NEFT
  credits, NACH debits. Templates since 2026-12-07.
- **IndusInd:** account alerts whose narration is
  `UPI/<ref>/<DR|CR>/<name>/<bank>/<vpa>` (long and short layouts).
  Templates since 2026-12-07, as are YES and IDFC FIRST below.
- **Bank of Maharashtra:** UPI debit with the RRN; NEFT credit.
- **Yes Bank, IDFC First, Union Bank:** account credits/debits (Union as an
  HTML list); **SBI:** cards, debit-card POS/online, NEFT credit, mandates —
  no UPI; **BoB, Equitas, HSBC, OneCard, Slice, Jupiter:** cards.

It lists no sender addresses; github.com/sureshdsk/finn-lens
`sender_rules.yaml` confirms the same bank domains as section 2.

### Not found

Federal, PNB, Canara, RBL; SBI and Bank of Baroda UPI emails (not sent
before 2027, see section 1). Each needs a real email before a template.

### US banks — **supported from public samples (2026-12-07), dollar books only**

Read only when the books are in US dollars; Indian banks only in rupee
books. Each `_EmailBank` names its `currency` (rupees by default), the
mailbox search covers only the books' banks (`searchDomainsFor`), and a
bank in another currency is refused with `otherCurrency`. Amounts are
stored without a unit (the books relabel, never convert), so this is the
only thing keeping a $23.47 Chase charge out of rupee books. The Gmail card
shows in Settings when the books' currency has a bank, with its own pitch
and "Reads:" line (`bankEmailPitchUs`, `bankEmailBanksUs`).

Which banks: `us_bank_data_finder.csv` (FDIC BankFind export: 1,620 banks and
13 failures, with assets and websites) has **no email formats**. It was used to rank
banks by assets and to confirm their domains, then the largest consumer
banks with a published alert wording were added. A generic "any US bank"
reader was rejected: templates are never guesses.

| Bank (assets, FDIC) | Sender | Template | Notes |
|---|---|---|---|
| Chase ($4.1T) | `no.reply.alerts@chase.com` | current "You made a $X transaction" table; older "A charge of ($USD) X at …" and "A $X debit card transaction to …" | times in ET/EDT |
| Bank of America ($2.7T) | `onlinebanking@ealerts.bankofamerica.com` | "transaction was made above your chosen alert limit" table | date only |
| Citi ($2.0T) | `alerts@info6.citi.com` | "Account #: XXXX1234 $X at … on mm/dd/yyyy, h:mm AM ET exceeds" | current alerts reportedly drop the merchant: no template for those |
| Wells Fargo ($1.9T) | `alerts@notify.wellsfargo.com` | credit-card "Purchase amount / Purchase location / Date" table | the newer short alert has no merchant: no template |
| Capital One ($0.7T) | `capitalone@notification.capitalone.com` | "on <date>, at <merchant>, a pending authorization or purchase in the amount of $X" | no card digits |
| Discover | `discover@services.discover.com` | "Merchant / Amount / Date" table | DMARC quarantine |
| U.S. Bank ($0.7T) | `usbank@notifications.usbank.com` | "charged $X at MERCHANT." | only that phrase is known: no card digits, no date (mailbox clock); alerts without a merchant are kept unread |
| American Express | `AmericanExpress@welcome.americanexpress.com`, subject "Large Purchase Approved" | "Account Ending: 51006 … this purchase was more than $1.00 … MERCHANT $144.00* Sun, Sep 27, 2026" | 5-digit card number, printed above "Dear" (`alertText` starts there); the first figure is the alert threshold, the purchase is the starred one |

- Every US bank is `confirmed: false`: every row goes to the review queue
  until a real email confirms its template.
- Dates are month-first (`07/02/2026` is 2 July). A time with a US zone
  (`ET`, `EST`, `EDT`, also C/M/P) is one instant: converted from that zone
  (US daylight time from the 2nd Sunday of March to the 1st Sunday of
  November, 2 am) to the phone's own clock. A time without a zone stays as
  written.
- Merchant names and categories come from `GlobalMerchants` (the OFX/QIF
  importer's table): "WHOLEFDS MKT 10345" → Whole Foods Market, Groceries.
- Amex sends alerts from the address its marketing uses, so only
  `welcome.americanexpress.com` is trusted and searched (not
  `email.`/`response.`/`member.americanexpress.com`), mailbox
  `americanexpress` only. Its "Merchant credit/refund was issued to your
  account" email is described publicly as one line ("AMAZON MARKETPLACE NA
  PA -$38.24 Dec 01, 2026", ycfried/Budget) but not shown whole, so it has
  no template yet: refunds need a real email.
- U.S. Bank's "Debit Posted" alert reports a charge once it posts (a day or
  more after the purchase); Bankless Budget notes some U.S. Bank alerts give
  no merchant. Those match no template and wait for a later reader.
- Not covered: PNC, Truist, Goldman Sachs (Apple Card), Ally, TD, and the
  rest of the CSV. No public alert body was
  found for them; each needs a real email first. UK, Canadian, Australian
  and New Zealand books read no bank email yet.
  Samples: `us_public_alerts.json` (each bank's wording, invented values).

## 4. Adding the next bank

Done for AU: per-bank domain trust, card-bill payments skipped, 12-hour
times. For each new bank:

1. Collect real alert emails (ICICI and Axis savings-account UPI first —
   the most-used private banks after HDFC) from testers or the developer.
2. Add an `_EmailBank` (legacy + `.bank.in` domains, which mailboxes send
   alerts, whether an unknown shape may fall back to the SMS parser — only
   once real mail shows the bank's other shapes are all alerts).
3. Add its templates and a fixture file to the corpus loop in
   `email_alert_parser_test.dart`; move its samples out of `other_banks.json`.
   A bank known only from public samples is `confirmed: false` and its
   corpus is marked public-only, so the test expects every row flagged for
   review; name it in the Gmail card's "Reads:" line
   (`AppStrings.bankEmailBanks`, or `bankEmailBanksUs` for a dollar bank)
   and the in-app privacy policy. A bank outside India sets `currency` on
   its `_EmailBank`, and its corpus is read with that `books` currency.

Shipping a template reaches mail people already have (since 2026-12-07):
`GmailSyncService` keeps the ids of trusted bank emails no template fitted
and reads them again when `EmailAlertParser.signature` changes. The
signature is a fingerprint of the banks, ignore rules and templates, so
adding any of them changes it. Bump `_revision` for a change the patterns
don't show (a builder, `htmlToText`). A bank's newly added domains are
searched back to the start of the mailbox's window (the first sync's 30-day
lookback), not just from the last sync.

Still owed in the product: nothing to say about SBI and Bank of Baroda
until their 2027 emails can be read — from January they must send them
(section 1).

## Sources

- Developer's Gmail: HDFC InstaAlerts, AU credit-card alerts (2025–2026).
- fahadhasin/personal-finance-tracker, `lib/parser.js` (ICICI credit card,
  ICICI standing instruction, HSBC credit card, HDFC UPI).
- nesin.io, "Extracting Transaction details with GPT" (ICICI credit-card sample).
- Scribd uploads of Axis Bank (Dec 2024, Dec 2025, Nov 2025) and Kotak
  (Apr 2025) alert emails.
- TechnoFino thread "Delay in non UPI transaction SMS in BOB Savings account"
  (SBI / BoB / HDFC / ICICI email behaviour).
- DNS `_dmarc` TXT records, queried 2026-11-29.
- RBI notification RBI/2026-27/167 (24 June 2026),
  rbi.org.in/Scripts/NotificationUser.aspx?Id=13543 — paras 76C–76F.
- Mint, "No HDFC bank SMS alerts for UPI payments up to ₹500 from 1st
  January 2027" (27 Nov 2026).
- github.com/akhilnarang/bank-email-parser (MIT), parsers/*.py docstrings.
- github.com/sureshdsk/finn-lens, backend/gmail/sender_rules.yaml.
- Developer's Gmail: NKGSB alerts (6 Dec 2026, screenshots).
- `us_bank_data_finder.csv` (FDIC BankFind export, data to Nov 2026): US
  bank ranking by assets and websites only.
- US alert wording: joncallahan.com "Budgeting with ChatGPT" (Chase, Apr
  2023); banklessbudget.com bank guides (Chase layout, senders, Oct 2026);
  Skwad's popular-institutions guide (senders); github.com/bradymholt/
  bank-alerts-to-ynab `parser.js` comments (Chase, Bank of America, Wells
  Fargo, Citi, Discover wording, 2018; no licence, so shapes only, no code);
  pcrisk.com and itfunk.org phishing write-ups quoting Capital One's
  sentence (2025).
- DNS `_dmarc` TXT records for NKGSB and the US banks, queried 2026-12-07.
- American Express: a real "Large Purchase Approved" alert forwarded as
  text in github.com/Teptnologic/BudgetAlert `test/parser.test.ts` (Sep
  2026, no licence: layout only); the same layout printed in a public
  meeting packet (ameliawalkcdd.com, Nov 2025); sender and subject from
  Bankless Budget's Amex guide (Oct 2026); Amex's own sender list
  (americanexpress.com "Add us to your address book").
- U.S. Bank: sender from Bankless Budget's U.S. Bank guide (Oct 2026) and
  github.com/billbliss/filterly; the "charged $X at MERCHANT. A" shape from
  github.com/jeffreyfjohnson/gas-finance-tracker `parsers/usbank.js` (CC
  BY-NC 4.0: the shape only, no code).
