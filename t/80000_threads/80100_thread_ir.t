use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::ThreadHeap;
use Brocken::Jenny::Lowerer::Wasm;
use Brocken::Jenny::Lowerer::X86_64;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
my $i64           = Brocken::Lindsay::IR::Type::i64();
my $ptr           = Brocken::Lindsay::IR::Type::ptr();
my $THREAD_SOURCE = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v + 1; }
my thread $joined = Brocken::thread_create(worker, 41);
my i64 $alive = Brocken::thread_is_alive($joined);
Brocken::thread_yield();
Brocken::thread_sleep(1);
my i64 $result = Brocken::thread_join($joined);
my i64 $id = Brocken::thread_id();
my thread $detached = Brocken::thread_create(worker, 7);
Brocken::thread_detach($detached);
my thread $checked = Brocken::thread_create(worker, 11);
my ($boxed_value, $boxed_exception) = Brocken::thread_join_result($checked);
exit(defined($boxed_exception) ? 1 : ($result == 42 && $id != 0 && ($alive == 0 || $alive == 1) ? 0 : 1));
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
subtest 'IR builders produce the eight distinct thread instruction classes' => sub {
    my $b      = Brocken::Lindsay::IR::Builder->new();
    my $main   = Brocken::Lindsay::IR::Function->new( name => 'main',   return_type => $i64 );
    my $callee = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $zero           = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $zero_i64       = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
    my $create         = $b->build_thread_create( $callee, [$zero], '%t', 3, 7 );
    my $join           = $b->build_thread_join( $create, '%rv', 4, 2 );
    my $value_slot     = $b->build_alloca( $ptr, '%join.value.addr' );
    my $exception_slot = $b->build_alloca( $ptr, '%join.exception.addr' );
    my $checked        = $b->build_thread_join_result( $create, $value_slot, $exception_slot, 4, 3 );
    my $detach         = $b->build_thread_detach( $create, 5, 1 );
    my $id             = $b->build_thread_id( '%id', 6, 9 );
    my $yield          = $b->build_thread_yield( 7, 4 );
    my $sleep          = $b->build_thread_sleep( $zero_i64, $zero_i64, $zero_i64, 8, 6 );
    my $alive          = $b->build_thread_is_alive( $create, '%alive', 9, 5 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    ok( $create->isa('Brocken::Lindsay::IR::Instruction::ThreadCreate'),      'thread_create has its own IR class' );
    ok( $join->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin'),          'thread_join has its own IR class' );
    ok( $checked->isa('Brocken::Lindsay::IR::Instruction::ThreadJoinResult'), 'checked join has its own IR class' );
    ok( $checked->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin'),       'checked join inherits the shared join shape' );
    ok( $detach->isa('Brocken::Lindsay::IR::Instruction::ThreadDetach'),      'thread_detach has its own IR class' );
    ok( $id->isa('Brocken::Lindsay::IR::Instruction::ThreadId'),              'thread_id has its own IR class' );
    ok( $yield->isa('Brocken::Lindsay::IR::Instruction::ThreadYield'),        'thread_yield has its own IR class' );
    ok( $sleep->isa('Brocken::Lindsay::IR::Instruction::ThreadSleep'),        'thread_sleep has its own IR class' );
    ok( $alive->isa('Brocken::Lindsay::IR::Instruction::ThreadIsAlive'),      'thread_is_alive has its own IR class' );
    ok( $create->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate'),     'create still shares the isolate IR shape' );
    ok( $join->isa('Brocken::Lindsay::IR::Instruction::IsolateJoin'),         'join still shares the isolate IR shape' );
    ok( !$yield->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate'),     'lifecycle ops do not borrow the isolate shape' );
    like( $create->render, qr/thread_create \@worker/, 'create renders with its callee' );
    like( $join->render,   qr/%rv = thread_join ptr /, 'join renders with a typed handle' );
    like(
        $checked->render,
        qr/^\s*thread_join_result ptr %t, %join\.value\.addr, %join\.exception\.addr$/,
        'checked join renders its handle and both result slots'
    );
    like( $detach->render, qr/thread_detach ptr /,                    'detach renders with a typed handle' );
    like( $id->render,     qr/%id = thread_id/,                       'id renders as a value-producing op' );
    like( $yield->render,  qr/^\s*thread_yield$/,                     'yield renders as a void op' );
    like( $sleep->render,  qr/^\s*thread_sleep i64 0, i64 0, i64 0$/, 'sleep renders with canonical duration operands' );
    like( $alive->render,  qr/^\s*%alive = thread_is_alive ptr /,     'is_alive renders with a typed handle' );
};
subtest 'Wasm IR lowering rejects all eight thread ops before the isolate stubs' => sub {
    my @cases = (
        [   'thread_create',
            sub { my ( $b, $f ) = @_; $b->build_thread_create( $f, [], '%t', 3, 7 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 3, col 7, %t/
        ],
        [   'thread_join',
            sub {
                my ( $b, $f ) = @_;
                $b->build_thread_join( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), '%rv', 4, 2 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 4, col 2, %rv/
        ],
        [   'thread_join_result',
            sub {
                my ( $b, $f ) = @_;
                my $value     = $b->build_alloca( $ptr, '%join.value.addr' );
                my $exception = $b->build_alloca( $ptr, '%join.exception.addr' );
                $b->build_thread_join_result( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), $value, $exception, 4, 3 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 4, col 3/
        ],
        [   'thread_detach',
            sub {
                my ( $b, $f ) = @_;
                $b->build_thread_detach( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), 5, 1 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 5, col 1/
        ],
        [   'thread_id',
            sub { my ( $b, $f ) = @_; $b->build_thread_id( '%id', 6, 9 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 6, col 9, %id/
        ],
        [   'thread_yield',
            sub { my ( $b, $f ) = @_; $b->build_thread_yield( 7, 4 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 7, col 4/
        ],
        [   'thread_sleep',
            sub {
                my ( $b, $f ) = @_;
                my $z = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
                $b->build_thread_sleep( $z, $z, $z, 8, 6 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 8, col 6/
        ],
        [   'thread_is_alive',
            sub {
                my ( $b, $f ) = @_;
                $b->build_thread_is_alive( Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ), '%alive', 9, 5 );
            },
            qr/^Shared-memory threads are not supported on Wasm targets at line 9, col 5, %alive/
        ]
    );
    for my $case (@cases) {
        my ( $label, $build, $pattern ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $pattern, "Wasm IR lowering rejects $label with the exact diagnostic prefix and location" );
    }

    # The rejection is deliberately narrower than the shared IR shape: plain isolates keep their old stubs.
    my $err = wasm_lower_error(
        sub {
            my ( $b, $f ) = @_;
            my $iso = $b->build_isolate_create( $f, [], '%iso', 8, 1 );
            $b->build_isolate_join( $iso, '%rv', 8, 2 );
        }
    );
    is( $err, '', 'ordinary isolate ops still lower on Wasm' );
};
subtest 'native source emits the eight thread IR shapes' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $module   = Brocken->new( platform => $platform )->compile($THREAD_SOURCE);
    my $text     = $module->as_string;
    like( $text, qr/thread_create \@__thread_0\(ptr /,                      'create names the synthesized static wrapper' );
    like( $text, qr/= thread_join ptr /,                                    'join lowers to thread_join' );
    like( $text, qr/^\s*thread_join_result ptr /m,                          'checked join lowers to thread_join_result with result slots' );
    like( $text, qr/thread_detach ptr /,                                    'detach lowers to thread_detach' );
    like( $text, qr/= thread_id\b/,                                         'id lowers to thread_id' );
    like( $text, qr/^\s*thread_yield$/m,                                    'yield lowers to thread_yield' );
    like( $text, qr/thread_sleep i64 /,                                     'sleep lowers to a canonical three-operand thread_sleep' );
    like( $text, qr/= thread_is_alive ptr /,                                'is_alive lowers to thread_is_alive' );
    like( $text, qr/define i64 \@__thread_0\(ptr \%__record, i64 \%arg0\)/, 'wrapper takes a hidden process-owned record' );
    like( $text, qr/call ptr \@Brocken::Runtime::thread_shared_state_init/, 'create publishes the process state block' );
    like( $text, qr/call void \@Brocken::Runtime::thread_record_release\(ptr \%\w+, i64 0\)/, 'worker releases its record with op 0' );
    like( $text, qr/call ptr \@Brocken::Runtime::make_box_i64/, 'checked join boxes the raw result on the joining ICB' );
    my ($worker_call) = $text =~ /(thread_worker_call:.*?thread_worker_finish:)/s;
    unlike( $worker_call // '', qr/make_box_i64/, 'the worker post-call path does not allocate a result box' );
    like( $text, qr/call ptr \@Brocken::Runtime::coerce_thrown_box/, 'worker landing captures an explicit exception box' );
    like( $text, qr/call void \@Brocken::Runtime::set_thrown_value\(ptr \%\w+, i64 0\)/,
        'worker transfers the thrown box reference into the record' );
    my ($wrapper_text) = $text =~ /(define i64 \@__thread_0\(.*?\n\})/s;
    like( $wrapper_text // '', qr/%__thread_handler\.\d+ = alloca i64, i64 3/, 'worker keeps its catch-capable handler node on the stack' );
    unlike(
        $wrapper_text // '',
        qr/\@Brocken::Runtime::rt_(?:push|pop)_handler/,
        'worker does not allocate handler nodes from the process-shared heap'
    );
    unlike( $text, qr/isolate_create \@__isolate/, 'shared threads do not reuse an isolate wrapper' );
    my ($entry_text) = $text =~ /(define i64 \@_BROCKEN_ENTRY\(.*?\n\})/s;
    unlike(
        $entry_text // '',
        qr/call .*\@Brocken::Runtime::rt_(?:native_)?throw/,
        'checked join does not resume the worker unwind on the joining ICB'
    );
    unlike( $entry_text // '', qr/call .*\@(?:_Unwind_|RtlUnwindEx)/, 'checked join emits no native unwind call in the parent' );
};
subtest 'thread_sleep clamps and splits its duration before backend lowering' => sub {
    my $text = Brocken->new->compile(<<'BROCKEN')->as_string;
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
Brocken::thread_sleep(-1);
exit 0;
BROCKEN
    like( $text, qr/icmp slt i64 %\d+, 0/,                      'a negative duration is detected with a signed compare' );
    like( $text, qr/select i1 %\d+, i64 0, i64 %\d+/,           'the compare selects zero instead of the negative value' );
    like( $text, qr/div i64 %\d+, 1000/,                        'the clamped milliseconds are split into seconds' );
    like( $text, qr/rem i64 %\d+, 1000/,                        'the clamped milliseconds are split into a remainder' );
    like( $text, qr/mul i64 %\d+, 1000000/,                     'the remainder becomes POSIX nanoseconds' );
    like( $text, qr/thread_sleep i64 %\d+, i64 %\d+, i64 %\d+/, 'the backend sees the canonical three operands' );
};
subtest 'shared records use process storage and converge on thread_record_release' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $module   = Brocken->new( platform => $platform )->compile($THREAD_SOURCE);
    my $lowerer  = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform );
    my @mfs      = map { $lowerer->lower($_) } grep { $_->name eq '_BROCKEN_ENTRY' || $_->name =~ /^__thread_\d+$/ } $module->functions->@*;
    my @comments = map { mir_comments($_) } @mfs;
    ok( grep( {/thread stack: malloc/} @comments ),                           'worker stack is process-owned malloc storage' );
    ok( grep( {/thread FCB: malloc/} @comments ),                             'worker FCB is process-owned malloc storage' );
    ok( grep( {/view SHARED_HEAP/} @comments ),                               'the ICB view points SHARED_HEAP at the shared state block' );
    ok( grep( {/record: malloc/} @comments ),                                 'the handle record is malloc storage, not a parent-frame alloca' );
    ok( !grep( {/^.* isolate stack$/} @comments ),                            'no parent-frame isolate stack allocation remains' );
    ok( !grep( {/^.* isolate FCB$/} @comments ),                              'no parent-frame isolate FCB allocation remains' );
    ok( !grep( {/isolate region/} @comments ),                                'no IsolateHeap::emit_reclaim path runs for a shared record' );
    ok( grep( {/release: op=2/} @comments ),                                  'join releases the record with op 2' );
    ok( grep( {/release: op=4/} @comments ),                                  'checked join releases the record with op 4' );
    ok( grep( {/release: op=1/} @comments ),                                  'detach releases the record with op 1' );
    ok( grep( {/join: load raw result/} @comments ),                          'checked join loads the raw result word at +56' );
    ok( grep( {/join: load exception box/} @comments ),                       'checked join loads the exception box at +64' );
    ok( grep( {/call \@Brocken::Runtime::thread_record_release/} @comments ), 'worker calls the shared release helper too' );
    ok( grep( {/sleep: nanosleep/} @comments ),                               'sleep lowers to a client-owned nanosleep call' );
    ok( grep( {/yield: nanosleep\(0\)/} @comments ),                          'yield lowers to a zero-duration nanosleep call' );
    ok( grep( {/alive: load release state/} @comments ),                      'is_alive reads the record release state at +48' );
    ok( grep( {/alive result zero/} @comments ),                              'x86 liveness zero-seeds the destination before setb' );
    my @calls = map {
        my $ops = $_->operands;
        $ops->@* && $ops->[0]->kind eq 'func' ? $ops->[0]->value : ();
    } map { $_->instructions->@* } map { $_->blocks->@* } @mfs;
    ok( !grep( { $_ eq 'munmap' || $_ eq 'VirtualFree' } @calls ), 'shared records are never unmapped like isolate arenas' );
};
subtest 'every native backend lowers the lifecycle ops to direct calls' => sub {
    my @backends = (
        [ 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64',  'nanosleep' ],
        [ 'x86_64-pc-windows-msvc',    'Brocken::Jenny::Lowerer::X86_64',  'Sleep' ],
        [ 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64',   'nanosleep' ],
        [ 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64', 'nanosleep' ]
    );
    for my $spec (@backends) {
        my ( $triple, $class, $call ) = @$spec;
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $module   = Brocken->new( platform => $platform )->compile($THREAD_SOURCE);
        my $lowerer  = $class->new( platform => $platform );
        my @comments = map { mir_comments($_) }
            map { $lowerer->lower($_) } grep { $_->name eq '_BROCKEN_ENTRY' || $_->name =~ /^__thread_\d+$/ } $module->functions->@*;
        ok( grep( {/\Q$call\E/} @comments ),                 "$triple lowers sleep/yield to $call" );
        ok( grep( {/alive: load release state/} @comments ), "$triple lowers is_alive to a record-state load" );
        ok( grep( {/alive result/} @comments ),              "$triple materializes the liveness result" );
        ok( grep( {/join: load raw result/} @comments ),     "$triple lowers checked join to a raw result transfer" );
        ok( grep( {/join: load exception box/} @comments ),  "$triple lowers checked join to an exception-box transfer" );
        ok( grep( {/release: op=4/} @comments ),             "$triple frees the record without a second exception decref" );
    }
};
subtest 'checked join record slots are explicit' => sub {
    is( Brocken::Jenny::ThreadHeap::RECORD_SIZE(),           80, 'the record has room for the boxed pair' );
    is( Brocken::Jenny::ThreadHeap::RESULT_OFFSET(),         56, 'the raw result word lives at +56' );
    is( Brocken::Jenny::ThreadHeap::EXCEPTION_OFFSET(),      64, 'the exception box lives at +64' );
    is( Brocken::Jenny::ThreadHeap::RELEASE_JOIN_CONSUMED(), 4,  'checked join uses the consumed release op' );
};
subtest 'the shared-runtime ABI is not changed by this slice' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap/} @$exports ), 'thread helpers remain client-owned rather than exported' );
};
done_testing;
