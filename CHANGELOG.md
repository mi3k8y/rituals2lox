# Changelog

## 1.0.4 (2026-11-29)

- Token is renewed before it expires: the token manager now runs every 5 min
  (cron.05min instead of cron.30min) and renews the token when less than the
  refresh margin remains (new setting "Token refresh margin", default 30 min,
  5-40 min).
- Grabber fallback: if the token is missing, expired or expires within 2 min,
  the grabber renews it itself before polling (same code as the token manager,
  shared lock file, new module bin/RitualsToken.pm). If the API answers 401,
  the grabber renews the token once and retries.
- Rate limit protection: the Rituals API allows max 5 logins per hour.
  Automatic login attempts (successful or not) are always at least 15 min
  apart (max 4 per hour). Only "Refresh Token Now" bypasses this.
- Token lifetime set to 60 min (the API accepted tokens up to about 60 min
  after login; the old stored value of 45 min caused false "expired" warnings).
- Clear log messages: "Token OK" only when the token is valid; otherwise
  "Token expired ... - refreshed", "... - refresh failed/postponed, trying old
  token". A 401 logs the token age, which shows the real token lifetime.
- Miniserver: the UDP port is taken only from the plugin config (default
  56069). The port from the LoxBerry Miniserver config is the HTTP port and is
  no longer used as a UDP port. Log lines now say which address is the UDP
  target.

## 1.0.3 (2026-11-02)

- Minor bug fixes (Loxone template import, fill ranges, numeric perfume codes,
  removed text-only inputs).
