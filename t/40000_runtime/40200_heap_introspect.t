use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[run_status];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
#
subtest 'Initial ICB cursor state after _init' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my ptr $hc = Brocken::Runtime::heap_cursor($hb);
my ptr $ic = Brocken::Runtime::immix_cursor($hb);
my ptr $il = Brocken::Runtime::immix_limit($hb);
my i64 $lr = Brocken::Runtime::line_remaining($hb);
my i64 $br = Brocken::Runtime::block_remaining($hb);
my i64 $f16 = Brocken::Runtime::free16_count($hb);
my i64 $fb = Brocken::Runtime::free_blocks_count($hb);
# Expected: heap_cursor == immix_cursor == hb + 184 (block at hb+184, Line 0 data at block+32)

    my ptr $base = Brocken::ptr_add($hb, Brocken::Runtime::icb_size());
    my ptr $line0 = Brocken::ptr_add($base, 32);
    # hc should be line0
    if (Brocken::ptr_cmp_eq($hc, $line0) == 0) { exit 1; }
    # ic should also be line0
    if (Brocken::ptr_cmp_eq($ic, $line0) == 0) { exit 2; }
    # il should be base + 256
    if (Brocken::ptr_cmp_eq($il, Brocken::ptr_add($base, 256)) == 0) { exit 3; }
    # line_remaining = 256 - 32 = 224
    if ($lr != 224) { exit 4; }
    # block_remaining = 32752 - 32 = 32720 (last 16 bytes are metadata)
    if ($br != 32720) { exit 5; }
