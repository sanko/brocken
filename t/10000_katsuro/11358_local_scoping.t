use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'local parses as a dynamic-scope declaration' => sub {
    my $decl = Brocken->new->parse('local $x = 1;')->statements->[0];
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->storage, 'local', 'storage records the dynamic-scope declaration' );
    is( $decl->name,    'x',     'name is kept without the sigil' );
    ok( !defined $decl->state_slot, 'local does not allocate a persistent-state slot' );
};

subtest 'local changes the package slot for the whole dynamic extent' => sub {
    native_case(
        'our i64 $x = 1;'
            . ' sub peek() :returns(i64) { return $x; }'
            . ' sub with_local() :returns(i64) { local $x = 7; return peek(); }'
            . ' exit with_local() * 10 + peek();',
        71,
        'a callee observes the localized value and the caller sees the original again'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub f() :returns(i64) { { local $x = 5; } return $x; }'
            . ' exit f();',
        1,
        'a bare block restores the global on normal exit'
    );
    native_case(
        'our i64 $x = 1; sub peek() :returns(i64) { return $x; }'
            . ' sub f() :returns(i64) { local $x = 2; my $g = sub { return peek(); }; return $g(); }'
            . ' exit f() * 10 + $x;',
        21,
        'a closure reads the same package cell during the dynamic extent'
    );
};

subtest 'local restores in LIFO order and across loop control' => sub {
    native_case(
        'our i64 $x = 1;'
            . ' sub f() :returns(i64) {'
            . '     local $x = 2;'
            . '     { local $x = 3; }'
            . '     return $x;'
            . ' }'
            . ' exit f() * 10 + $x;',
        21,
        'the inner local restores to the outer local, then the function local restores to the global'
    );
    native_case(
        'our i64 $x = 0;'
            . ' our i64 $seen = 0;'
            . ' my i64 $i = 0;'
            . ' while ($i < 3) {'
            . '     $i = $i + 1;'
            . '     local $x = $i;'
            . '     $seen = $seen + $x;'
            . ' }'
            . ' exit $seen + $x;',
        6,
        'each loop back edge restores the global'
    );
    native_case(
        'our i64 $x = 0; while (true) { local $x = 9; last; } exit $x;',
        0,
        'last restores the global before leaving the loop'
    );
    native_case(
        'our Any $x = 0; our Any $sum = 0; my i64 $i = 0;'
            . ' while ($i < 3) { $i = $i + 1; local $x = $i; $sum = $sum + $x; }'
            . ' exit $sum * 10 + $x;',
        60,
        'boxed globals are restored on every loop back edge'
    );
};

subtest 'local restores on function exits and sibling branches' => sub {
    native_case(
        'our i64 $x = 1; sub f() :returns(i64) { local $x = 2; } exit f() * 10 + $x;',
        1,
        'a value-returning function restores on implicit fallthrough'
    );
    native_case(
        'our i64 $x = 1; sub f() :returns(void) { local $x = 2; } f(); exit $x;',
        1,
        'a void function restores on implicit fallthrough'
    );
    native_case(
        'our i64 $x = 1; sub peek() :returns(i64) { return $x; }'
            . ' sub f() :returns(i64) { if (true) { local $x = 2; return peek(); } return peek(); }'
            . ' exit f() * 10 + $x;',
        21,
        'a return from a nested branch does not leave a stale save for the sibling branch'
    );
};

subtest 'boxed globals keep their reference through localization' => sub {
    native_case(
        'our Any $x = 1;'
            . ' sub peek() :returns(i64) { return $x; }'
            . ' sub f() :returns(i64) { local $x = 9; return peek(); }'
            . ' exit f() * 10 + peek();',
        91,
        'the saved box owns a reference and is restored after the new box is released'
    );
};

subtest 'qualified package globals can be localized' => sub {
    native_case(
        'package P; our i64 $total = 3; package main;'
            . ' sub read() :returns(i64) { return $P::total; }'
            . ' sub f() :returns(i64) { local $P::total = 8; return read(); }'
            . ' exit f() * 10 + $P::total;',
        83,
        'a fully qualified local reaches the same package slot as our'
    );
};

subtest 'local restores around try/catch/finally' => sub {
    native_case(
        'our i64 $x = 1; try { local $x = 2; throw 3; } catch { } exit $x;',
        1,
        'a local in an unwound try body is restored before the catch body'
    );
    native_case(
        'our i64 $x = 1; sub boom() :returns(i64) { throw 9; return 0; }'
            . ' try { local $x = boom(); } catch { } exit $x;',
        1,
        'a throw from the initializer still restores the saved value'
    );
    native_case(
        'our i64 $x = 1; try { throw 1; } catch { local $x = 2; } exit $x;',
        1,
        'a local in a catch body is restored before the handler returns'
    );
    native_case(
        'our i64 $x = 1; try { throw 1; } catch { } finally { local $x = 2; } exit $x;',
        1,
        'a local in a finally body is restored before the try statement ends'
    );
    native_case(
        'our i64 $x = 1; our i64 $seen = 0;'
            . ' try { throw 1; } catch { } finally { local $x = 2; $seen = $x; }'
            . ' exit $seen * 10 + $x;',
        21,
        'the localized value is visible inside finally before it is restored'
    );
    native_case(
        'our i64 $x = 1; our i64 $seen = 0;'
            . ' sub f() :returns(i64) { try { local $x = 2; return 3; } finally { $seen = $x; } }'
            . ' exit f() * 10 + $seen;',
        31,
        'return runs the local restore before the finally body'
    );
};

