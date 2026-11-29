package RitualsToken;
# Rituals2Lox - shared token handling for token-manager.pl and grabber.pl.
#
# One implementation of "get a new token and store it", used by the cron token
# manager and by the grabber (fallback when the token is about to expire or the
# API rejects it). A lock file (flock) keeps the two from refreshing at the
# same time.
#
# RATE LIMIT: the Rituals API allows at most 5 authentication requests per hour.
# Every automatic attempt (successful or not) is recorded in the attempt file,
# and a new automatic attempt is only made when the last one is at least
# MIN_INTERVAL (15 min) old. This caps automatic logins at 4 per hour no matter
# who asks (cron, grabber, HTTP 401 handling). Only the manual "Refresh Token
# Now" button (force) bypasses the interval.
#
# The token returned by Rituals is an opaque 64 character hex string (no expiry
# inside), so the expiry is fetch time + TOKEN_TTL.
#
# token.json: { eva_token, fetched_at, expires_at }

use strict;
use warnings;
use Fcntl qw(:flock);
use LWP::UserAgent;
use HTTP::Request;
use JSON;
use LoxBerry::Log;

use constant {
    TOKEN_ENDPOINT => 'https://rituals.apiv2.sense-company.com/apiv2/account/token',
    TOKEN_TTL      => 3600,  # s, the API accepts a token for about 60 min
    MIN_INTERVAL   => 900,   # s, minimum gap between two automatic login attempts
    LOCK_WAIT      => 30,    # s, how long to wait for another refresh to finish
};

# -- Read token.json ---------------------------------------------------------
# Returns { token, expires_at, fetched_at, left, age }
#   left = seconds until expiry (negative when expired), age = seconds since fetch
#   token is '' when there is no usable token.
sub read_state {
    my ($file) = @_;
    my %s = ( token => '', expires_at => 0, fetched_at => 0, left => 0, age => 0 );
    return \%s unless defined $file && -f $file;
    open(my $fh, '<', $file) or return \%s;
    local $/; my $raw = <$fh>; close $fh;
    my $d = eval { decode_json($raw) };
    return \%s unless ref $d eq 'HASH';
    my $now = time();
    $s{token}      = $d->{eva_token}  // '';
    $s{expires_at} = $d->{expires_at} // 0;
    $s{fetched_at} = $d->{fetched_at} // 0;
    $s{left}       = $s{expires_at} - $now;
    $s{age}        = $s{fetched_at} ? $now - $s{fetched_at} : 0;
    return \%s;
}

# Seconds until the next automatic login attempt is allowed (0 = now).
sub wait_time {
    my ($attempt_file) = @_;
    my $last = _last_attempt($attempt_file);
    return 0 unless $last;
    my $w = $last + MIN_INTERVAL - time();
    return $w > 0 ? $w : 0;
}

# -- Refresh -------------------------------------------------------------------
# Arguments (hash):
#   token_file, creds_file, lock_file, attempt_file   paths (required)
#   min_left     refresh only when fewer than this many seconds remain (default 0)
#   ignore_left  1 = refresh even if token.json says the token is still valid
#                (used after HTTP 401); MIN_INTERVAL still applies
#   force        1 = manual refresh: ignores min_left and MIN_INTERVAL
#   endpoint     token URL (default: Rituals API, override only for tests)
# Returns { ok => 0|1, action => '...', msg => '...' }
#   action: refreshed | still_fresh | rate_limit | lock_timeout | failed
sub refresh {
    my %a = @_;
    my ($tf, $cf, $lf, $af) = @a{qw(token_file creds_file lock_file attempt_file)};
    my $min_left = $a{min_left} // 0;

    open(my $lock, '>>', $lf) or return _res(0, 'failed', "cannot open lock file $lf: $!");
    my $got = 0;
    for (my $i = 0; $i < LOCK_WAIT; $i++) {
        if (flock($lock, LOCK_EX | LOCK_NB)) { $got = 1; last; }
        sleep 1;
    }
    unless ($got) { close $lock; return _res(0, 'lock_timeout', 'another refresh is still running'); }

    # Re-check under the lock: another process may have refreshed in the meantime.
    my $st = read_state($tf);
    my $res;
    if (!$a{force} && !$a{ignore_left} && $st->{token} && $st->{left} > $min_left) {
        $res = _res(1, 'still_fresh', 'token is valid for ' . int($st->{left} / 60) . ' min');
    }
    elsif (!$a{force} && (my $w = wait_time($af)) > 0) {
        $res = _res(0, 'rate_limit', 'last login attempt was less than ' . int(MIN_INTERVAL / 60)
                    . ' min ago, next attempt allowed in ' . int(($w + 59) / 60) . ' min (API limit 5 logins/hour)');
    }
    else {
        _record_attempt($af);
        my ($ok, $msg) = _fetch_and_store($tf, $cf, $a{endpoint} || TOKEN_ENDPOINT);
        $res = _res($ok ? 1 : 0, $ok ? 'refreshed' : 'failed', $msg);
    }
    flock($lock, LOCK_UN);
    close $lock;
    return $res;
}

sub _res { return { ok => $_[0], action => $_[1], msg => $_[2] }; }

sub _last_attempt {
    my ($f) = @_;
    return 0 unless $f && -f $f;
    open(my $fh, '<', $f) or return 0;
    my $t = <$fh>; close $fh;
    return ($t && $t =~ /^(\d+)/) ? $1 : 0;
}

sub _record_attempt {
    my ($f) = @_;
    return unless $f;
    if (open(my $fh, '>', $f)) { print $fh time() . "\n"; close $fh; }
}

sub _fetch_and_store {
    my ($tf, $cf, $endpoint) = @_;
    return (0, 'credentials.json not found - enter e-mail and password in the plugin UI') unless $cf && -f $cf;

    my $creds = eval { local $/; open(my $fh, '<', $cf) or die; my $r = <$fh>; close $fh; decode_json($r) };
    return (0, 'credentials.json is unreadable') unless ref $creds eq 'HASH';
    return (0, 'credentials.json is missing e-mail or password') unless $creds->{email} && $creds->{password};

    my $ua = LWP::UserAgent->new( agent => 'Rituals2Lox/0.1', timeout => 15 );
    push @{ $ua->requests_redirectable }, 'POST';   # follow 307/308 redirects on POST
    my $req = HTTP::Request->new( POST => $endpoint );
    $req->header( 'Content-Type' => 'application/json' );
    $req->content( encode_json({ email => $creds->{email}, password => $creds->{password} }) );
    my $resp = $ua->request($req);

    unless ($resp->is_success) {
        return (0, 'Rituals API HTTP ' . $resp->code . ': ' . $resp->status_line . ' - '
                   . substr($resp->decoded_content // '', 0, 150));
    }
    my $body = eval { decode_json($resp->decoded_content) };
    return (0, "JSON parse error: $@") if $@ || ref $body ne 'HASH';
    my $token = $body->{success};
    return (0, "API response has no 'success' key") unless $token;

    my $now = time();
    my $payload = encode_json({ eva_token => $token, fetched_at => $now, expires_at => $now + TOKEN_TTL });

    my $tmp = "$tf.tmp$$";
    open(my $fh, '>', $tmp) or return (0, "cannot write $tmp: $!");
    print $fh $payload;
    close $fh;
    chmod 0600, $tmp;
    unless (rename($tmp, $tf)) { my $e = $!; unlink $tmp; return (0, "atomic rename failed: $e"); }

    return (1, 'new token valid for ' . int(TOKEN_TTL / 60) . ' min until ' . localtime($now + TOKEN_TTL));
}

1;
