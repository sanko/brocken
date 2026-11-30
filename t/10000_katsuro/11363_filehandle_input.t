use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[temp_path wasm_platform];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# The input slice reuses the opaque descriptor from 11359/11362. Each read-capable handle owns one raw 4 KiB read-ahead
# record outside the managed heap; its pointer is packed above the descriptor's error byte. `readline` boxes the line as
# a String (or returns the null box at EOF), and `eof` reports false while buffered bytes remain. Wasm still rejects
# these paths until WASI IO imports exist.
sub write_input ( $name, $content ) {
    my $path = temp_path($name);
    open my $fh, '>:raw', $path or die "open $path: $!";
    print {$fh} $content;
    close $fh or die "close $path: $!";
    return $path;
}

sub link_host ($src) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($src);
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('filehandle_input') . $brocken->ext;
    $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
    return $file;
}

sub host_run ( $src, $stdin = undef ) {
    my $file     = link_host($src);
    my $in_path  = temp_path('filehandle_input_stdin_data');
    my $out_path = temp_path('filehandle_input_stdout_data');
    my $err_path = temp_path('filehandle_input_stderr_data');
    open my $feed, '>:raw', $in_path or die "open $in_path: $!";
    print {$feed} $stdin // '';
    close $feed or die "close $in_path: $!";

    # Shell redirection gives the child a real file for stdin. An Open3 pipe can stay open in the child on Windows, so
    # `eof()` would block forever waiting for a pipe EOF that the parent had already signalled.
    my $status = system(qq["$file" < "$in_path" > "$out_path" 2> "$err_path"]) >> 8;
    my $stdout = do { local $/; open my $fh, '<:raw', $out_path or die "open $out_path: $!"; <$fh> }
        // '';
    my $stderr = do { local $/; open my $fh, '<:raw', $err_path or die "open $err_path: $!"; <$fh> }
        // '';
    unlink $file if -e $file;
    for my $path ( $in_path, $out_path, $err_path ) { unlink $path if -e $path }

    if ( $^O eq 'MSWin32' ) {
        for ( $stdout, $stderr ) {s/\r\n/\n/g}
    }
    return ( $stdout, $stderr, $status );
}

