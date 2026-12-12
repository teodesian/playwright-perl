use strict;
use warnings;

use Test2::V0;
use lib 'xt/lib';
use Playwright::AuthorTest;
use Playwright;

use File::Temp qw(tempdir);
use File::Which;
use JSON::MaybeXS qw(decode_json);
use LWP::UserAgent;
use Net::EmptyPort;
use Time::HiRes ();

# Fall back to the chromium that playwright downloaded.  Ask before the browser cache is hidden below.
my $chromium = $ENV{PLAYWRIGHT_TEST_CHROMIUM}
    || File::Which::which('chromium') || File::Which::which('chromium-browser')
    || playwright_chromium();

skip_all 'Chromium not installed on this host.' unless $chromium && -x $chromium;

my $profile = tempdir(CLEANUP => 1);
my $browser_cache = tempdir(CLEANUP => 1);
local $ENV{PLAYWRIGHT_BROWSERS_PATH} = $browser_cache;

my $port = Net::EmptyPort::empty_port();
my $owner = $$;
# --no-sandbox is what playwright itself passes unless chromiumSandbox is true.  Without it, chromium aborts
# with "No usable sandbox" on hosts that restrict unprivileged user namespaces.  It loads only the page below.
# Chromium and every renderer it starts write their logging to its stderr, so it goes to a file and not to TAP.
my (undef, $browser_log) = File::Temp::tempfile(UNLINK => 1);
my $browser_pid = fork // die "Could not fork: $!";
if (!$browser_pid) {
    setpgrp(0, 0);
    open(STDOUT, '>', $browser_log) or die "Could not write $browser_log: $!";
    open(STDERR, '>&', \*STDOUT) or die "Could not redirect STDERR: $!";
    exec($chromium, '--no-sandbox',
        "--remote-debugging-port=$port", '--remote-debugging-address=127.0.0.1',
        "--user-data-dir=$profile", '--headless', '--no-first-run', 'data:text/html,<title>Preexisting</title>')
        or die "Could not start Chromium: $!";
}
# Chromium's helper processes outlive the main one briefly, and File::Temp cannot remove a profile they still write to.
# File::Temp was loaded first, so its own END block runs after this one.
END {
    if ($browser_pid && $$ == $owner) {
        kill 'TERM', -$browser_pid;
        waitpid $browser_pid, 0;
        for (1 .. 100) {
            last unless kill 0, -$browser_pid;
            Time::HiRes::sleep(0.1);
        }
    }
}

Net::EmptyPort::wait_port($port, 10) or die "Chromium CDP did not start.  Its output:\n" . browser_log();
my $http = "http://127.0.0.1:$port";
my $ua = LWP::UserAgent->new(timeout => 5);
my $discovery = $ua->get("$http/json/version");
ok($discovery->is_success, 'Chromium exposes HTTP CDP discovery') or BAIL_OUT('HTTP CDP discovery failed');
my $websocket = decode_json($discovery->decoded_content)->{webSocketDebuggerUrl};
like($websocket, qr{^ws://127\.0\.0\.1:$port/devtools/browser/}, 'Discovery returned a browser-level WebSocket');

subtest 'native Playwright browser server' => sub {
    my $handle = Playwright->new;
    my $browser = $handle->launch(type => 'chrome', headless => 1, executablePath => $chromium);
    my $process = $handle->server(browser => $browser, command => 'process');
    ok($process->{pid}, 'Ordinary launch connects to its own BrowserServer');
    my $page = $browser->newPage();
    $page->setContent('<title>Native Playwright fixture</title>');
    is($page->title(), 'Native Playwright fixture', 'Native Playwright connection can open a page');
    $page->close();
    $browser->close();
    $handle->quit();
};

for my $case (['HTTP CDP discovery', $http], ['HTTP CDP discovery with a trailing /', "$http/"], ['CDP WebSocket', $websocket]) {
    my ($label, $endpoint) = @$case;
    subtest $label => sub {
        my $handle = Playwright->new(cdp_uri => $endpoint);
        my $browser = $handle->launch(type => 'chrome');
        my $page = $browser->newPage();
        $page->setContent('<title>Attached CDP fixture</title>');
        is($page->title(), 'Attached CDP fixture', 'Attached with an empty Playwright browser cache');
        $page->close();
        like(
            dies { $handle->server(browser => $browser, command => 'process') },
            qr/no locally launched BrowserServer/,
            'server() refuses a browser that the bridge did not launch',
        );
        $browser->close();
        $handle->quit();
        ok($ua->get("$http/json/version")->is_success, 'The caller-owned Chromium process remains available');
        my @titles = map { $_->{title} } grep { $_->{type} eq 'page' } @{ decode_json($ua->get("$http/json/list")->decoded_content) };
        ok((grep { $_ eq 'Preexisting' } @titles), 'The tab that was open before the attach is still open')
            or diag "Open tabs: @titles";
    };
}

# The bare host:port is an address only for HTTP discovery.  A ws:// URL goes to chromium as it is,
# and chromium serves the browser only under /devtools/browser/<id>.
subtest 'CDP WebSocket without the devtools path' => sub {
    my $handle = Playwright->new(cdp_uri => "ws://127.0.0.1:$port");
    my $error = dies { $handle->launch(type => 'chrome') };
    ok($error, 'launch() fails instead of attaching');
    unlike($error, qr/Executable doesn't exist/, 'It fails on the connection, not on a missing local browser');
    $handle->quit();
};

done_testing();

sub browser_log {
    open(my $fh, '<', $browser_log) or return "(could not read $browser_log: $!)";
    local $/;
    return <$fh>;
}

# Only the node API of playwright knows where it put its browsers.
sub playwright_chromium {
    my $path = qx{node -e "process.stdout.write(require('playwright').chromium.executablePath())" 2>/dev/null};
    return $? ? undef : $path;
}
