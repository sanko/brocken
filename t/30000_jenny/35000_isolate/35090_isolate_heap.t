use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Test2::Tools::Brocken qw[answers run_exec];
use Brocken;
use Brocken::Lindsay;
use Brocken::Jenny::IsolateHeap;
use Brocken::ICB qw[SIZE];
use Brocken::Katsuro::Platform;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# The anonymous bit differs per OS, and a wrong value is not a soft failure: on macOS/BSDs 0x10 is MAP_FIXED, so the
# mapping lands at address zero and the seeder writes through MAP_FAILED. Pin the exact word each target needs.
subtest 'mmap flags use the platform anonymous mapping bit' => sub {
    my %expected = (
        'x86_64-pc-linux-gnu'        => 0x22,
        'x86_64-pc-haiku-elf'        => 0x0A,
        'x86_64-pc-solaris-elf'      => 0x102,
        'x86_64-apple-darwin-macho'  => 0x1002,
        'x86_64-pc-freebsd-elf'      => 0x1002,
        'x86_64-pc-netbsd-elf'       => 0x1002,
        'x86_64-pc-openbsd-elf'      => 0x1002,
        'x86_64-pc-dragonflybsd-elf' => 0x1002,
        'x86_64-pc-midnightbsd-elf'  => 0x1002,
    );
    for my $triple ( sort keys %expected ) {
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        is( Brocken::Jenny::IsolateHeap::_mmap_flags($platform), $expected{$triple}, "$triple uses the right anonymous bit" );
    }
};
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
        my $i1        = $mb->build_isolate_create( $worker, [], '%i1' );
        my $i2        = $mb->build_isolate_create( $worker, [], '%i2' );
        my $p1        = $mb->build_isolate_join( $i1, '%p1' );
        my $p2        = $mb->build_isolate_join( $i2, '%p2' );
        my $different = $mb->build_icmp( 'ne', $p1, $p2, '%different' );
        $mb->build_ret($different);
        my $funcs = $brocken->codegen->emit_functions( [ $main, $worker ] );
        my $file  = $brocken->tmpdir . '/isolate_distinct_heap' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_exec( $file, expected_exit => 1, name => 'two isolates have distinct heaps', platform => $host );
    };

    # The seeder used to emit three-operand adds; native encoders silently dropped the immediate and seeded the arena
    # with the ICB base, so the first allocation overwrote SHARED_HEAP. Pin the legal shape as well as the runtime result.
    subtest 'isolate heap seeder emits only two-operand adds' => sub {
        my $mb  = Brocken::Jenny::MIR::MachineBasicBlock->new( name => 'iso_create' );
        my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%icb', type => $ptr );
        Brocken::Jenny::IsolateHeap::emit_create( $mb, $host, $icb, 'iso' );
        my @adds = grep { $_->opcode eq 'add' } $mb->instructions->@*;
        is( scalar @adds, 4, 'four isolate pointer additions' );
        ok( !grep( { $_->operands->@* != 2 || $_->operands->[1]->kind ne 'imm' } @adds ), 'every isolate add is dst,imm' );
    };
    subtest 'isolate string allocations do not corrupt SHARED_HEAP' => sub {
        answers(
            <<'BROCKEN',
use feature 'brocken_native_types';

sub str_worker(i64 $value) :returns(i64) {
    for (0..3) { say "Hi $_"; }
    return $value;
}

my i64 $h = Brocken::isolate_create(str_worker, 6);
my i64 $r = Brocken::isolate_join($h);
exit($r == 6 ? 0 : 1);
BROCKEN
            0, 'worker string allocations do not crash the isolate', targets => [ [ 'host', undef ] ]
        );
    };
}
done_testing;
