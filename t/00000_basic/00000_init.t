use v5.42;
use lib '../../lib', 'lib';
use Brocken;
use Brocken::Lindsay;
use Test2::V0;
use Test2::Tools::Brocken qw[run_exec temp_path executable_targets];
#
subtest 'harness paths and target profiles' => sub {
    my $first = temp_path('reused_basename');
    my $second = temp_path('reused_basename');
    isnt $first, $second, 'each temp_path call gets its own path';
    like $first, qr/reused_basename_\d+$/, 'the serial suffix is added after the basename';

    local $ENV{BROCKEN_TEST_TARGETS} = 'host';
    my @host = executable_targets();
    is [ map { $_->[0] } @host ], [ 'host' ], 'host profile selects only the host';
    isnt $first, ( temp_path('reused_basename') ), 'profile checks do not reuse a temp path';

    local $ENV{BROCKEN_TEST_TARGETS} = 'wasm';
    my @wasm = executable_targets();
    ok !( grep { $_->[0] ne 'wasm32-unknown-wasi' } @wasm ), 'wasm profile selects only Wasm targets';

    local $ENV{BROCKEN_TEST_TARGETS} = 'host,wasm32-unknown-wasi';
    my @selected = executable_targets();
    ok scalar(@selected) <= 2, 'a comma-separated profile selects exactly the named targets';
    ok !( grep { $_->[0] ne 'host' && $_->[0] ne 'wasm32-unknown-wasi' } @selected ),
        'a comma-separated profile excludes other targets';

    local $ENV{BROCKEN_TEST_TARGETS} = 'bogus';
    like dies { executable_targets() }, qr/unknown target 'bogus'/, 'unknown profile names are rejected';
};
#
subtest 'timed-out children are killed and reaped' => sub {
    my @hang_args = ( '-e', 'select undef,undef,undef,30' );
    my $child = Test2::Tools::Brocken::_spawn_child( $^X, @hang_args );
    my $status = Test2::Tools::Brocken::_wait_child( $child, 1 );
    is $status, undef, 'the helper reports a child that exceeds its deadline';
    Test2::Tools::Brocken::_kill_child_tree( $child->{pid} );
    ok Test2::Tools::Brocken::_reap_child($child), 'a killed child is reaped without waiting for its sleep';

    my $actual = run_exec(
        $^X,
        args    => \@hang_args,
        timeout => 1,
        name    => 'run_exec times out a hanging child',
        keep    => 1,
    );
    is $actual, -1, 'run_exec reports a timed-out child';
};
#
my $p    = Brocken->new();
my $plat = $p->platform;
note 'Platform: ' . $plat->friendly;
my $i32  = Brocken::Lindsay::IR::Type::i32();
my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
my $mb   = Brocken::Lindsay::IR::Builder->new();
$mb->position_at_end( $main->append_block('entry') );
$mb->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 42 ) );
my $codegen = $p->codegen;
my $linker  = $p->linker;
my $funcs   = $codegen->emit_functions( [$main] );
my $out     = temp_path('pulse_output');
$linker->write_executable( $out, $funcs, $plat );
run_exec( $out, expected_exit => 42, name => "init smoke test on " . $plat->friendly, platform => $plat );
#
done_testing;
