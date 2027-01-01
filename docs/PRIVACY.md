# Privacy and security

QuotaBar runs locally. It reads the current provider session only to make a read-only usage request to that provider's fixed HTTPS origin. Codex, Claude, Cursor, and Grok credentials are never copied into QuotaBar preferences or written to disk. It uses an ephemeral URLSession, limits responses to 512 KiB, and blocks redirects to another origin.

Claude desktop profiles are read only when you set their folders. QuotaBar reads the profile's `config.json`, and after you approve the **Claude Safe Storage** Keychain item it decrypts that profile's sign-in in memory. That one item protects every profile, so one approval covers them all. The Keychain password is held in memory until the app quits. Tokens are sent only to `api.anthropic.com` and are never logged or written.

After a check of desktop profiles, QuotaBar writes `~/.oda-local/accounts.tsv` with each profile's label, weekly percentages, reset time and read time. It contains no credential, account identifier or email address. Lines written by other tools are kept.

Usage checks happen only after Refresh or an explicit Claude connection action. Startup, waking the Mac, opening the panel, and changing provider visibility do not read sessions or make usage requests. There are no polling or countdown timers. The optional diagnostic command performs a check only when explicitly run.

The app stores only enabled-provider toggles and the launch-at-login setup and installation-path markers in macOS preferences. Apart from that file, usage snapshots stay in memory until the app quits. It sends no telemetry, analytics, prompts, or account changes. The diagnostic command omits credentials, account identifiers, response bodies, and email addresses. Provider requests can still be visible to the provider and to normal network infrastructure. Read-only usage endpoints are provider controlled and can change.

Claude Keychain access is requested only after pressing **Connect Claude Keychain**. The default query forbids authentication UI. The app does not refresh or alter provider-owned credentials. If a session expires, the provider app or CLI must renew it.
