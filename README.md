# Budgetify Email Engine

A budget that writes itself from your bank's alert emails, and never leaves your phone.

## About this submission

- Budgetify launched on Google Play in June 2026 as an SMS-based budget tracker, and we entered it in HackStack Round I.
- After hearing about HackStack, we started building email reading for the next round. The first commit is dated 28 Nov 2026, before the Round II fresh-work rule was shared on 5 Dec.
- This repo holds only the email engine, with its full commit history, so every date can be checked. The rest of the app stays private.

## Why email

India made 25.47 billion UPI payments in October 2026 (NPCI). Banks send an alert for nearly every one, and more of those alerts now arrive by email. Email alerts carry richer detail than SMS, and they don't depend on SMS permissions.

## What the engine does

- **Strictly opt-in:** users turn it on in Settings > SMS Scanning > Bank alert emails.
- **Read-only access:** it asks Google for a gmail.readonly token through Play services. There's no account sign-in and no web client, and it makes just three read-only Gmail API calls.
- **Mail never touches our servers:** emails go from Google straight to the phone, where they're parsed.
- **Understands each bank's format:** tested against public sample alerts from HDFC, ICICI, Axis, SBI, Kotak, Yes, IDFC FIRST, IndusInd and US banks.
- **Avoids double counting:** matches each email against transactions already in the app, so one payment is never counted twice.

## What's in this repo

- `lib/services/`: the email parser, Gmail client, sync service and transaction reconciler
- `lib/widgets/`: the in-app email cards
- `test/`: parser and sync tests, with public sample alerts in `test/fixtures/emails/`
- `notes/`: email alert formats and the Gmail cloud setup

These files are taken from the full app, so they don't build on their own. The tests run inside the Budgetify project.

## The Budgetify app

- **Automatic ledger:** every bank in one place, from SMS and now email
- **Budgets and alerts:** monthly or yearly, with alerts from 50% to 100%
- **Recurring bills:** linked to the debit that pays them
- **Statement import:** CSV or Excel from any bank, with no duplicates
- **Tax organiser:** 80C, 80D and HRA tagged as you spend
- **Offline splits:** split bills with friends who don't need an account
- **Forecast and coach:** where the month will land, worked out on the phone
- **Streaks and Wrapped:** rewards that make checking in a habit
- **Six languages:** English, Hindi, Marathi, Bengali, Telugu and Tamil
- **Private by design:** no sign-up, no servers of our own, and AES-256 encrypted backups to a file or Google Drive. Usage statistics are strictly opt-in.

Live on Google Play: `com.jayrk.budget_tracker`

## Credits

Built with Flutter and Dart. Open-source packages:

- **Email engine:** google_sign_in, http, shared_preferences, workmanager
- **Storage and backup:** sqflite, path, path_provider, cryptography, flutter_secure_storage, excel, file_picker, open_filex
- **Interface:** cupertino_icons, fl_chart, provider, intl, flutter_localizations, home_widget, qr
- **Device features:** permission_handler, flutter_local_notifications, local_auth, another_telephony, share_plus, pdf
- **Google Play:** in_app_review, in_app_purchase, in_app_update (with a patched copy of in_app_purchase_android)
- **Analytics (opt-in):** firebase_core, firebase_analytics
- **Testing:** flutter_test, integration_test, sqflite_common_ffi, platform, flutter_lints
- **Font:** Manrope

APIs: Gmail API and Google Drive API. Bank alert formats are based on publicly available sample alerts. UPI figure: NPCI UPI product statistics, October 2026.