subtest 'local restores when an exception unwinds out of the declaring frame' => sub {
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { throw 9; return 0; }'
            . ' sub with_local() :returns(i64) { local $x = 2; return boom(); }'
            . ' try { with_local(); } catch { } exit $x;',
        1,
        'a caller local is restored before an outer catch'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { throw 9; return 0; }'
            . ' sub with_local() :returns(i64) { local $x = 2; local $x = 3; return boom(); }'
            . ' try { with_local(); } catch { } exit $x;',
        1,
        'nested caller locals restore in LIFO order during unwinding'
    );
    native_case(
        'our Any $x = 1;'
            . ' sub boom() :returns(i64) { throw 9; return 0; }'
            . ' sub with_local() :returns(i64) { local $x = 2; return boom(); }'
            . ' try { with_local(); } catch { } exit $x;',
        1,
        'a boxed caller local is restored during unwinding'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { local $x = 2; throw 9; return 0; }'
            . ' try { boom(); } catch { } exit $x;',
        1,
        'a callee local restores before the caller catch runs'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { local $x = 2; die "boom"; return 0; }'
            . ' try { boom(); } catch { } exit $x;',
        1,
        'a callee local restores when die unwinds into the caller'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub f() :returns(i64) { local $x = 2; try { throw 9; } catch { } return $x; }'
            . ' exit f() * 10 + $x;',
        21,
        'a same-frame catch does not restore an outer local early'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub f() :returns(i64) { try { throw 9; } catch { } local $x = 2; return $x; }'
            . ' exit f() * 10 + $x;',
        21,
        'a throw before a local declaration skips its uninitialized save'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { local $x = 2; throw 9; return 0; }'
            . ' sub f() :returns(i64) { local $x = 3; try { boom(); } catch { } return $x; }'
            . ' exit f() * 10 + $x;',
        31,
        'a callee local restores to the caller local while a same-frame catch runs'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { throw 9; return 0; }'
            . ' sub f() :returns(i64) { local $x = 2; return boom(); }'
            . ' try { local $x = 3; f(); } catch { } exit $x;',
        1,
        'a local inside an unwound try is restored by the hidden landing'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub f() :returns(i64) { local $x = 2; throw 9; return $x; }'
            . ' exit f() * 10 + $x;',
        21,
        'a bare unhandled throw falls through without forcing an early restore'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub boom() :returns(i64) { throw 9; return 0; }'
            . ' sub f() :returns(i64) { local $x = 2; try { boom(); } finally { } return $x; }'
            . ' try { f(); } catch { } exit $x;',
        1,
        'an outer local is restored when an inner finally unwinds past the frame'
    );
    native_case(
        'our i64 $x = 1;'
            . ' sub inner() :returns(i64) { local $x = 2; throw 9; return 0; }'
            . ' sub middle() :returns(i64) { local $x = 3; return inner(); }'
            . ' try { middle(); } catch { } exit $x;',
        1,
        'nested callee locals restore LIFO across two frames'
    );
};

subtest 'invalid local declarations have explicit diagnostics' => sub {
    my @cases = (
        [ 'local @a;',                                         qr/'local' currently supports scalar variables only/, 'array localization is rejected' ],
        [ 'local $missing = 1;',                               qr/requires a declared 'our' package global/,        'an undeclared global is rejected' ],
        [ 'our i64 $x = 1; my i64 $x = 2; local $x = 3;',      qr/Cannot localize lexical variable/,               'a lexical cannot be localized' ],
        [ 'our i64 $x = 1; local $x = 2 if true;',             qr/postfix modifiers on 'local'/,                   'postfix localization is rejected' ],
        [ 'our i64 $x = 1; local f64 $x = 2;',                 qr/package global is 'i64'/,                        'a conflicting type is rejected' ],
        [ 'our i64 $x = 1; local $x ||= 2;',                   qr/compound initializer operators on 'local'/,      'compound initializers are rejected' ],
        [ 'our i64 $x = 1; local $x //= 2;',                   qr/compound initializer operators on 'local'/,      'defined-or initializers are rejected' ],
        [ 'our i64 $x = 1; local $x :weak = 2;',               qr/not supported on 'local'/,                      'attributes are rejected' ],
        [ 'local $! = 1;',                                     qr/localizing special variable/,                    'punctuation specials are rejected' ],
        [ 'local $@ = 1;',                                     qr/localizing special variable/,                    'the error special is rejected' ],
        [ 'local $_ = 1;',                                     qr/localizing special variable/,                    'the default special is rejected' ],
        [ 'local $EVAL_ERROR = 1;',                            qr/localizing special variable/,                    'the named error special is rejected' ],
    );
    for my $case (@cases) {
        my ( $src, $want, $name ) = @$case;
        my $err = dies { Brocken->new->compile($src) };
        like( $err, $want, $name );
    }
};

done_testing;
