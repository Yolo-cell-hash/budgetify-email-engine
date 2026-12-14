# Gmail sync — Google Cloud setup

Bank alert emails are read with the Gmail API under Google Cloud project
**`gen-lang-client-0115239913`** (the AI Studio "Gemini API" project, which
also holds the Play publishing service account). This is NOT the Firebase
project used for usage statistics (`budgetify-e6376`); the two are
independent, and the app embeds no OAuth client ID, so nothing in code
depends on which project this is. Everything below must be in the SAME
project as the OAuth clients, and Google's restricted-scope review happens
on it. The app asks for
one scope, `https://www.googleapis.com/auth/gmail.readonly`, through Google
Play services' authorization API: no Google sign-in, no web client, no
server. Code: `lib/services/gmail_client.dart`, `gmail_sync_service.dart`.

## One-time setup (Google Cloud console, project gen-lang-client-0115239913)

1. **Enable the Gmail API** — APIs & Services → Library → "Gmail API" →
   Enable.
2. **OAuth consent screen** — APIs & Services → OAuth consent screen
   (Google Auth Platform → Branding / Audience / Data access):
   - User type **External**; app name **Budgetify**; support and developer
     contact email.
   - App domain: home page `https://budgetify.dev`, privacy policy
     `https://budgetify.dev/privacy-policy` (must describe Gmail use — see
     `assets/legal/privacy_policy.md` §5, and keep the site copy in step).
   - Data access → add scope `.../auth/gmail.readonly` (listed as
     *restricted*).
   - Audience → publishing status **Testing**, and add the Google accounts
     that may connect while testing (up to 100), e.g. the developer's own.
3. **Android OAuth clients** — APIs & Services → Credentials → Create
   credentials → OAuth client ID → Android, package
   `com.jayrk.budget_tracker`, one client per signing certificate:

   | Certificate | SHA-1 | Client ID (created 2026-11-29) |
   |---|---|---|
   | **Play app signing key** (what Play-installed builds carry) | Play Console → Manage Play app signing → App signing key certificate | `934238012548-cplccgo3idbgofq55lk4dil8e9bajudb` |
   | Upload key (sideloaded / profile builds re-signed with it) | `F5:AB:96:E5:59:09:10:2E:52:A1:96:A3:6B:62:C3:7B:23:5C:D1:D4` | `934238012548-gokab39u0h5n1iavepp0g682k38qv526` |
   | Debug key (this Mac's `~/.android/debug.keystore`) | `89:D2:89:CA:D6:9C:EA:99:DD:19:40:B6:03:1D:C1:20:2C:F1:CA:72` | `934238012548-cp2mrkckc9kja51o72kfoc72lr4k74k5` |

   Android clients have no secret; the downloaded JSON holds only these
   IDs and is not used by the app.

   A wrong or missing SHA-1 shows up in the app as Google's flow failing
   or closing right after the account is picked.

## While in "Testing"

- Only the listed test users can connect; others see an error.
- Google shows "Google hasn't verified this app" — test users tap
  Continue.
- Grants made in Testing expire after 7 days, so a tester will see
  "Reconnect" in Settings after a week. That is expected until verification.

## Before the public can connect: restricted-scope verification

`gmail.readonly` is a restricted scope, so publishing the consent screen to
"In production" requires Google's review:

- Brand verification (domain ownership of budgetify.dev in Search Console,
  matching app name and logo).
- A demo video of the full flow: the in-app disclosure
  (`showGmailDisclosureSheet`), Google's consent screen, and how the data is
  used and shown.
- Justification for gmail.readonly (no narrower scope can search or read a
  body; only bank alert senders are queried).
- The privacy policy's Limited Use statement (§5 of the policy).
- Security assessment (CASA): Google requires it for apps that can reach
  restricted data "from or through a third-party server". Budgetify reads
  mail only on the phone and has no server; confirm the exemption with the
  reviewer rather than assume it.

Play Console Data safety also needs an update: emails are read and
processed on the device and not collected, but the declaration should say
the app accesses email content for this feature.

The verification submission itself (branding fields, scope justification, demo-video script) is in [gmail-oauth-verification.md](gmail-oauth-verification.md).
