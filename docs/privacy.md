# Privacy Policy — Claude Usage Trend Tracker

Effective 2026-12-27. Published by The Portland Company.

Claude Usage Trend Tracker is a macOS menu bar app that shows your Claude Code
plan usage and projects whether your current pace will exhaust a limit before
it resets.

## What the app reads

- **Your Claude Code sign-in token** (direct-download version only), read from
  the macOS Keychain item that Claude Code itself creates ("Claude
  Code-credentials"). The app only reads this item. It never changes it and
  never refreshes that token. The Mac App Store version does not read it.
- **Your Claude sign-in**, if you use Sign in with Claude or add an account.
  Claude's own page opens in a macOS sign-in window; the app never sees your
  password. You paste the code the page shows, and the app exchanges it with
  Anthropic for a token of its own, which it renews when needed.
- **Your usage numbers**, fetched from Anthropic's usage endpoint using that
  token, every five minutes or when you click Refresh. The app also reads your
  account's email address and subscription start date from Anthropic, to label
  the account and show its renewal date.

The demo uses built-in sample data. It reads no token, makes no network requests
and saves none of the sample data.

## What the app stores

- The most recent usage readings, kept in the app's own Application Support
  folder on your Mac so the trend and pace projection survive a relaunch.
- Tokens for accounts you signed in to or added, in the app's own Keychain
  items on your Mac.
- Those accounts' names, email addresses and renewal dates, in the app's own
  preferences on your Mac.
- Your notification and launch-at-login preferences, in the app's own
  preferences on your Mac.

## What the app sends

- The app's only network requests go to Anthropic: to sign you in and renew that
  sign-in, and to fetch your own usage and account details.
- The app has no analytics, no crash reporting, no advertising, and no
  servers of its own. Nothing is sent to The Portland Company or to any
  third party.

## Data sharing and sale

The app does not collect, share, or sell personal data. The Portland Company
never receives any data from the app.

## Deleting your data

Remove any accounts you added in Settings, which deletes their tokens. Then quit
the app and delete it. Remove
`~/Library/Application Support/Claude Usage Trend Tracker` and the app's
preferences file (`com.theportlandcompany.ClaudeMeter`) if you want the cached
readings gone too.

## Contact

Questions: open an issue on the support page,
https://github.com/The-Portland-Company/tpc-claude-usage-trend-tracker/issues,
or email spencerdhill@protonmail.com.
