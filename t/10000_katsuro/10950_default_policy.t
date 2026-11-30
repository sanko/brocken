use v5.42;
use blib;
use Test::More;
use Brocken;
subtest 'set_default_policy sets class defaults' => sub {
    Brocken->set_default_policy( fuel => 999, mem_limit => 5000, capabilities => 0x0F );
    my $c   = Brocken->new();
    my $mod = $c->compile(<<'BROCKEN');
exit 0;
BROCKEN
    ok( $mod, 'compiled with custom policy' );
    Brocken->set_default_policy( fuel => 1000000, mem_limit => 0, capabilities => ~0 );
};
subtest 'set_default_policy globals match' => sub {
    Brocken->set_default_policy( fuel => 42, mem_limit => 1234, capabilities => 0xFF );
    is( $Brocken::default_fuel,         42,   'global fuel updated' );
    is( $Brocken::default_mem_limit,    1234, 'global mem_limit updated' );
    is( $Brocken::default_capabilities, 0xFF, 'global capabilities updated' );
    Brocken->set_default_policy( fuel => 1000000, mem_limit => 0, capabilities => ~0 );
};
subtest 'legacy shared capability expands to the fine-grained gates' => sub {
    Brocken->set_default_policy( fuel => 1000000, mem_limit => 0, capabilities => $Brocken::CAP_SHARED_THREADS );
    is( $Brocken::default_capabilities, $Brocken::CAP_SHARED_CAPABILITIES, 'the class default expands bit 32 to all shared bits' );
    my $c   = Brocken->new();
    my $mod = $c->compile(<<'BROCKEN');
exit 0;
BROCKEN
    my $text = $mod->as_string();
    like( $text, qr/store\s+i64\s+224/, 'the expanded mask reaches the entry IR' );
    Brocken->set_default_policy( fuel => 1000000, mem_limit => 0, capabilities => ~0 );
};
subtest 'per-instance fine-grained capability grant is preserved' => sub {
    my $c   = Brocken->new( capabilities => $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_THREAD_CREATE );
    my $mod = $c->compile(<<'BROCKEN');
exit 0;
BROCKEN
    my $text = $mod->as_string();
    like( $text, qr/store\s+i64\s+96/, 'an explicit thread-only grant is not widened' );
};
subtest 'per-instance override' => sub {
    Brocken->set_default_policy( fuel => 500 );
    my $c   = Brocken->new( fuel => 999 );
    my $mod = $c->compile(<<'BROCKEN');
exit 0;
BROCKEN
    ok( $mod, 'compiled with per-instance fuel override' );
    Brocken->set_default_policy( fuel => 1000000 );
};
subtest 'policy flows to IR constants' => sub {
    Brocken->set_default_policy( fuel => 777, mem_limit => 8888, capabilities => 0x55 );
    my $c   = Brocken->new();
    my $mod = $c->compile(<<'BROCKEN');
exit 0;
BROCKEN
    my $text = $mod->as_string();
    like( $text, qr/store\s+i64\s+777/,            'fuel constant in IR' );
    like( $text, qr/set_memory_limit\([^\n]*8888/, 'mem_limit constant reaches the shared-state setter in IR' );
    like( $text, qr/store\s+i64\s+21/,             'capabilities constant in IR (0x55 loses the shared-domain gate)' );
    Brocken->set_default_policy( fuel => 1000000, mem_limit => 0, capabilities => ~0 );
};
done_testing;