# free16_count == 0
if ($f16 != 0) { exit 6; }
# free_blocks_count == 0
if ($fb != 0) { exit 7; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_init' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'all 7 initial-state checks pass' );
        unlink $file;
    }
};
subtest 'Cursor advances after Any allocation' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my ptr $before = Brocken::Runtime::immix_cursor($hb);
my i64 $before_lr = Brocken::Runtime::line_remaining($hb);
# Allocate an Any (boxes 16 bytes)
my $x = 42;
my ptr $after = Brocken::Runtime::immix_cursor($hb);
my i64 $after_lr = Brocken::Runtime::line_remaining($hb);
my ptr $expected_after = Brocken::ptr_add($before, 16);
# cursor advanced by 16
if (Brocken::ptr_cmp_eq($after, $expected_after) == 0) { exit 1; }
# line_remaining decreased by 16
my i64 $expected_lr = Brocken::i64_sub($before_lr, 16);
if ($after_lr != $expected_lr) { exit 2; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_alloc1' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'cursor and line_remaining after single Any allocation' );
        unlink $file;
    }
};
subtest 'Multiple Any allocations advance cursor' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my ptr $before = Brocken::Runtime::immix_cursor($hb);
# Allocate three Any variables: 3 * 16 = 48 bytes
my $x = 10;
my $y = 20;
my $z = 30;
my ptr $after = Brocken::Runtime::immix_cursor($hb);
my ptr $expected = Brocken::ptr_add($before, 48);
if (Brocken::ptr_cmp_eq($after, $expected) == 0) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_alloc3' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'cursor advances 48 after three Any allocations' );
        unlink $file;
    }
};
subtest 'heap_cursor and immix_cursor start equal' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my ptr $hc = Brocken::Runtime::heap_cursor($hb);
my ptr $ic = Brocken::Runtime::immix_cursor($hb);
# heap_cursor (legacy) should equal immix_cursor initially
if (Brocken::ptr_cmp_eq($hc, $ic) == 0) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_equal' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'heap_cursor == immix_cursor initially' );
        unlink $file;
    }
};
subtest 'block_remaining starts at max and decreases' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $br1 = Brocken::Runtime::block_remaining($hb);
# After first allocation, cursor moved 16, so block_remaining decreases by 16
my $x = 42;
my i64 $br2 = Brocken::Runtime::block_remaining($hb);
my i64 $expected_br2 = Brocken::i64_sub($br1, 16);
if ($br2 != $expected_br2) { exit 1; }
# After second allocation, decreases by another 16
my $y = 99;
my i64 $br3 = Brocken::Runtime::block_remaining($hb);
my i64 $expected_br3 = Brocken::i64_sub($expected_br2, 16);
if ($br3 != $expected_br3) { exit 2; }
# Verify live_count matches allocation count
my i64 $lc = Brocken::Runtime::live_count($hb);
if ($lc != 2) { exit 3; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_blockrem' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'block_remaining decreases by 16 per allocation' );
        unlink $file;
    }
};
subtest 'free16_count and free_blocks_count remain zero after allocation' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my $x = 42;
my $y = 99;
my $z = 100;
# No objects have been freed yet
my i64 $f16 = Brocken::Runtime::free16_count($hb);
my i64 $fb = Brocken::Runtime::free_blocks_count($hb);
if ($f16 != 0) { exit 1; }
if ($fb != 0) { exit 2; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_intro_counts' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'free counts zero after allocations (no decref yet)' );
        unlink $file;
    }
};
subtest 'mem_status initial state is all zeros' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $s = Brocken::Runtime::mem_status($hb);
# Expected: all bits 0 (line not full, block not full, no free objects/blocks)
if ($s != 0) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_mem_status_init' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'mem_status: initial state all zeros' );
        unlink $file;
    }
};
subtest 'mem_status sets bit 0 when line is full' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
# Fill line 0: 224 bytes / 16 = 14 Any allocations
my $a1=1;my $a2=2;my $a3=3;my $a4=4;my $a5=5;
my $a6=6;my $a7=7;my $a8=8;my $a9=9;my $a10=10;
my $a11=11;my $a12=12;my $a13=13;my $a14=14;
my i64 $s = Brocken::Runtime::mem_status($hb);
# bit 0 (value 1) should be set
my i64 $expected = 1;
if ($s != $expected) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_mem_status_line_full' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'mem_status: bit 0 set when line is full' );
        unlink $file;
    }
};
subtest 'Block-scoped decref via bare block' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $before = Brocken::Runtime::free16_count($hb);
# Declare Any in a bare block — block-scoped RC decref cleans it up at block exit
{
    my $x = 42;
}
my i64 $after = Brocken::Runtime::free16_count($hb);
# free16_count should increase by 1 (the box(42) was freed)
my i64 $diff = Brocken::i64_sub($after, $before);
if ($diff != 1) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_block_decref' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'block-scoped decref frees block-local Any' );
        unlink $file;
    }
};
subtest 'mem_status sets bit 2 after decref (free16 nonempty)' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
# Reassign to an existing Any variable to trigger decref of old value
my $x = 10;
$x = 99;
# After reassignment, the old value (10) was decref'd and pushed to free16_head
my i64 $s = Brocken::Runtime::mem_status($hb);
# bit 2 (value 4) should be set
if (Brocken::band($s, 4) == 0) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_mem_status_free16' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'mem_status: bit 2 set after Any reassignment' );
        unlink $file;
    }
};
subtest 'line_waste initial and after allocations' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $w0 = Brocken::Runtime::line_waste($hb);
# Initially: line 0 starts at block+32, limit at block+256 → waste = 224
if ($w0 != 224) { exit 1; }
my $x = 42;
my i64 $w1 = Brocken::Runtime::line_waste($hb);
# After 1 alloc (16 bytes): waste = 224 - 16 = 208
if ($w1 != 208) { exit 2; }
# Fill the rest of line 0 (13 more allocs: 14 total = 224 bytes)
my $a1=1;my $a2=2;my $a3=3;my $a4=4;my $a5=5;
my $a6=6;my $a7=7;my $a8=8;my $a9=9;my $a10=10;
my $a11=11;my $a12=12;my $a13=13;
my i64 $w15 = Brocken::Runtime::line_waste($hb);
# After 14 allocs: waste = 0 (line exhausted)
if ($w15 != 0) { exit 3; }
# The next alloc advances to line 1
my $a16 = 16;
my i64 $w16 = Brocken::Runtime::line_waste($hb);
# Line 1 has full 256 bytes, waste = 256 - 16 = 240
if ($w16 != 240) { exit 4; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_line_waste' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'line_waste: initial 224, 208 after 1 alloc, 0 at line fill, 240 on new line' );
        unlink $file;
    }
};
subtest 'live_count tracks allocation count' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $lc0 = Brocken::Runtime::live_count($hb);
if ($lc0 != 0) { exit 1; }
my $a = 10;
my i64 $lc1 = Brocken::Runtime::live_count($hb);
if ($lc1 != 1) { exit 2; }
my $b = 20;
my $c = 30;
my i64 $lc3 = Brocken::Runtime::live_count($hb);
if ($lc3 != 3) { exit 3; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_live_count' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'live_count: 0→1→3 across allocations' );
        unlink $file;
    }
};
subtest 'live_count decrements on block-scoped decref' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
# Check live_count initial and during block
my i64 $lc0 = Brocken::Runtime::live_count($hb);
if ($lc0 != 0) { exit 1; }
{
    my $x = 42;
    my i64 $lc_inside = Brocken::Runtime::live_count($hb);
    # Inside the block, $x's value is live
    if ($lc_inside != 1) { exit 2; }
}
# After block exit, $x was decref'd → live_count back to 0
my i64 $lc_after = Brocken::Runtime::live_count($hb);
if ($lc_after != 0) { exit 3; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_live_count_dec' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'live_count: 0→1→0 across block-scoped decref' );
        unlink $file;
    }
};
subtest 'live_count decrements at if-body exit' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $lc0 = Brocken::Runtime::live_count($hb);
if ($lc0 == 0) {
    my $x = 42;
    my i64 $inside = Brocken::Runtime::live_count($hb);
    if ($inside != 1) { exit 2; }
}
my i64 $after = Brocken::Runtime::live_count($hb);
if ($after != 0) { exit 3; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_if_then' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'then-block Any is freed at the end of the then-block' );
        unlink $file;
    }
};
subtest 'live_count decrements at else-body exit' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
if (1 == 2) {
}
else {
    my $y = 7;
    my i64 $inside = Brocken::Runtime::live_count($hb);
    if ($inside != 1) { exit 2; }
}
my i64 $after = Brocken::Runtime::live_count($hb);
if ($after != 0) { exit 3; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_if_else' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'else-block Any is freed at the end of the else-block' );
        unlink $file;
    }
};
subtest '//= on a borrowed Any parameter owns and releases the box it stores' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
sub fill(Any $x) :returns(i64) { $x //= 5; my i64 $v = $x; return $v; }
my ptr $hb = Brocken::heap_base();
my i64 $before = Brocken::Runtime::free16_count($hb);
my Any $z;
my i64 $r = fill($z);
my i64 $after = Brocken::Runtime::free16_count($hb);
if ($r != 5) { exit 1; }
# $x was null, so //= stored a fresh box; the slot is promoted to owned and the box is released at exit.
my i64 $diff = Brocken::i64_sub($after, $before);
if ($diff != 1) { exit 2; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_orassign_borrow' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, '//= promotes a borrowed Any parameter and frees the stored box' );
        unlink $file;
    }
};
subtest 'last cleanup releases only loop-scoped Any locals' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my Any $keep = 7;
my i64 $before = Brocken::Runtime::free16_count($hb);
while (1 == 1) {
    my Any $tmp = 9;
    last;
}
my i64 $after = Brocken::Runtime::free16_count($hb);
# The enclosing Any must survive the break cleanup; the loop-body Any must be released exactly once.
my i64 $n = $keep;
if ($n != 7) { exit 1; }
my i64 $diff = Brocken::i64_sub($after, $before);
if ($diff != 1) { exit 2; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_last_scope' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'break cleanup keeps outer Any alive and frees the loop-body Any once' );
        unlink $file;
    }
};
subtest 'mark_line and sweep_block' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my ptr $block = Brocken::ptr_add($hb, Brocken::Runtime::icb_size());
# _init marks Line 0 — clear bitmap first
Brocken::Runtime::clear_block_bitmap($block);

