use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Lexer;
use File::Basename qw[dirname];
use File::Spec;
use File::Temp            qw[tempdir];
use Test2::Tools::Brocken qw[answers executable_targets];
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub pod_source {
    return <<'BROCKEN';
use brocken::pod6;

=head1 NAME
pod6 smoke test

=for method greet :kind<Method>
Greets one caller.

sub greet(String $who) :returns(String) { return $who; }

=begin data :name<defaults>
retries => 3
=end data

=begin meta :target<x86_64-pc-linux-gnu>
:doc<internal>
=end meta

say('ok');
BROCKEN
}
subtest 'default lexer still skips POD' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => "=head1 OLD\n\nnot code\n\n=cut\nsay('ok');" )->lex();
    is scalar( grep { $_->{type} eq 'POD' } @$tokens ), 0, 'no POD tokens without opt-in';
    ok( ( grep { $_->{type} eq 'KEYWORD' && $_->{value} eq 'say' } @$tokens ), 'code after =cut still lexes' );
};
subtest 'Pod6 lexer emits structured tokens' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => pod_source(), pod6 => 1 )->lex();
    my @pod    = grep { $_->{type} eq 'POD' } @$tokens;
    is scalar @pod, 4, 'four POD blocks';
    is( [ map { $_->{directive} } @pod ], [qw[head1 for begin begin]], 'directives are preserved' );
    is $pod[1]{name},     'method',        '=for subject names the declarator kind';
    is $pod[1]{argument}, 'greet',         '=for subject names the declaration';
    is $pod[1]{config},   ':kind<Method>', 'config text is separated from the subject';
    is $pod[2]{name},     'data',          'begin block name is preserved';
    like $pod[0]{body}, qr/pod6 smoke test/, 'heading body includes its text';
};
subtest 'config parser keeps Raku spellings inert' => sub {
    my $cfg = Brocken::Katsuro::Pod->parse_config(':kind<Method> :numbered :!draft :lang<brocken> :caption("A table")');
    is $cfg->get('kind'),      'Method',  ':key<value> is parsed';
    is $cfg->flag('numbered'), 1,         ':key is a true flag';
    is $cfg->flag('draft'),    0,         ':!key is a false flag';
    is $cfg->get('lang'),      'brocken', ':lang<brocken> is parsed';
    is $cfg->get('caption'),   'A table', ':key("value") strips quotes';
};
subtest 'Pod6 DATA token stays opaque' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => "__DATA__\nraw <x>\n", pod6 => 1 )->lex();
    my ($data) = grep { $_->{type} eq 'DATA' } @$tokens;
    ok( $data, 'DATA token emitted' );
    is $data->{value},                                                               '__DATA__',  'marker is the token value';
    is $data->{body},                                                                "raw <x>\n", 'body is kept verbatim';
    is scalar( grep { $_->{type} eq 'IDENT' || $_->{type} eq 'KEYWORD' } @$tokens ), 0,           'no code tokens are produced after the data marker';
};
subtest 'Pod6 document tree and declarator attachment' => sub {
    my $prog = Brocken->new->parse( pod_source(), 'pod6.brocken' );
    my $doc  = $prog->pod;
    isa_ok( $doc, ['Brocken::Katsuro::Pod::Document'] );
    is scalar @{ $doc->blocks }, 4, 'four document blocks';
    my $greet = $doc->for_symbol('greet');
    isa_ok( $greet, ['Brocken::Katsuro::Pod::Block'] );
    is $greet->text,                  'Greets one caller.', 'declarator doc is indexed by symbol';
    is $greet->config->get('kind'),   'Method',             'config value is parsed';
    is $prog->pod_for('greet')->text, 'Greets one caller.', 'Program->pod_for is the tooling entry point';
    my $data = $doc->data('defaults');
    isa_ok( $data, ['Brocken::Katsuro::Pod::Block'] );
    is $data->kind, 'data', 'data block has the data kind';
    like $data->text, qr/retries => 3/, 'data body is opaque for now';
    my $decl = $prog->statements->[0];
    isa_ok( $decl,      ['Brocken::Katsuro::AST::Stmt::SubDecl'] );
    isa_ok( $decl->why, ['Brocken::Katsuro::Pod::Block'] );
    is $decl->why->text,       'Greets one caller.', 'nearest declarator block is attached as .WHY';
    is $decl->wherefore->text, 'Greets one caller.', '.WHEREFORE is an alias for .WHY';
    like $doc->render_markdown('pod6'), qr/# NAME/, 'renderer emits headings';
};
subtest 'declarator docs attach inside classes' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
class Point {
=for field x
The x coordinate.

