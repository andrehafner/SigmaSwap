package AppConfig;

# Shared config/helper module for SigmaSwap.
#
#   cfg(KEY, default)      any key from the app env file (APP_ENV_FILE)
#   base_url()             public https base of this app, no trailing slash
#   chain(cmd, \%request)  run the Python chain helper (sigmaswap.py) and return its decoded JSON
#
# SigmaSwap is a public, unauthenticated app with no database: there is no
# current_netid()/db_creds()/is_admin() here on purpose (see App_Summary.md).

use strict;
use warnings;
use Exporter 'import';
use File::Basename ();
use Cwd ();
use IPC::Open2;
use JSON::PP ();

our @EXPORT_OK = qw(cfg base_url chain);

# Directory of this module = the SigmaSwap app root. Apps in subdirectories
# (sigmamint/) share the helper script and the Python virtualenv found here.
our $ROOT = File::Basename::dirname(Cwd::abs_path(__FILE__));

my %ENVFILE;
my $loaded = 0;

sub _load {
    return if $loaded;
    $loaded = 1;
    my $file = $ENV{APP_ENV_FILE} or return;
    open(my $fh, '<', $file) or do {
        warn "AppConfig: cannot read APP_ENV_FILE ($!)\n";    # never print the path's contents
        return;
    };
    while (my $line = <$fh>) {
        $line =~ s/\r?\n\z//;
        next if $line =~ /^\s*(#|$)/;
        next unless $line =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/;
        my ($k, $v) = ($1, $2);
        $v =~ s/^(["'])(.*)\1$/$2/;
        $ENVFILE{$k} = $v;
    }
    close $fh;
}

sub cfg {
    my ($key, $default) = @_;
    _load();
    return (defined $ENVFILE{$key} && $ENVFILE{$key} ne '') ? $ENVFILE{$key} : $default;
}

# Public base URL of the app directory, e.g. https://my.ergoport.dev/cgi-bin/sigmaswap
# Derived from the request unless BASE_URL is set. BASE_URL always names the MAIN app
# directory; a sub-app passes its own directory name (base_url('sigmamint')) so its
# links, icon and signing URLs point at itself and not at SigmaSwap.
sub base_url {
    my ($sub) = @_;
    my $base = cfg('BASE_URL');
    if ($base) {
        $base =~ s{/+$}{};
        $base .= "/$sub" if defined $sub && $sub =~ /^[a-z]+$/;
    } else {
        my $host = $ENV{HTTP_HOST} || $ENV{SERVER_NAME} || 'localhost';
        $host = 'localhost' unless $host =~ /^[A-Za-z0-9.\-]+(:\d{1,5})?$/;
        my $https = (($ENV{HTTPS} || '') =~ /^(on|1)$/i) || (($ENV{HTTP_X_FORWARDED_PROTO} || '') eq 'https');
        my $dir = $ENV{SCRIPT_NAME} || '';
        $dir =~ s{/[^/]*$}{};
        $dir = '' unless $dir =~ m{^(/[A-Za-z0-9._\-]+)*$};
        $base = ($https ? 'https' : 'http') . "://$host$dir";
    }
    $base =~ s{/+$}{};
    return $base;
}

sub _fallback_explorer {
    my $url = cfg('EXPLORER_FALLBACK_URL', 'https://api-p2p.ergoplatform.com');
    return ($url =~ m{^https?://}i) ? $url : '';    # "none", "off", ... : no second explorer
}

# Run sigmaswap.py with a shell-free, list-form exec. The request goes in as JSON
# on stdin and the response is CAPTURED from stdout (it can never leak into the
# CGI response). The helper's stderr goes to the Apache error log.
sub chain {
    my ($cmd, $req, $timeout_override) = @_;
    die "bad helper command\n" unless $cmd =~ /^[a-z]+$/;
    my %req = %{ $req || {} };
    $req{cfg} = {
        explorer_url  => cfg('EXPLORER_URL',  'https://api.ergoplatform.com'),
        # asked when the explorer above does not answer; EXPLORER_FALLBACK_URL=none switches it off
        explorer_fallback_url => _fallback_explorer(),
        pools_api_url => cfg('POOLS_API_URL', 'https://api.ergodex.io/v1/amm/pools/stats'),
        min_tvl_usd   => cfg('MIN_TVL_USD',   100) + 0,
        miner_fee     => cfg('MINER_FEE',     1100000) + 0,
        order_min_ex_fee => cfg('ORDER_MIN_EX_FEE', 6000000) + 0,
        order_miner_fee  => cfg('ORDER_MINER_FEE',  2000000) + 0,
        use_mempool      => (cfg('USE_MEMPOOL', 1) ? JSON::PP::true : JSON::PP::false),
        lighthouse_upload_url => cfg('LIGHTHOUSE_UPLOAD_URL', 'https://upload.lighthouse.storage/api/v0/add'),
        rosen_lock_address    => cfg('ROSEN_LOCK_ADDRESS', ''),     # empty = the address built into sigmaswap.py
        rosen_minfee_nft      => cfg('ROSEN_MINFEE_NFT',   ''),
        swapuz_api_key        => cfg('SWAPUZ_API_KEY', ''),         # SECRET; empty = Swapuz switched off
        changelly_key_file    => cfg('CHANGELLY_KEY_FILE', ''),     # path of the SECRET key file; empty = Changelly switched off
        changelly_api_url     => cfg('CHANGELLY_API_URL', ''),      # empty = Changelly's own address
        site_url              => cfg('CONTRIBUTE_SITE_URL', 'https://ergoplatform.org'),    # SigmaContribute: the site whose contributor list is used
    };
    my $python = cfg('PYTHON', "$ROOT/venv/bin/python");
    my $script = "$ROOT/sigmaswap.py";
    my $timeout = $timeout_override || (cfg('HELPER_TIMEOUT', 40) + 0);
    # The wallet gives an app 45 seconds to answer (10 in wallets up to 2.5.2). A helper that is
    # allowed to run longer keeps working for a visitor who already saw a timeout, so no call
    # gets more than this, whatever it asks for. The visitor then gets a clear "try again".
    my $max = cfg('HELPER_TIMEOUT_MAX', 40) + 0;
    $timeout = $max if $max > 0 && $timeout > $max;

    my ($out, $pid) = ('', undef);
    my $ok = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        local $SIG{PIPE} = 'IGNORE';
        alarm $timeout;
        $pid = open2(my $rd, my $wr, $python, '-I', '-B', $script, $cmd);
        print {$wr} JSON::PP->new->utf8->encode(\%req);
        close $wr;
        local $/;
        $out = <$rd>;
        close $rd;
        waitpid($pid, 0);
        alarm 0;
        1;
    };
    if (!$ok) {
        my $err = $@ || 'unknown';
        alarm 0;
        if ($pid) { kill 'KILL', $pid; waitpid($pid, 0); }
        chomp $err;
        warn "sigmaswap: helper '$cmd' failed: $err\n";
        return { ok => 0, error => 'The service is busy. Please try again.' };
    }
    my $res = eval { JSON::PP->new->utf8->decode($out // '') };
    if (ref $res ne 'HASH') {
        warn "sigmaswap: helper '$cmd' returned no JSON (exit " . ($? >> 8) . ")\n";
        return { ok => 0, error => 'The service is temporarily unavailable.' };
    }
    return $res;
}

1;