# Initially no lines marked
my i64 $s0 = Brocken::Runtime::sweep_block($block);
if ($s0 != 0) { exit 1; }

# Mark line 0 (word 0, bits 0-1)
Brocken::Runtime::mark_line($block, 0);
my i64 $s1 = Brocken::Runtime::sweep_block($block);
if ($s1 != 1) { exit 2; }

# Mark line 1 (word 0, bits 2-3)
Brocken::Runtime::mark_line($block, 1);
my i64 $s2 = Brocken::Runtime::sweep_block($block);
if ($s2 != 2) { exit 3; }

# Mark line 31 (last line of first i64 word, bits 62-63)
Brocken::Runtime::mark_line($block, 31);
my i64 $s3 = Brocken::Runtime::sweep_block($block);
if ($s3 != 3) { exit 4; }

# Mark line 32 (first line of second i64 word)
Brocken::Runtime::mark_line($block, 32);
my i64 $s4 = Brocken::Runtime::sweep_block($block);
if ($s4 != 4) { exit 5; }

# Mark line 64 (first line of third i64 word)
Brocken::Runtime::mark_line($block, 64);
my i64 $s5 = Brocken::Runtime::sweep_block($block);
if ($s5 != 5) { exit 6; }

# Mark line 127 (last line of fourth i64 word)
Brocken::Runtime::mark_line($block, 127);
my i64 $s6 = Brocken::Runtime::sweep_block($block);
if ($s6 != 6) { exit 7; }

exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_mark_sweep' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'mark_line and sweep_block: 0→1→2→3→4→5→6 marked lines' );
        unlink $file;
    }
};
subtest 'recycle_block pushes empty block to free_blocks' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
my i64 $fb0 = Brocken::Runtime::free_blocks_count($hb);
my ptr $block = Brocken::ptr_add($hb, Brocken::Runtime::icb_size());
# Manually recycle the (currently empty) block
Brocken::Runtime::recycle_block($hb, $block);
my i64 $fb1 = Brocken::Runtime::free_blocks_count($hb);
my i64 $expected = Brocken::i64_add($fb0, 1);
if ($fb1 != $expected) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_recycle_manual' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'recycle_block: free_blocks_count increments by 1' );
        unlink $file;
    }
};
subtest 'live_count reaching 0 auto-recycles block' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
{
    # Allocate inside block — it'll be freed at block exit via block-scoped RC
    my $x = 42;
}
# The decref of $x's value should have recycled the block (live_count 1→0)
my i64 $fb = Brocken::Runtime::free_blocks_count($hb);
if ($fb == 0) { exit 1; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_gc_recycle_auto' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'live_count→0 triggers auto-recycle (free_blocks > 0)' );
        unlink $file;
    }
};
subtest 'new block allocated from legacy heap when block appears full' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $source = <<'BROCKEN';
my ptr $hb = Brocken::heap_base();
my ptr $block0 = Brocken::ptr_add($hb, Brocken::Runtime::icb_size());
my ptr $cb = Brocken::load_i64(Brocken::ptr_add($hb, 80));
# Sanity: current_block starts as hb + icb_size()
if (Brocken::ptr_cmp_eq($cb, $block0) == 0) { exit 1; }
# Mark all 128 lines in the bitmap so find_free_line returns -1
my i64 $i = 0;
while (Brocken::ptr_cmp_gt(128, $i)) {
    Brocken::Runtime::mark_line($block0, $i);
    $i = Brocken::i64_add($i, 1);
}
# Make the current block appear full:
# Set immix_cursor [hb+24] and immix_limit [hb+32] near block_end
my ptr $block_end = Brocken::ptr_add($block0, 32752);
my ptr $fake_end = Brocken::ptr_sub($block_end, 16);
Brocken::store_i64(Brocken::ptr_add($hb, 24), $fake_end);
Brocken::store_i64(Brocken::ptr_add($hb, 32), $fake_end);
# Re-zero live_count for this test
Brocken::store_i64(Brocken::ptr_add($block0, 32752), 0);
# Now allocate one Any — this will trigger block-full path in bump_alloc find_free_line finds no free lines → allocates
# new block from legacy heap
my $x = 42;
my ptr $after_cb = Brocken::load_i64(Brocken::ptr_add($hb, 80));
# current_block should have changed
if (Brocken::ptr_cmp_eq($after_cb, $block0)) { exit 2; }
# New block should have live_count = 1
my i64 $lc = Brocken::load_i64(Brocken::ptr_add($after_cb, 32752));
if ($lc != 1) { exit 3; }
# New block bitmap: word0 has state for line 0 set to 1, rest zero
my i64 $bm0 = Brocken::load_i64($after_cb);
my i64 $bm1 = Brocken::load_i64(Brocken::ptr_add($after_cb, 8));
my i64 $bm2 = Brocken::load_i64(Brocken::ptr_add($after_cb, 16));
my i64 $bm3 = Brocken::load_i64(Brocken::ptr_add($after_cb, 24));
if ($bm0 != 1) { exit 4; }
if ($bm1 != 0) { exit 5; }
if ($bm2 != 0) { exit 6; }
if ($bm3 != 0) { exit 7; }
exit 0;
BROCKEN
        my $module = Brocken->new->compile($source);
        my $funcs  = $brocken->codegen->emit_functions( $module->functions );
        my $file   = $brocken->tmpdir . '/r_gc_multiblock1' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'new block allocated when current block appears full' );
        unlink $file;
    }
};
subtest 'alloc_block from legacy heap preserves existing block stats' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 2 unless $host->is_native;
        my $source = <<'BROCKEN';
