#!/usr/bin/perl
# Rituals2Lox  -  Token Manager
#
# Strategy:
#   - cron.05min runs "check" every 5 minutes.
#   - "check" refreshes the token when less than the refresh margin remains
#     (default 30 min, setting "token_refresh_margin_min" in config.json,
#     allowed 5..40). The token is renewed BEFORE it expires.
#   - Token lifetime: the API accepts a token for about 60 min; the token itself
#     is an opaque hex string, so expires_at = fetch time + 60 min.
#   - RATE LIMIT: Rituals allows max 5 authentication requests per hour.
#     A "check" run that finds a valid token does NOT call the API (it only
#     reads token.json), so the cron interval does not count against the limit.
#     Automatic logins are at least 15 min apart (RitualsToken::MIN_INTERVAL),
#     i.e. max 4 per hour; with the default margin it is about 2 per hour.
#   - The same refresh code (RitualsToken.pm, with a lock file) is used by the
#     grabber as a fallback, so cron and grabber never refresh at the same time.
#
# Usage:
#   token-manager.pl refresh   -  fetch new token unconditionally (use sparingly!)
#   token-manager.pl check     -  fetch only if token expires within the margin
#   token-manager.pl status    -  print token status to log and stdout

use strict;
use warnings;
use JSON;
use FindBin qw($Bin);
use lib $Bin;
use LoxBerry::Log;
use RitualsToken;

use constant {
    DEFAULT_MARGIN_MIN => 30,
    MIN_MARGIN_MIN     => 5,
    MAX_MARGIN_MIN     => 40,
    CONFIG_FILE        => 'REPLACELBPDATADIR/config.json',
    CREDS_FILE         => 'REPLACELBPDATADIR/credentials.json',
    TOKEN_FILE         => 'REPLACELBPDATADIR/token.json',
    LOCK_FILE          => 'REPLACELBPDATADIR/token.lock',
    ATTEMPT_FILE       => 'REPLACELBPDATADIR/token.attempt',
};

my $log = LoxBerry::Log->new( name => 'token-manager', addtime => 1, loglevel => 6 );

my $command = $ARGV[0] || 'check';
LOGSTART("Rituals2Lox Token Manager  -  $command");

if    ($command eq 'refresh') { exit do_refresh(); }
elsif ($command eq 'check')   { exit do_check();   }
elsif ($command eq 'status')  { exit do_status();  }
else {
    LOGERR("Unknown command '$command'. Use: refresh | check | status");
    LOGEND; exit 1;
}

# -- Commands ------------------------------------------------------------------

sub do_refresh {
    LOGINF("Forcing token refresh (manual request).");
    my $r = RitualsToken::refresh( _paths(), force => 1 );
    report($r);
    LOGEND; return $r->{ok} ? 0 : 1;
}

sub do_check {
    my $margin = margin_min();
    LOGINF("Running at " . localtime(time()) . "  (cron.05min, refresh margin $margin min)");

    my $st = RitualsToken::read_state(TOKEN_FILE);
    if ($st->{token}) {
        if ($st->{left} > $margin * 60) {
            LOGINF("Token OK  -  valid for " . int($st->{left} / 60) . " min (until " . localtime($st->{expires_at})
                   . "), no refresh needed.");
            LOGEND; return 0;
        }
        if ($st->{left} > 0) {
            LOGINF("Token expires in " . int($st->{left} / 60) . " min (margin $margin min)  -  refreshing now.");
        } else {
            LOGWARN("Token expired " . int(-$st->{left} / 60) . " min ago  -  refreshing now.");
        }
    } else {
        LOGINF("No token  -  fetching initial token.");
    }

    my $r = RitualsToken::refresh( _paths(), min_left => $margin * 60 );
    report($r);
    LOGEND; return $r->{ok} ? 0 : 1;
}

sub do_status {
    my $st = RitualsToken::read_state(TOKEN_FILE);
    unless ($st->{token}) {
        LOGWARN("No token file found.");
        print "NONE\n";
        LOGEND; return 1;
    }
    my $min = int($st->{left} / 60);
    if ($st->{left} > 0) {
        LOGINF("VALID  -  expires in ${min} min  (fetched " . int($st->{age} / 60) . " min ago)");
        print "VALID\nexpires_in_min=$min\nfetched_at=$st->{fetched_at}\n";
    } else {
        LOGWARN("EXPIRED  -  " . int(-$st->{left} / 60) . " min ago");
        print "EXPIRED\n";
    }
    LOGEND; return 0;
}

# -- Helpers -------------------------------------------------------------------

sub report {
    my ($r) = @_;
    if    ($r->{action} eq 'refreshed')    { LOGINF("Token refreshed  -  $r->{msg}"); }
    elsif ($r->{action} eq 'still_fresh')  { LOGINF("Token OK  -  $r->{msg}, nothing to do (refreshed by another process)."); }
    elsif ($r->{action} eq 'rate_limit')   { LOGWARN("Refresh postponed  -  $r->{msg}."); }
    else                                   { LOGERR("Token refresh failed  -  $r->{msg}"); }
}

sub margin_min {
    my $cfg = load_json(CONFIG_FILE);
    my $m = $cfg->{token_refresh_margin_min};
    $m = DEFAULT_MARGIN_MIN unless defined $m && $m =~ /^\d+$/;
    $m = MIN_MARGIN_MIN if $m < MIN_MARGIN_MIN;
    $m = MAX_MARGIN_MIN if $m > MAX_MARGIN_MIN;
    return $m;
}

sub _paths {
    return ( token_file => TOKEN_FILE, creds_file => CREDS_FILE,
             lock_file  => LOCK_FILE,  attempt_file => ATTEMPT_FILE );
}

sub load_json {
    my ($f) = @_;
    return {} unless -f $f;
    open(my $fh, '<', $f) or return {};
    local $/; my $raw = <$fh>; close $fh;
    return eval { decode_json($raw) } // {};
}
