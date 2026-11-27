use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Lowerer::Wasm;
use Brocken::Jenny::Lowerer::X86_64;

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

my $i64 = Brocken::Lindsay::IR::Type::i64();
my $ptr = Brocken::Lindsay::IR::Type::ptr();

my $THREAD_SOURCE = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v + 1; }
my thread $joined = Brocken::thread_create(worker, 41);
my i64 $result = Brocken::thread_join($joined);
my i64 $id = Brocken::thread_id();
my thread $detached = Brocken::thread_create(worker, 7);
Brocken::thread_detach($detached);
exit($result == 42 && $id != 0 ? 0 : 1);
BROCKEN

sub mir_comments ($mf) {
    return map { $_->comment // '' } map { $_->instructions->@* } $mf->blocks->@*;
}

sub wasm_lower_error ($build) {
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $build->( $b, $func );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    return eval { Brocken::Jenny::Lowerer::Wasm->new->lower($func); 1 } ? '' : $@;
}

subtest 'IR builders produce the four distinct thread instruction classes' => sub {
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    my $callee = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $zero = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );

    my $create = $b->build_thread_create( $callee, [$zero], '%t', 3, 7 );
    my $join   = $b->build_thread_join( $create, '%rv', 4, 2 );
    my $detach = $b->build_thread_detach( $create, 5, 1 );
    my $id     = $b->build_thread_id( '%id', 6, 9 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    ok( $create->isa('Brocken::Lindsay::IR::Instruction::ThreadCreate'), 'thread_create has its own IR class' );
    ok( $join->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin'),     'thread_join has its own IR class' );
    ok( $detach->isa('Brocken::Lindsay::IR::Instruction::ThreadDetach'), 'thread_detach has its own IR class' );
    ok( $id->isa('Brocken::Lindsay::IR::Instruction::ThreadId'),         'thread_id has its own IR class' );
    ok( $create->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate'), 'create still shares the isolate IR shape' );
    ok( $join->isa('Brocken::Lindsay::IR::Instruction::IsolateJoin'),     'join still shares the isolate IR shape' );
    like( $create->render, qr/thread_create \@worker/, 'create renders with its callee' );
    like( $join->render,   qr/%rv = thread_join ptr /,  'join renders with a typed handle' );
    like( $detach->render, qr/thread_detach ptr /,      'detach renders with a typed handle' );
    like( $id->render,     qr/%id = thread_id/,         'id renders as a value-producing op' );
};

subtest 'Wasm IR lowering rejects all four thread ops before the isolate stubs' => sub {
    my @cases = (
        [ 'thread_create',
            sub { my ( $b, $f ) = @_; $b->build_thread_create( $f, [], '%t', 3, 7 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 3, col 7, %t/ ],
        [ 'thread_join',
            sub {
                my ( $b, $f ) = @_;
                $b->build_thread_join( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), '%rv', 4, 2 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 4, col 2, %rv/ ],
        [ 'thread_detach',
            sub {
                my ( $b, $f ) = @_;
                $b->build_thread_detach( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), 5, 1 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 5, col 1/ ],
        [ 'thread_id',
            sub { my ( $b, $f ) = @_; $b->build_thread_id( '%id', 6, 9 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 6, col 9, %id/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $pattern ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $pattern, "Wasm IR lowering rejects $label with the exact diagnostic prefix and location" );
    }

    # The rejection is deliberately narrower than the shared IR shape: plain isolates keep their old stubs.
    my $err = wasm_lower_error( sub {
        my ( $b, $f ) = @_;
        my $iso = $b->build_isolate_create( $f, [], '%iso', 8, 1 );
        $b->build_isolate_join( $iso, '%rv', 8, 2 );
    } );
    is( $err, '', 'ordinary isolate ops still lower on Wasm' );
};

subtest 'native source emits the four thread IR shapes' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $module   = Brocken->new( platform => $platform )->compile($THREAD_SOURCE);
    my $text     = $module->as_string;

    like( $text, qr/thread_create \@__thread_0\(ptr /, 'create names the synthesized static wrapper' );
    like( $text, qr/= thread_join ptr /,               'join lowers to thread_join' );
    like( $text, qr/thread_detach ptr /,               'detach lowers to thread_detach' );
    like( $text, qr/= thread_id\b/,                    'id lowers to thread_id' );
    like( $text, qr/define i64 \@__thread_0\(ptr \%__record, i64 \%arg0\)/, 'wrapper takes a hidden process-owned record' );
    like( $text, qr/call ptr \@Brocken::Runtime::thread_shared_state_init/, 'create publishes the process state block' );
    like( $text, qr/call void \@Brocken::Runtime::thread_record_release\(ptr \%__record, i64 0\)/,
        'worker releases its record with op 0' );
    unlike( $text, qr/isolate_create \@__isolate/, 'shared threads do not reuse an isolate wrapper' );
};

subtest 'shared records use process storage and converge on thread_record_release' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $module   = Brocken->new( platform => $platform )->compile($THREAD_SOURCE);
    my $lowerer  = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform );
    my @mfs = map { $lowerer->lower($_) }
        grep { $_->name eq '_BROCKEN_ENTRY' || $_->name =~ /^__thread_\d+$/ } $module->functions->@*;
    my @comments = map { mir_comments($_) } @mfs;

    ok( grep( { /thread stack: malloc/ } @comments ), 'worker stack is process-owned malloc storage' );
    ok( grep( { /thread FCB: malloc/ } @comments ),   'worker FCB is process-owned malloc storage' );
    ok( grep( { /view SHARED_HEAP/ } @comments ),     'the ICB view points SHARED_HEAP at the shared state block' );
    ok( grep( { /record: malloc/ } @comments ),       'the handle record is malloc storage, not a parent-frame alloca' );
    ok( !grep( { /^.* isolate stack$/ } @comments ), 'no parent-frame isolate stack allocation remains' );
    ok( !grep( { /^.* isolate FCB$/ } @comments ),    'no parent-frame isolate FCB allocation remains' );
    ok( !grep( { /isolate region/ } @comments ),      'no IsolateHeap::emit_reclaim path runs for a shared record' );

    ok( grep( { /release: op=2/ } @comments ), 'join releases the record with op 2' );
    ok( grep( { /release: op=1/ } @comments ), 'detach releases the record with op 1' );
    ok( grep( { /call \@Brocken::Runtime::thread_record_release/ } @comments ), 'worker calls the shared release helper too' );

    my @calls = map {
        my $ops = $_->operands;
        $ops->@* && $ops->[0]->kind eq 'func' ? $ops->[0]->value : ();
    } map { $_->instructions->@* } map { $_->blocks->@* } @mfs;
    ok( !grep( { $_ eq 'munmap' || $_ eq 'VirtualFree' } @calls ), 'shared records are never unmapped like isolate arenas' );
};

subtest 'the shared-runtime ABI is not changed by this slice' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap/ } @$exports ), 'thread helpers remain client-owned rather than exported' );
};

done_testing;
