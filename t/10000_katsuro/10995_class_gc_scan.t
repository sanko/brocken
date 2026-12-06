use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[run_status];

sub find_function {
    my ( $mod, $name ) = @_;
    for my $f ( $mod->functions->@* ) {
        return $f if $f->name eq $name;
    }
    return undef;
}

# Pull the little-endian owned-field offset table a dispatch call hands to the generic walker, as a list of byte
# offsets. The table travels as rodata, so the label in the call text is looked up in the module's rodata map.
sub table_offsets {
    my ( $mod, $fn, $walker ) = @_;
    my ($label) = $fn->as_string =~ /\@Brocken::Runtime::\Q$walker\E\(.*?ptr (__str_\w+)/;
    return () unless defined $label;
    return unpack( 'Q<*', $mod->rodata->{$label} // '' );
}

# Compile a class program, link it natively, run it, and hand back its exit code.
sub run_brocken {
    my ($source) = @_;
    my $brocken  = Brocken->new();
    my $host     = $brocken->platform;
    return undef unless $host->is_native;
    my $module = eval { $brocken->compile($source) };
    die $@ if $@;
    my $funcs = $brocken->codegen->emit_functions( $module->functions );
    my $file  = $brocken->tmpdir . '/r_class_gc_' . $$ . '.' . int( rand(1_000_000) ) . $brocken->ext;
    $brocken->linker->write_executable( $file, $funcs, $host );
    run_status($file);
    my $code = $? >> 8;
    unlink $file;
    return $code;
}
subtest 'a class is walked through a shared offset table, not per-class hooks' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Node {
    field Any $next;
    field i64 $tag :param;
}
class Plain {
    field i64 $n :param;
}
my ptr $n = Node->new(tag => 1);
my ptr $p = Plain->new(n => 2);
exit $p->n;
BROCKEN
    ok( !$@, 'compiled class program' ) or diag $@;

    # The bespoke per-class bodies are gone; the collector walks any class through one generic runtime helper.
    for my $name (qw[Node::__scan Node::__restore Plain::__scan Plain::__restore]) {
        ok( !find_function( $mod, $name ), "no per-class $name" );
    }

    # The dispatch hands Node's owned-field offset table to the generic walker. `next` sits at offset 8 (the header
    # is 8 bytes); the i64 field is not an owned reference, so it contributes no entry.
    my $scan    = find_function( $mod, 'Brocken::Runtime::gc_scan_class' );
    my $restore = find_function( $mod, 'Brocken::Runtime::gc_restore_class' );
    like( $scan->as_string,    qr/\@Brocken::Runtime::gc_scan_instance/,    'scan calls the generic instance walker' );
    like( $restore->as_string, qr/\@Brocken::Runtime::gc_restore_instance/, 'restore calls the generic instance walker' );
    is( [ table_offsets( $mod, $scan,    'gc_scan_instance' ) ],    [8], 'Node scan table holds the owned field offset' );
    is( [ table_offsets( $mod, $restore, 'gc_restore_instance' ) ], [8], 'Node restore table holds the owned field offset' );

    # Plain owns nothing, so it is Leaf and the dispatch has no branch for its id (2).
    unlike( $scan->as_string, qr/icmp eq i64 \S+, 2\b/, 'no dispatch branch for the Leaf class' );
};
subtest 'constructor header encodes the class id and the Leaf flag' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Node {
    field Any $next;
}
class Plain {
    field i64 $n :param;
}
my ptr $n = Node->new();
my ptr $p = Plain->new(n => 2);
exit $p->n;
BROCKEN
    ok( !$@, 'compiled class program' ) or diag $@;
    my $entry = find_function( $mod, '_BROCKEN_ENTRY' )->as_string;

    # Ids are assigned by sorted name, so Node is 1 and Plain is 2. Node owns a dynamic field, so it is not Leaf;
    # Plain has no managed field and is marked Leaf (flag bit 2) so the collector never buffers it.
    my $node_header  = 1 | ( 0 << 16 ) | ( 4 << 24 ) | ( 1 << 32 );
    my $plain_header = 1 | ( 4 << 16 ) | ( 4 << 24 ) | ( 2 << 32 );
    like( $entry, qr/store\s+i64\s+\Q$node_header\E/,  'Node header: tag 4, class id 1, no Leaf bit' );
    like( $entry, qr/store\s+i64\s+\Q$plain_header\E/, 'Plain header: tag 4, class id 2, Leaf bit set' );
};
subtest 'the runtime dispatch selects each class by id' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Node {
    field Any $next;
}
class Plain {
    field i64 $n;
}
BROCKEN
    ok( !$@, 'compiled class program' ) or diag $@;
    my $scan = find_function( $mod, 'Brocken::Runtime::gc_scan_class' );
    ok( $scan, 'generated gc_scan_class' );
    my $scan_text = $scan->as_string;
    like( $scan_text, qr/lshr i64 \S+, 32/,                     'reads the class id from the header' );
    like( $scan_text, qr/\@Brocken::Runtime::gc_scan_instance/, 'dispatches to the generic scan walker' );
    is( [ table_offsets( $mod, $scan, 'gc_scan_instance' ) ], [8], 'the branch passes the class table' );
    my $restore = find_function( $mod, 'Brocken::Runtime::gc_restore_class' );
    ok( $restore, 'generated gc_restore_class' );
    my $restore_text = $restore->as_string;
    like( $restore_text, qr/\@Brocken::Runtime::gc_restore_instance/, 'dispatches to the generic restore walker' );
};
subtest 'the runtime scan hooks classes, not boxed pointers' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Bag {
    field Any $payload;
    field i64 $n :param;
}
my ptr $bag = Bag->new(n => 1);
exit $bag->n;
BROCKEN
    ok( !$@, 'compiled class program' ) or diag $@;
    my $scan = find_function( $mod, 'Brocken::Runtime::gc_scan_obj' )->as_string;
    like( $scan, qr/icmp eq i64 \S+, 4/,                'gc_scan_obj tests the class tag (4)' );
    like( $scan, qr/\@Brocken::Runtime::gc_scan_class/, 'gc_scan_obj dispatches class instances' );
    my $restore = find_function( $mod, 'Brocken::Runtime::gc_restore_refs' )->as_string;
    like( $restore, qr/\@Brocken::Runtime::gc_restore_class/, 'gc_restore_refs dispatches class instances' );
};
subtest 'a reachable class instance survives gc_drain' => sub {
    my $code = run_brocken(<<'BROCKEN');
class Bag {
    field Any $payload;
    field i64 $n :param;
}
my ptr $hb  = Brocken::heap_base();
my ptr $bag = Bag->new(n => 55);
Brocken::Runtime::push_suspect_buffer($bag, $hb);
Brocken::Runtime::gc_drain($hb);
exit $bag->n;
BROCKEN
SKIP: {
        skip 'Not native', 1 unless defined $code;
        is( $code, 55, 'gc_drain scanned and restored the instance without corrupting it' );
    }
};
subtest 'gc_drain preserves a class instance with a live boxed field' => sub {
    my $code = run_brocken(<<'BROCKEN');
class Holder {
    field Any $val :accessor;
}
my ptr $hb     = Brocken::heap_base();
my ptr $holder = Holder->new();
my $keep = 77;
$holder->set_val($keep);
Brocken::Runtime::push_suspect_buffer($holder, $hb);
Brocken::Runtime::gc_drain($hb);
exit $holder->val;
BROCKEN
SKIP: {
        skip 'Not native', 1 unless defined $code;
        is( $code, 77, 'the owned dynamic field is decref\'d by scan and incref\'d back by restore' );
    }
};
done_testing;
