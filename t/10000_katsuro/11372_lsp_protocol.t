use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use JSON::PP ();
use Brocken::LSP;
my $JSON = JSON::PP->new->canonical->utf8;

sub frame ($message) {
    my $payload = $JSON->encode($message);
    return "Content-Length: " . length($payload) . "\r\n\r\n" . $payload;
}

sub read_frames ($buffer_ref) {
    my @messages;
    while ( $$buffer_ref =~ s/\AContent-Length: (\d+)\r\n\r\n// ) {
        my $length = $1;
        last if length($$buffer_ref) < $length;
        push @messages, $JSON->decode( substr( $$buffer_ref, 0, $length, '' ) );
    }
    return @messages;
}

sub hover_source {
    return <<'BROCKEN';
use brocken::pod6;

=for method greet
Greets one caller.

sub greet(String $who) :returns(String) { return $who; }

exit 0;
BROCKEN
}
subtest 'initialize, shutdown, and exit' => sub {
    my $lsp = Brocken::LSP->new();
    my @out = @{ $lsp->handle_message( { jsonrpc => '2.0', id => 1, method => 'initialize', params => {} } ) };
    is scalar @out,                       1,     'initialize returns one response';
    is $out[0]{id},                       1,     'response keeps the request id';
    is $out[0]{result}{serverInfo}{name}, 'bkn', 'server identifies itself';
    ok $out[0]{result}{capabilities}{hoverProvider}, 'hover capability is advertised';
    ok !$lsp->should_exit,                           'not exiting after initialize';
    @out = @{ $lsp->handle_message( { jsonrpc => '2.0', id => 2, method => 'shutdown', params => {} } ) };
    is scalar @out,     1,     'shutdown returns one response';
    is $out[0]{result}, undef, 'shutdown result is null';
    ok !$lsp->should_exit, 'shutdown alone does not exit the daemon';
    @out = @{ $lsp->handle_message( { jsonrpc => '2.0', method => 'exit', params => {} } ) };
    is scalar @out, 0, 'exit is a notification';
    ok $lsp->should_exit, 'exit stops the daemon';
};
subtest 'didOpen publishes diagnostics and hover uses the open document' => sub {
    my $lsp = Brocken::LSP->new();
    my $uri = 'file:///hover.brocken';
    my @out = @{
        $lsp->handle_message(
            {   jsonrpc => '2.0',
                method  => 'textDocument/didOpen',
                params  => { textDocument => { uri => $uri, text => hover_source(), languageId => 'brocken', version => 1 } }
            }
        )
    };
    is scalar @out,                  1,                                 'didOpen publishes diagnostics';
    is $out[0]{method},              'textDocument/publishDiagnostics', 'notification method is correct';
    is $out[0]{params}{uri},         $uri,                              'notification names the document';
    is $out[0]{params}{diagnostics}, [],                                'clean source has no diagnostics';
    @out = @{
        $lsp->handle_message(
            {   jsonrpc => '2.0',
                id      => 3,
                method  => 'textDocument/hover',
                params  => { textDocument => { uri => $uri }, position => { line => 5, character => 6 } }
            }
        )
    };
    is scalar @out,                      1,                    'hover returns one response';
    is $out[0]{result}{contents}{value}, 'Greets one caller.', 'hover body comes from attached Pod6 docs';
    @out = @{
        $lsp->handle_message(
            {   jsonrpc => '2.0',
                method  => 'textDocument/didChange',
                params  => {
                    textDocument   => { uri => $uri, version => 2 },
                    contentChanges =>
                        [ { text => "use brocken::pod6;\n=begin data :name<defaults>\nvalue\n=end data\nexit length(pod_data('missing'));\n" } ]
                }
            }
        )
    };
    is scalar @out, 1, 'didChange publishes diagnostics';
    like $out[0]{params}{diagnostics}[0]{message}, qr/No Pod6 data block named 'missing'/, 'diagnostic message is preserved';
};
subtest 'framed stdio session' => sub {
    my $input = join '', frame( { jsonrpc => '2.0', id => 1, method => 'initialize', params => {} } ),
        frame(
        {   jsonrpc => '2.0',
            method  => 'textDocument/didOpen',
            params  => { textDocument => { uri => 'file:///session.brocken', text => hover_source(), version => 1 } }
        }
        ),
        frame(
        {   jsonrpc => '2.0',
            id      => 2,
            method  => 'textDocument/hover',
            params  => { textDocument => { uri => 'file:///session.brocken' }, position => { line => 5, character => 6 } }
        }
        ),
        frame( { jsonrpc => '2.0', id => 3, method => 'shutdown', params => {} } ), frame( { jsonrpc => '2.0', method => 'exit', params => {} } );
    open my $in, '<', \$input or die "Cannot open input scalar: $!";
    my $output = '';
    open my $out, '>', \$output or die "Cannot open output scalar: $!";
    my $lsp = Brocken::LSP->new( in => $in, out => $out );
    ok $lsp->run, 'daemon ran to exit';
    my @messages = read_frames( \$output );
    is scalar @messages,                      4,                                 'four framed messages were written';
    is $messages[0]{id},                      1,                                 'initialize response is first';
    is $messages[1]{method},                  'textDocument/publishDiagnostics', 'diagnostics notification is second';
    is $messages[2]{result}{contents}{value}, 'Greets one caller.',              'hover response is third';
    is $messages[3]{id},                      3,                                 'shutdown response is fourth';
    ok $lsp->should_exit, 'session stopped after exit';
};
subtest 'malformed JSON does not crash the daemon' => sub {
    my $input = "Content-Length: 3\r\n\r\n{]}" . frame( { jsonrpc => '2.0', id => 4, method => 'initialize', params => {} } );
    open my $in, '<', \$input or die "Cannot open input scalar: $!";
    my $output = '';
    open my $out, '>', \$output or die "Cannot open output scalar: $!";
    my $lsp = Brocken::LSP->new( in => $in, out => $out );
    ok $lsp->run, 'daemon survived invalid JSON';
    my @messages = read_frames( \$output );
    is scalar @messages,     2,                    'two framed messages were written';
    is $messages[0]{method}, 'window/showMessage', 'parse error becomes a client message';
    is $messages[1]{id},     4,                    'later valid messages still get responses';
};
subtest 'unknown methods return a method-not-found error' => sub {
    my $lsp = Brocken::LSP->new();
    my @out = @{ $lsp->handle_message( { jsonrpc => '2.0', id => 9, method => 'textDocument/completion', params => {} } ) };
    is scalar @out,           1,     'one error response returned';
    is $out[0]{error}{code}, -32601, 'standard method-not-found code';
    like $out[0]{error}{message}, qr/Method not found/, 'error message names the failure';
};
subtest 'bkn exposes the lsp command' => sub {
    open my $fh, '<', 'bin/bkn' or die "Cannot read bin/bkn: $!";
    my $script = do { local $/; <$fh> };
    close $fh;
    like $script, qr/^\s+lsp\s+Start a stdio JSON-RPC language server\s*$/m, 'help text lists lsp';
    like $script, qr/elsif \(\$cmd eq 'lsp'\)/,                              'lsp command is dispatched';
    like $script, qr/Brocken::LSP->new\(\)/,                                 'lsp command constructs the protocol daemon';
};
done_testing;
