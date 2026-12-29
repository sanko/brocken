use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Lexer;
use Brocken::Katsuro::PodTable ();
use Digest::MD5                qw[md5_hex];
use File::Basename             qw[dirname];
use File::Spec;
use File::Temp            qw[tempfile];
use Test2::Tools::Brocken qw[answers executable_targets];
my @targets = executable_targets();
my $lib     = File::Spec->catdir( dirname(__FILE__), '..', '..', 'lib' );

sub table_source {
    return <<'BROCKEN';
use brocken::pod6;

=for method greet :kind<Method>
Greets one caller.

sub greet() :returns(i64) { return 1; }

=begin data :name<defaults>
retries => 3
=end data

my ptr $doc = $=pod;
my i64 $count = pod_blocks();
my $name = 'defaults';
my $sym = 'greet';
exit $count + length(pod_data($name)) + length(WHY($sym)) + length(pod_for($sym));
BROCKEN
}

sub field_source {
    return <<'BROCKEN';
use brocken::pod6;

=for method greet :kind<Method>
Greets one caller.

sub greet() :returns(i64) { return 1; }

=begin data :name<defaults>
retries => 3
=end data

my ptr $doc = $=pod;
exit pod_block_field(0, 7) + pod_block_field(1, 13) + length(pod_block_text(1));
BROCKEN
}
subtest '$=pod is gated by Pod6' => sub {
    my $plain     = Brocken::Katsuro::Lexer->new( source => 'exit $=pod;' )->lex();
    my @plain_pod = grep { $_->{value} eq '$=pod' } @$plain;
    is scalar @plain_pod, 0, 'default lexer keeps $=pod as ordinary punctuation';
    my $pod        = Brocken::Katsuro::Lexer->new( source => 'exit $=pod;', pod6 => 1 )->lex();
    my @pod_tokens = grep { $_->{value} eq '$=pod' } @$pod;
    is scalar @pod_tokens,   1,         'Pod6 lexer emits one $=pod table token';
    is $pod_tokens[0]{type}, 'SPECIAL', 'table handle is a special token';
    my $program = Brocken->new->parse("use brocken::pod6;\nmy ptr \$doc = \$=pod;\nexit 0;");
    my $decl    = $program->statements->[0];
    isa_ok( $decl->init, ['Brocken::Katsuro::AST::Expr::PodTable'], 'parser builds a PodTable node' );
    my $err = dies { Brocken->new->compile('exit $=pod;') };
    like $err, qr/special variable '\$=' is reserved/, 'non-Pod6 source keeps the reserved special diagnostic';
    my $empty_why = dies { Brocken->new->parse("use brocken::pod6;\nexit WHY();") };
    like $empty_why, qr/WHY\(\) expects &name, name, or 'name'/, 'empty WHY() keeps the original diagnostic';
};
subtest 'table bytes are canonical and source ordered' => sub {
    my $program = Brocken->new->parse( table_source() );
    my $bytes   = Brocken::Katsuro::PodTable::build_bytes( $program->pod );
    my @header  = unpack( 'q<8', $bytes );
    is $header[0], Brocken::Katsuro::PodTable::MAGIC(),   'magic word is POD6';
    is $header[1], Brocken::Katsuro::PodTable::VERSION(), 'version word is pinned';
    is $header[2], 2,                                     'two blocks are recorded in source order';
    ok $header[3] >= $header[6], 'string pool follows the child table';
    ok $header[7] == $header[3], 'empty string is the first pool entry';
    is substr( $bytes, $header[3], 1 ), "\0", 'pool starts with a NUL byte';
    like $bytes, qr/Greets one caller\.\x00/, 'attached documentation is inlined in the pool';
    like $bytes, qr/retries => 3\x00/,        'data body is inlined in the pool';
    like $bytes, qr/defaults\x00/,            'config value is inlined in the pool';
    my $again = Brocken::Katsuro::PodTable::build_bytes( Brocken->new->parse( table_source() )->pod );
    is $again, $bytes, 'equivalent documents serialize identically';
};
subtest 'table bytes do not depend on Perl hash order' => sub {
    my $snippet = <<'PERL';
use v5.42;
use blib;
use Brocken;
use Digest::MD5 qw[md5_hex];
my $src = do { local $/; open my $fh, '<', $ARGV[0] or die $!; <$fh> };
my $module = Brocken->new->compile($src);
my ($table) = grep { /^__pod6_/ } keys %{ $module->rodata };
die qq[no table\n] unless defined $table;
say md5_hex( $module->rodata->{$table} );
PERL
    my ( $src_fh, $src_path ) = tempfile();
    print {$src_fh} table_source();
    close $src_fh;
    my @digests;
    for my $seed ( 1, 7, 4242 ) {
        local $ENV{PERL_HASH_SEED} = $seed;
        open my $out, '-|', $^X, '-I', $lib, '-e', $snippet, $src_path or die "Cannot spawn compiler: $!\n";
        my $digest = <$out>;
        close $out;
        is $? >> 8, 0, "compile succeeded with PERL_HASH_SEED=$seed";
        chomp $digest if defined $digest;
        push @digests, $digest;
    }
    unlink $src_path;
    is scalar @digests, 3, 'three table digests were collected';
    ok $digests[0] eq $digests[1] && $digests[1] eq $digests[2], 'all hash seeds produced identical table bytes';
};
subtest 'table is emitted only when a Pod6 runtime builtin is used' => sub {
    my $unused = <<'BROCKEN';
use brocken::pod6;
=begin data :name<sentinel>
SENTINEL
=end data
exit 5;
BROCKEN
    my $module = Brocken->new->compile($unused);
    ok !grep {/^__pod6_/} keys %{ $module->rodata }, 'unused Pod blocks emit no table';
    my $used   = Brocken->new->compile( table_source() );
    my @labels = grep {/^__pod6_/} keys %{ $used->rodata };
    is scalar @labels, 1, 'one table label is emitted for the runtime reader';
    like $labels[0], qr/^__pod6_[0-9a-f]{32}$/, 'table label is content-derived';
    ok length( $used->rodata->{ $labels[0] } ) > 0, 'table bytes are present in rodata';
};
subtest 'runtime table builtins execute on every target' => sub {
    answers( table_source(), 50, 'dynamic Pod6 lookups read the runtime table', targets => \@targets );
    answers( field_source(), 31, 'block fields and text come from the table',   targets => \@targets );
    my $missing = <<'BROCKEN';
use brocken::pod6;
=begin data :name<defaults>
value
=end data
my ptr $doc = $=pod;
my $name = 'missing';
exit length(pod_data($name));
BROCKEN
    answers( $missing, 0, 'missing dynamic names yield an empty string', targets => \@targets );
};
done_testing;