sub native_source ($path) {
    return <<"BROCKEN";
use feature 'brocken_native_types';
my ptr \$fh = open("r", "$path");
my \$a = <\$fh>;
say eof(\$fh);
my \$b = readline(\$fh);
say eof(\$fh);
my \$c = <\$fh>;
say eof(\$fh);
my \$d = <\$fh>;
say defined(\$d);
say eof(\$fh);
close(\$fh);
exit 0;
BROCKEN
}
subtest 'diamond reads and named input builtins have compact AST nodes' => sub {
    my $prog = Brocken->new->parse(<<'BROCKEN');
my $a = <$fh>;
my $b = <STDIN>;
my $c = <>;
my $d = readline;
my $e = readline($fh);
say eof;
say eof($fh);
exit 0;
BROCKEN
    is( $prog->statements->@*, 8, 'five declarations, two says, exit' );
    my @init = map { $_->init } $prog->statements->@[ 0 .. 4 ];
    is( $init[0]->func_name, 'readline', '<$fh> is a readline call' );
    ok( $init[0]->builtin_io, 'it is stamped as the builtin' );
    is( $init[0]->handle_expr->name, 'fh',       'the variable becomes the handle expression' );
    is( $init[1]->handle,            'STDIN',    '<STDIN> records the standard input handle' );
    is( $init[2]->handle,            'STDIN',    '<> defaults to STDIN' );
    is( $init[2]->handle_expr,       undef,      '<> has no variable handle' );
    is( $init[3]->func_name,         'readline', 'bare readline is a call' );
    ok( $init[3]->builtin_io, 'bare readline is the builtin' );
    is( $init[3]->args->@*,        0,    'it defaults to STDIN' );
    is( $init[4]->args->[0]->name, 'fh', 'readline($fh) keeps the handle in args' );
    ok( $init[4]->builtin_io, 'readline($fh) is the builtin' );
    my $bare_eof = $prog->statements->[5]->args->[0];
    is( $bare_eof->func_name, 'eof', 'bare eof is a call' );
    ok( $bare_eof->builtin_io, 'bare eof is the builtin' );
    is( $bare_eof->args->@*, 0, 'it defaults to STDIN' );
    my $eof_handle = $prog->statements->[6]->args->[0];
    is( $eof_handle->args->[0]->name, 'fh', 'eof($fh) keeps the handle in args' );
    ok( $eof_handle->builtin_io, 'eof($fh) is the builtin' );
};
subtest 'user subs win over named builtins but not diamond syntax' => sub {
    my $prog = Brocken->new->parse(<<'BROCKEN');
sub readline { return 7; }
sub eof { return 8; }
my $a = readline();
my $b = <STDIN>;
say eof();
exit 0;
BROCKEN
    my $stmts = $prog->statements;
    ok( !$stmts->[2]->init->builtin_io, 'readline() resolves to the user sub' );
    ok( $stmts->[3]->init->builtin_io,  '<STDIN> is still the readline builtin' );
    is( $stmts->[3]->init->handle, 'STDIN', 'diamond syntax keeps its standard handle' );
    ok( !$stmts->[4]->args->[0]->builtin_io, 'eof() resolves to the user sub' );

    # A leading `<` is only the diamond operator when no left operand precedes it.
    my $cmp = Brocken->new->parse('my $x = $a < $b; exit 0;')->statements->[0]->init;
    ok( $cmp->isa('Brocken::Katsuro::AST::Expr::BinOp'), 'infix < is still a binary operator' );
    is( $cmp->op, '<', 'it keeps its comparison spelling' );
};
subtest 'readline and eof lower through the raw read-ahead buffer' => sub {
    my $src = <<'BROCKEN';
use feature 'brocken_native_types';
my ptr $fh = open("r", "NUL");
my $line = <$fh>;
say eof($fh);
close($fh);
exit 0;
BROCKEN
    my ($text) = Brocken->new->compile($src)->as_string =~ /(define i64 \@_BROCKEN_ENTRY\b.*?\n\})/s;
    ok( $text, 'found the entry body' );
    like( $text, qr/call\s+ptr\s+\@malloc\(i64\s+4136\)/, 'one raw record holds the 40-byte header and 4096 bytes' );
    like( $text, qr/shl\s+ptr\s+%\S+,\s+i64\s+8/,         'the raw pointer is packed above the error byte' );
    like( $text, qr/lshr\s+i64\s+%\S+,\s+8/,              'input reads unpack the raw pointer' );
    like( $text, qr/call\s+i64\s+\@(?:_)?read\(i64\s+%/,  'readline refills through the descriptor fd' );
    like( $text, qr/\bbox\s+ptr\s+%/,                     'a line is boxed as a String value' );
    like( $text, qr/call\s+void\s+\@free\(ptr\s+%/,       'close releases the raw record' );
    is( scalar( $text =~ /call\s+ptr\s+\@Brocken::Runtime::bump_alloc\([^,]+,\s*i64\s+32\)/g ), 1, 'open still allocates one 32-byte descriptor' );
    like( $text, qr/store\s+i64\s+67371009\b/, 'the descriptor keeps its leaf tag-4 header' );
};
subtest 'lines, buffered eof, and the final unterminated line round-trip' => sub {
    my $path = write_input( 'filehandle_input_lines', "one\ntwo\nthree" );
    my ( $out, $err, $status ) = host_run( native_source($path) );
    is( $out,    "\n\n1\n\n1\n", 'eof stays false while lines remain buffered, then true after EOF' );
    is( $err,    '',             'no diagnostics reach stderr' );
    is( $status, 0,              'the program exits normally' );
};
subtest 'long lines accumulate across raw refills' => sub {
    my $path = write_input( 'filehandle_input_long', ( 'x' x 10000 ) . "\nlast" );
    my $src  = <<"BROCKEN";
use feature 'brocken_native_types';
my ptr \$fh = open("r", "$path");
my \$long = <\$fh>;
my \$last = <\$fh>;
my \$past = <\$fh>;
say length(\$long);
say length(\$last);
say \$last;
say defined(\$past);
say eof(\$fh);
close(\$fh);
exit 0;
BROCKEN
    my ( $out, $err, $status ) = host_run($src);
    is( $out,    "10001\n4\nlast\n\n1\n", 'the 10001-byte line and the final line both survive refills' );
    is( $err,    '',                      'no diagnostics reach stderr' );
    is( $status, 0,                       'the program exits normally' );
};
subtest '<STDIN> and <> share one buffered descriptor' => sub {
    my $src = <<'BROCKEN';
my $a = <STDIN>;
my $b = <>;
say $a;
say $b;
say eof();
exit 0;
BROCKEN
    my ( $out, $err, $status ) = host_run( $src, "alpha\nbeta\n" );
    is( $out,    "alpha\n\nbeta\n\n1\n", 'both operators read consecutive lines and eof sees the shared buffer' );
    is( $err,    '',                     'no diagnostics reach stderr' );
    is( $status, 0,                      'the program exits normally' );
};
subtest 'malformed input builtin calls have explicit diagnostics' => sub {
    my @cases = (
        [ 'my $x = <STDOUT>;',       qr/Brocken I\/O: 'STDOUT' is not an input handle/ ],
        [ 'my $x = <STDERR>;',       qr/Brocken I\/O: 'STDERR' is not an input handle/ ],
        [ 'my $x = <1>;',            qr/Expected a handle or '>' after '<'/ ],
        [ 'my $x = <$fh;',           qr/Expected '>' after input handle/ ],
        [ 'my $x = readline(1, 2);', qr/Brocken I\/O: readline expects at most one handle/ ],
        [ 'say eof(1, 2);',          qr/Brocken I\/O: eof expects at most one handle/ ],
        [ 'my $x = readline(1);',    qr/Brocken I\/O: readline expects a ptr handle/ ],
        [ 'say eof(1);',             qr/Brocken I\/O: eof expects a ptr handle/ ]
    );
    for my $case (@cases) {
        my ( $code, $re ) = $case->@*;
        my $src = "use feature 'brocken_native_types';\n$code\nexit 0;";
        my $err;
        eval { Brocken->new->compile($src); 1 } or $err = $@;
        like( $err, $re, "$code is rejected" );
    }
};
subtest 'Wasm rejects input handles until WASI IO imports exist' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $code (
        'my ptr $fh = open("r", "NUL"); my $x = <$fh>; exit 0;',
        'my $x = <STDIN>; exit 0;',
        'my $x = readline(); exit 0;',
        'say eof(); exit 0;'
    ) {
        my $src = "use feature 'brocken_native_types'; $code";
        my $err;
        eval { $brocken->compile($src); 1 } or $err = $@;
        like( $err, qr/Brocken I\/O: file-backed handles are not supported on Wasm yet/, 'Wasm compile is rejected' );
    }
};
done_testing;
