# Budgetify Email Engine

A budget that writes itself from your bank's alert emails, and never leaves your phone.

## About this submission

- Budgetify launched on Google Play in June 2026 as an SMS-based budget tracker, and we entered it in HackStack Round I.
- After hearing about HackStack, we started building email reading for the next round. The first commit is dated 28 Nov 2026, before the Round II fresh-work rule was shared on 5 Dec.
- This repo holds only the email engine, with its full commit history, so every date can be checked. The rest of the app stays private.

## Why email

India made 25.47 billion UPI payments in October 2026 (NPCI). Banks send an alert for nearly every one, and more of those alerts now arrive by email. Email alerts carry richer detail than SMS, and they don't depend on SMS permissions.

## What the engine does

- **Reads bank alert emails:** with the user's permission, it connects to Gmail and picks out transaction alerts.
- **Understands each bank's format:** tested against public sample alerts from HDFC, ICICI, Axis, SBI, Kotak, Yes, IDFC FIRST, IndusInd and US banks.
- **Avoids double counting:** matches each email against transactions already in the app, so one payment is never counted twice.
- **Stays on the phone:** parsing happens on the device, and no transaction data is sent to our servers.

## What's in this repo

- `lib/services/`: the email parser, Gmail client, sync service and transaction reconciler
- `lib/widgets/`: the in-app email cards
- `test/`: parser and sync tests, with public sample alerts in `test/fixtures/emails/`
- `notes/`: email alert formats and Gmail sync setup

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
- **Private by design:** no sign-up, no servers, and AES-256 encrypted backups

Live on Google Play: `com.jayrk.budget_tracker`

## Credits

[List each package this code uses, from pubspec.yaml]