my ptr $hb = Brocken::heap_base();
my ptr $block0 = Brocken::ptr_add($hb, Brocken::Runtime::icb_size());
# Normal allocations in block 0
my $a = 10;
my $b = 20;
my $c = 30;
# live_count should be 3
my i64 $lc_initial = Brocken::load_i64(Brocken::ptr_add($block0, 32752));
if ($lc_initial != 3) { exit 1; }
# Mark all 128 lines in the bitmap so find_free_line returns -1
my i64 $i = 0;
while (Brocken::ptr_cmp_gt(128, $i)) {
    Brocken::Runtime::mark_line($block0, $i);
    $i = Brocken::i64_add($i, 1);
}
# Make block appear full
my ptr $block_end = Brocken::ptr_add($block0, 32752);
my ptr $fake_end = Brocken::ptr_sub($block_end, 16);
Brocken::store_i64(Brocken::ptr_add($hb, 24), $fake_end);
Brocken::store_i64(Brocken::ptr_add($hb, 32), $fake_end);
# Allocate again — find_free_line finds no free lines → triggers new block from legacy heap
my $d = 99;
my ptr $new_block = Brocken::load_i64(Brocken::ptr_add($hb, 80));
if (Brocken::ptr_cmp_eq($new_block, $block0)) { exit 2; }
# New block's live_count = 1
my i64 $lc_new = Brocken::load_i64(Brocken::ptr_add($new_block, 32752));
if ($lc_new != 1) { exit 3; }
# Old block's live_count still 3
my i64 $lc_old = Brocken::load_i64(Brocken::ptr_add($block0, 32752));
if ($lc_old != 3) { exit 4; }
exit 0;
BROCKEN
        my $module = Brocken->new->compile($source);
        my $funcs  = $brocken->codegen->emit_functions( $module->functions );
        my $file   = $brocken->tmpdir . '/r_gc_multiblock2' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'new block preserves old block stats' );
        unlink $file;
    }
};
#
done_testing;