    field i64 $x :param :reader;

=for method move
Moves the point.

    method move(i64 $dx) :returns(i64) { return $dx; }
}
BROCKEN
    my $prog  = Brocken->new->parse( $src, 'class_pod.brocken' );
    my $class = $prog->statements->[0];
    isa_ok( $class, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is $class->fields->[0]->why->text,      'The x coordinate.', 'field gets its declarator doc';
    is $class->methods->[0]->why->text,     'Moves the point.',  'method gets its declarator doc';
    is $prog->pod_for('Point::move')->text, 'Moves the point.',  'class docs are indexed by qualified symbol';
};
subtest 'API and feature opt-ins' => sub {
    my $api_src = "=for sub f\nDocs.\n\nsub f() :returns(i64) { return 1; }";
    my $api_doc = Brocken->new( pod6 => 1 )->parse($api_src)->pod;
    isa_ok( $api_doc, ['Brocken::Katsuro::Pod::Document'], 'Brocken->new(pod6 => 1) enables parsing' );
    my $feature_src = "use feature 'pod6';\n=for sub g\nDocs.\n\nsub g() :returns(i64) { return 2; }";
    my $feature_doc = Brocken->new->parse($feature_src)->pod;
    isa_ok( $feature_doc, ['Brocken::Katsuro::Pod::Document'], "use feature 'pod6' enables parsing" );
};
subtest 'meta annotations require an explicit gate' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6 :meta;
=begin meta :target<x86_64-pc-linux-gnu> :abi<gnu> :category<api> :lang<brocken> :renderer<markdown>
:doc<internal>
:link<Build::Meta>
:import<Pod::Types>
=end meta

exit 7;
BROCKEN
    my $doc = Brocken->new->parse($src)->pod;
    isa_ok( $doc, ['Brocken::Katsuro::Pod::Document'] );
    ok $doc->meta_gate, ':meta gate is recorded on the document';
    is $doc->meta('target'), 'x86_64-pc-linux-gnu', 'target annotation is indexed';
    is $doc->meta('abi'),    'gnu',                 'ABI annotation is indexed';
    is $doc->meta('doc'),    'internal',            'colon-prefixed body line is parsed';
    is( [ $doc->meta_values('category') ], ['api'], 'meta_values returns every occurrence' );
    my @meta = grep { $_->kind eq 'meta' } @{ $doc->blocks };
    is scalar @meta,                    1,             'meta block remains in the document tree';
    is $meta[0]->config->get('link'),   'Build::Meta', 'link hint is parsed inertly';
    is $meta[0]->config->get('import'), 'Pod::Types',  'import hint is parsed inertly';
    answers( $src, 7, 'meta metadata does not affect execution', targets => [@native_targets] );
};
subtest 'meta config stays inert without the gate' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=begin meta :execute<not-allowed> :doc<internal>
body prose stays opaque
=end meta
exit 7;
BROCKEN
    my $doc = Brocken->new->parse($src)->pod;
    ok !$doc->meta_gate, 'document records that the meta gate is off';
    is $doc->meta('doc'),     undef, 'meta queries return nothing without the gate';
    is $doc->meta('execute'), undef, 'unvalidated keys are not exposed';
    ok( ( grep { $_->kind eq 'meta' } @{ $doc->blocks } ), 'meta block is still opaque document text' );
};
subtest 'meta gate enforces its whitelist' => sub {
    my $bad_key = "use brocken::pod6 :meta;\n=begin meta :execute<no>\n=end meta\nexit 0;";
    my $err     = dies { Brocken->new->parse($bad_key) };
    like $err, qr/Unsupported Pod6 meta config ':execute'/, 'unknown meta key is rejected under the gate';
    my $bad_value = "use brocken::pod6 :meta;\n=begin meta :target<../../etc/passwd>\n=end meta\nexit 0;";
    $err = dies { Brocken->new->parse($bad_value) };
    like $err, qr/Invalid value.*:target/, 'path-like target value is rejected';
    my $api_doc = Brocken->new( pod6_meta => 1 )->parse("=begin meta :doc<public>\n=end meta\nexit 0;")->pod;
    ok $api_doc->meta_gate, 'Brocken->new(pod6_meta => 1) enables the gate';
    is $api_doc->meta('doc'), 'public', 'API gate indexes whitelisted values';
};
subtest 'no opt-in leaves the executable AST unchanged' => sub {
    my $src  = "=head1 OLD\n\nnot code\n\n=cut\nsay('ok');";
    my $prog = Brocken->new->parse($src);
    is $prog->pod,                    undef, 'no document tree without opt-in';
    is scalar @{ $prog->statements }, 1,     'only the real statement is parsed';
};
subtest 'unknown directives remain opaque text' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => "=future-thing :x<1>\nbody\n\n=cut\n", pod6 => 1 )->lex();
    my ($pod) = grep { $_->{type} eq 'POD' } @$tokens;
    is $pod->{name}, 'future-thing', 'unknown directive is kept as a block name';
    is $pod->{body}, "body\n",       'unknown directive body is not tokenized';
};
subtest 'Pod6 source still compiles and runs' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=head1 EXAMPLE
Documentation is inert.

