use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Test2::Tools::Brocken qw[run_exec];
use Brocken;
use Brocken::Lindsay;
use Brocken::ICB qw[SIZE];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
SKIP: {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
    skip 'Isolate heap test only on native hosts', 1 unless $host->is_native;

    # The illumos trampoline/TLS combination still segfaults; see 35030_multi_isolate.t.
    skip 'Isolate spawn segfaults on illumos', 1 if $host->is_solaris;
    my $i32 = Brocken::Lindsay::IR::Type::i32();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();

    # The worker's first parameter is the ICB the trampoline now hands over as arg0. The arena begins directly after the
    # ICB, so a store at [icb + SIZE] lands in memory owned by this isolate rather than the parent's alloca frame.
    subtest 'Isolate has a writable private arena' => sub {
        my $worker = Brocken::Lindsay::IR::Function->new(
            name        => 'worker_heap',
            return_type => $i64,
            params      => [ Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%icb' ) ]
        );
        my $wb = Brocken::Lindsay::IR::Builder->new();
        $wb->position_at_end( $worker->append_block('entry') );
        my $arena = $wb->build_add( $worker->params->[0], Brocken::Lindsay::IR::Constant->new( type => $i64, value => SIZE ), '%arena' );
        $wb->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 77 ), $arena );
        my $value = $wb->build_load( $i64, $arena, '%value' );
        $wb->build_ret($value);

        my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
        my $mb   = Brocken::Lindsay::IR::Builder->new();
        $mb->position_at_end( $main->append_block('entry') );
        my $iso = $mb->build_isolate_create( $worker, [], '%iso' );
        my $ret = $mb->build_isolate_join( $iso, '%ret' );
        $mb->build_ret($ret);

        my $funcs = $brocken->codegen->emit_functions( [ $main, $worker ] );
        my $file  = $brocken->tmpdir . '/isolate_heap' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_exec( $file, expected_exit => 77, name => 'isolate arena store/load exits 77', platform => $host );
    };

    subtest 'Each isolate gets a distinct heap' => sub {
        my $worker = Brocken::Lindsay::IR::Function->new(
            name        => 'worker_ptr',
            return_type => $i64,
            params      => [ Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%icb' ) ]
        );
        my $wb = Brocken::Lindsay::IR::Builder->new();
        $wb->position_at_end( $worker->append_block('entry') );
        $wb->build_ret( $worker->params->[0] );

        my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
        my $mb   = Brocken::Lindsay::IR::Builder->new();
        $mb->position_at_end( $main->append_block('entry') );
        my $i1 = $mb->build_isolate_create( $worker, [], '%i1' );
        my $i2 = $mb->build_isolate_create( $worker, [], '%i2' );
        my $p1 = $mb->build_isolate_join( $i1, '%p1' );
        my $p2 = $mb->build_isolate_join( $i2, '%p2' );
        my $different = $mb->build_icmp( 'ne', $p1, $p2, '%different' );
        $mb->build_ret($different);

        my $funcs = $brocken->codegen->emit_functions( [ $main, $worker ] );
        my $file  = $brocken->tmpdir . '/isolate_distinct_heap' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_exec( $file, expected_exit => 1, name => 'two isolates have distinct heaps', platform => $host );
    };
}
done_testing;
