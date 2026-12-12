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

my $chromium = $ENV{PLAYWRIGHT_TEST_CHROMIUM}
    || File::Which::which('chromium') || File::Which::which('chromium-browser');

skip_all 'Chromium not installed on this host.' unless $chromium;

my $profile = tempdir(CLEANUP => 1);
my $browser_cache = tempdir(CLEANUP => 1);
local $ENV{PLAYWRIGHT_BROWSERS_PATH} = $browser_cache;

my $port = Net::EmptyPort::empty_port();
my $owner = $$;
my $browser_pid = open(my $browser_pipe, '|-', $chromium,
    "--remote-debugging-port=$port", '--remote-debugging-address=127.0.0.1',
    "--user-data-dir=$profile", '--headless', '--no-first-run', 'about:blank')
    or die 'Could not start Chromium';
END {
    if ($browser_pid && $$ == $owner) {
        kill 'TERM', $browser_pid;
        close $browser_pipe;
    }
}

Net::EmptyPort::wait_port($port, 10) or die 'Chromium CDP did not start';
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

for my $case (['HTTP CDP discovery', $http], ['CDP WebSocket', $websocket]) {
    my ($label, $endpoint) = @$case;
    subtest $label => sub {
        my $handle = Playwright->new(cdp_uri => $endpoint);
        my $browser = $handle->launch(type => 'chrome');
        my $page = $browser->newPage();
        $page->setContent('<title>Attached CDP fixture</title>');
        is($page->title(), 'Attached CDP fixture', 'Attached with an empty Playwright browser cache');
        $page->close();
        $browser->close();
        $handle->quit();
        ok($ua->get("$http/json/version")->is_success, 'The caller-owned Chromium process remains available');
    };
}

done_testing();