=cut
exit 7;
BROCKEN
    answers( $src, 7, 'POD6 metadata does not affect execution', targets => [@native_targets] );
};
subtest 'Perl-compatible POD source still compiles and runs' => sub {
    my $src = "=head1 OLD\n\nnot code\n\n=cut\nexit 7;";
    answers( $src, 7, 'default POD skipping does not affect execution', targets => [@native_targets] );
};
subtest 'one document tree renders markdown, HTML, and text' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=head1 NAME <demo>
Docs & more.

=begin code :lang<brocken>
say('hi');
=end code

=begin data :name<defaults>
retries => 3
=end data

sub demo() :returns(i64) { return 1; }
BROCKEN
    my $doc = Brocken->new->parse($src)->pod;
    isa_ok( $doc, ['Brocken::Katsuro::Pod::Document'] );
    like $doc->render_markdown('demo'), qr/# NAME <demo>/, 'markdown keeps heading text';
    like $doc->render_markdown('demo'), qr/```brocken/,    'markdown emits fenced code';
    my $html = $doc->render_html('demo');
    like $html, qr/<!DOCTYPE html>/,            'HTML renderer emits a document';
    like $html, qr|<h1>demo</h1>|,              'HTML title is rendered';
    like $html, qr|<h1>NAME &lt;demo&gt;</h1>|, 'HTML escapes heading text';
    like $html, qr/class="language-brocken"/,   'code language becomes a CSS class';
    like $html, qr/retries =&gt; 3/,            'HTML escapes data bodies';
    like $html, qr/data-name="defaults"/,       'data block name is preserved';
    my $text = $doc->render_text('demo');
    like $text, qr/^demo\n=+\n/m,         'text renderer underlines the title';
    like $text, qr/^NAME <demo>\n-+\n/m,  'text renderer underlines headings';
    like $text, qr/^    say\('hi'\);/m,   'text renderer indents code';
    like $text, qr/^\[data: defaults\]/m, 'text renderer names data blocks';
};
subtest 'bkn fmt leaves POD and data regions opaque' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = File::Spec->catfile( $dir, 'fmt.brocken' );
    open my $fh, '>', $file or die "Cannot write $file: $!\n";
    print {$fh} "=head1 TITLE\nbody   \n\n=cut\nsay('ok');   \n\n__DATA__\nraw   \n";
    close $fh;
    my $lib = File::Spec->catdir( dirname(__FILE__), '..', '..', 'blib', 'lib' );
    my $bkn = File::Spec->catfile( dirname(__FILE__), '..', '..', 'bin', 'bkn' );
    is system( $^X, '-I', $lib, $bkn, '-q', 'fmt', $file ), 0, 'bkn fmt succeeds';
    open my $in, '<', $file or die "Cannot read $file: $!\n";
    my $formatted = do { local $/; <$in> };
    close $in;
    like $formatted, qr/^body   $/m,      'POD body whitespace is preserved';
    like $formatted, qr/^say\('ok'\);$/m, 'code trailing whitespace is removed';
    like $formatted, qr/^raw   $/m,       'data body whitespace is preserved';
};
subtest 'bkn command surface includes the Pod6 gate' => sub {
    my $bkn = File::Spec->catfile( dirname(__FILE__), '..', '..', 'bin', 'bkn' );
    open my $fh, '<', $bkn or die "Cannot read $bkn: $!\n";
    my $shebang = <$fh>;
    my $script  = do { local $/; <$fh> };
    close $fh;
    is $shebang, "#!/usr/bin/env perl\n", 'bkn has a portable shebang';
    like $script, qr/'pod6'\s*=>\s*\\\$pod6/,                                   'build/run/check accept --pod6';
    like $script, qr/'pod6-meta'\s*=>\s*\\\$pod6_meta/,                         'build/run/check accept --pod6-meta';
    like $script, qr/'strip-runtime-lines!'\s*=>\s*\\\$strip_runtime_lines/,    'build/run/check accept --strip-runtime-lines';
    like $script, qr/'dce!'\s*=>\s*\\\$dce/,                                    'build/run/check accept --dce';
    like $script, qr/'abi-dce!'\s*=>\s*\\\$abi_dce/,                            'build/run/check accept --abi-dce';
    like $script, qr/'runtime-library=s'\s*=>\s*\\\$runtime_library/,           'build/run/check accept --runtime-library';
    like $script, qr/dce\s*=>\s*\$dce/,                                         'build/run/check pass the DCE flag into the output options';
    like $script, qr/abi_dce\s*=>\s*\$abi_dce/,                                 'build/run/check pass the ABI-DCE flag into the output options';
    like $script, qr/build-runtime/,                                            'bkn exposes the shared runtime build command';
    like $script, qr/Brocken->new\(pod6 => 1\)/,                                'bkn doc enables Pod6 implicitly';
    like $script, qr/'f\|format=s'/,                                            'bkn doc accepts --format';
    like $script, qr/Getopt::Long::Configure\(qw\[pass_through no_permute\]\)/, 'global option parsing preserves subcommand flags';
    my $lib = File::Spec->catdir( dirname(__FILE__), '..', '..', 'blib', 'lib' );
    open my $build_help, '-|', $^X, '-I', $lib, $bkn, 'build', '--pod6', '--help' or die "Cannot run bkn build --help: $!\n";
    my $build_usage = do { local $/; <$build_help> };
    close $build_help;
    like $build_usage, qr/--pod6/,                   'build --pod6 --help reaches the subcommand';
    like $build_usage, qr/--pod6-meta/,              'build --pod6-meta --help reaches the subcommand';
    like $build_usage, qr/--no-strip-runtime-lines/, 'build --help documents the runtime line opt-out';
    like $build_usage, qr/--dce/,                    'build --help documents the DCE opt-in';
    like $build_usage, qr/--no-dce/,                 'build --help documents the DCE opt-out';
    like $build_usage, qr/--abi-dce/,                'build --help documents the ABI-DCE opt-in';
    like $build_usage, qr/--runtime-library/,        'build --help documents the runtime library name';
    open my $runtime_help, '-|', $^X, '-I', $lib, $bkn, 'build-runtime', '--help' or die "Cannot run bkn build-runtime --help: $!\n";
    my $runtime_usage = do { local $/; <$runtime_help> };
    close $runtime_help;
    like $runtime_usage, qr/bkn build-runtime/, 'build-runtime has its own help';
    like $runtime_usage, qr/--runtime-library/, 'build-runtime help documents the import name';
    open my $doc_help, '-|', $^X, '-I', $lib, $bkn, 'doc', '--format', 'html', '--help' or die "Cannot run bkn doc --help: $!\n";
    my $doc_usage = do { local $/; <$doc_help> };
    close $doc_help;
    like $doc_usage, qr/--format/, 'doc --format --help reaches the subcommand';
};
subtest 'literal Pod reads fold into existing string constants' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;

=begin data :name<defaults>
retries => 3
=end data

exit length(pod_data('defaults'));
BROCKEN
    my $module = Brocken->new->compile($src);
    my ($label) = grep { $module->rodata->{$_} eq "retries => 3\0" } keys %{ $module->rodata };
    like $label, qr/^__str_[0-9a-f]{32}$/, 'data text reuses a content-derived rodata label';
    answers( $src, 12, 'pod_data returns an ordinary string value', targets => [@native_targets] );
    my $why_src = <<'BROCKEN';
use brocken::pod6;
=for method greet
Greets one caller.

sub greet() :returns(i64) { return 1; }
exit length(WHY(&greet));
BROCKEN
    answers( $why_src, length('Greets one caller.'), 'WHY(&name) folds attached documentation', targets => [@native_targets] );
    my $plain_why = <<'BROCKEN';
use brocken::pod6;
=for method greet
Greets one caller.

sub greet() :returns(i64) { return 1; }
exit length(WHY('greet'));
BROCKEN
    answers( $plain_why, length('Greets one caller.'), "WHY('name') accepts a string literal", targets => [@native_targets] );
};
subtest 'WHY call forms parse narrowly under the Pod6 gate' => sub {
    for my $spelling ( '&greet', 'greet', "'greet'" ) {
        my $src  = "use brocken::pod6;\n=for method greet\nDocs.\n\nsub greet() :returns(i64) { return 1; }\nexit WHY($spelling);";
        my $prog = Brocken->new->parse($src);
        my $exit = $prog->statements->[-1];
        isa_ok( $exit->code, ['Brocken::Katsuro::AST::Expr::Call'], "WHY($spelling) parses as a call" );
        is $exit->code->func_name,        'WHY',   'callee name is WHY';
        is $exit->code->args->[0]->value, 'greet', 'argument is a string literal symbol';
    }
};
subtest 'unused Pod blocks emit no extra code or rodata' => sub {
    my $plain    = 'exit 5;';
    my $with_pod = <<'BROCKEN';
use brocken::pod6;
=begin data :name<unused>
SENTINEL
=end data
exit 5;
BROCKEN
    my $plain_module = Brocken->new->compile($plain);
    my $pod_module   = Brocken->new->compile($with_pod);
    is $pod_module->rodata,    $plain_module->rodata,    'unused data block adds no rodata';
    is $pod_module->as_string, $plain_module->as_string, 'unused data block leaves the module unchanged';
    ok !grep { $_ eq "SENTINEL\0" } values %{ $pod_module->rodata }, 'data sentinel is not interned';
};
subtest 'Pod reads reject missing or non-literal targets' => sub {
    my $missing_data = <<'BROCKEN';
use brocken::pod6;
=begin data :name<defaults>
value
=end data
exit length(pod_data('missing'));
BROCKEN
    my $err = dies { Brocken->new->compile($missing_data) };
    like $err, qr/No Pod6 data block named 'missing'/, 'unknown data name is a compile-time error';
    my $missing_doc = <<'BROCKEN';
use brocken::pod6;
=for method greet
Greets one caller.

sub greet() :returns(i64) { return 1; }
exit length(WHY(&missing));
BROCKEN
    $err = dies { Brocken->new->compile($missing_doc) };
    like $err, qr/No Pod6 documented symbol named 'missing'/, 'unknown documented symbol is a compile-time error';
    my $dynamic = <<'BROCKEN';
use brocken::pod6;
=begin data :name<defaults>
value
=end data
my $name = 'defaults';
exit length(pod_data($name));
BROCKEN
    $err = dies { Brocken->new->compile($dynamic) };
    like $err, qr/pod_data\(\) expects a string literal argument/, 'dynamic data names are rejected';
    $err = dies { Brocken->new->compile("exit length(pod_data('x'));") };
    like $err, qr/Undefined function 'pod_data'/, 'non-Pod6 source keeps the ordinary undefined-call diagnostic';
};
done_testing;
