use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

subtest 'SHARED_HEAP redirects allocator state while control words stay private' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 1 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();

# Carve a process-style heap state block from the main LOS before redirecting the ICB. The returned pointer is the
# state block itself; its arena starts at +icb_size(), exactly as for an ICB-owned heap.
my ptr $sh = Brocken::Runtime::bump_alloc($hb, 65536);
if (Brocken::ptr_cmp_eq($sh, 0) != 0) { exit 10; }

my ptr $main_ic    = Brocken::Runtime::immix_cursor($hb);
my i64 $main_used  = Brocken::Runtime::get_memory_used($hb);

Brocken::Runtime::set_shared_heap($hb, $sh);
if (Brocken::ptr_cmp_eq( Brocken::Runtime::get_shared_heap($hb), $sh ) == 0) { exit 11; }

my ptr $block = Brocken::ptr_add($sh, Brocken::Runtime::icb_size());
Brocken::Runtime::set_arena_size($hb, 65536);
Brocken::Runtime::set_los_head($hb, Brocken::ptr_add($sh, 65536));
Brocken::Runtime::set_memory_limit($hb, 0);
Brocken::Runtime::set_memory_used($hb, 0);
Brocken::Runtime::set_free16_head($hb, 0);
Brocken::Runtime::set_free_big_head($hb, 0);
Brocken::Runtime::set_free_blocks($hb, 0);
Brocken::Runtime::set_suspect_buffer_head($hb, 0);
Brocken::Runtime::set_suspect_count($hb, 0);

# Seed one valid Immix line in the shared block.
Brocken::store_i64($block, 1);
Brocken::store_i64( Brocken::ptr_add($block, Brocken::Runtime::block_live_count_offset()), 1 );
Brocken::Runtime::set_current_block($hb, $block);
Brocken::Runtime::set_immix_cursor($hb, Brocken::ptr_add($block, 32));
Brocken::Runtime::set_immix_limit($hb, Brocken::ptr_add($block, 256));
Brocken::Runtime::set_heap_cursor($hb, Brocken::ptr_add($block, 32));

# These words must remain on the ICB view rather than moving with the allocator state.
Brocken::Runtime::set_fuel($hb, 500000);
Brocken::Runtime::set_err_code($hb, 456);

my ptr $line0 = Brocken::ptr_add($block, 32);
my ptr $got   = Brocken::Runtime::bump_alloc($hb, 16);
if (Brocken::ptr_cmp_eq($got, $line0) == 0) { exit 12; }
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), Brocken::ptr_add($line0, 16) ) == 0) { exit 13; }
if (Brocken::Runtime::get_memory_used($hb) != 16) { exit 14; }

if (Brocken::Runtime::get_fuel($hb) < 499990) { exit 15; }
if (Brocken::Runtime::get_err_code($hb) != 456) { exit 16; }
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), $main_ic ) != 0) { exit 17; }
if (Brocken::Runtime::get_memory_used($hb) == $main_used) { exit 18; }

# Clearing the field restores the original single-heap alias.
Brocken::Runtime::set_shared_heap($hb, 0);
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), $main_ic ) == 0) { exit 19; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_shared_heap' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        system $file;
        is( $? >> 8, 0, 'allocator state follows SHARED_HEAP; control words stay on the ICB' );
        unlink $file;
    }
};
done_testing;
