use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[run_status];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
subtest 'SHARED_HEAP redirects allocator state while control words stay private' => sub {
    my $brocken = Brocken->new();
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 1 unless $host->is_native;
        my $module = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();

# Carve a process-style heap state block and a second ICB view from the main heap before redirecting the ICB. The state
# block's arena starts at +icb_size(), exactly as for an ICB-owned heap.
my ptr $sh = Brocken::Runtime::bump_alloc($hb, 65536);
if (Brocken::ptr_cmp_eq($sh, 0) != 0) { exit 10; }

my ptr $view = Brocken::Runtime::bump_alloc($hb, Brocken::Runtime::icb_size());
if (Brocken::ptr_cmp_eq($view, 0) != 0) { exit 30; }
my i64 $off = 0;
while (Brocken::ptr_cmp_lt($off, Brocken::Runtime::icb_size())) {
    Brocken::store_i64( Brocken::ptr_add($view, $off), 0 );
    $off = Brocken::i64_add($off, 8);
}

my ptr $main_ic = Brocken::Runtime::immix_cursor($hb);

# Attaching must not clobber the ICB view's private control words: main-entry _init already seeded them.
Brocken::Runtime::set_fuel($hb, 500000);
Brocken::Runtime::set_err_code($hb, 456);

Brocken::Runtime::shared_heap_attach($hb, $sh, 65536);
if (Brocken::ptr_cmp_eq( Brocken::Runtime::get_shared_heap($hb), $sh ) == 0) { exit 11; }
# Fuel ticks down on every call; attach must not reset it to zero the way main-entry _init does.
if (Brocken::Runtime::get_fuel($hb) < 499900) { exit 19; }
if (Brocken::Runtime::get_err_code($hb) != 456) { exit 20; }

# The process-owned mutex is zeroed and initialized before the state block is published. Re-entrancy words are private
# to each ICB view and pinned as ICB::SHARED_LOCK_OWNER / ICB::SHARED_LOCK_DEPTH in t/20000_lindsay/20980_layout.t.
my ptr $owner_ptr = Brocken::Runtime::shared_heap_lock_owner_ptr($hb);
my ptr $depth_ptr = Brocken::Runtime::shared_heap_lock_depth_ptr($hb);
if (Brocken::load_i64($owner_ptr) != 0) { exit 21; }
if (Brocken::load_i64($depth_ptr) != 0) { exit 22; }

my ptr $block = Brocken::ptr_add($sh, Brocken::Runtime::icb_size());
my ptr $line0 = Brocken::ptr_add($block, 32);
my ptr $got   = Brocken::Runtime::bump_alloc($hb, 16);
if (Brocken::ptr_cmp_eq($got, $line0) == 0) { exit 12; }
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), Brocken::ptr_add($line0, 16) ) == 0) { exit 13; }
if (Brocken::Runtime::get_memory_used($hb) != 16) { exit 14; }

# A published shared object takes its first reference through this ICB view's process lock.
Brocken::store_i64($got, 0);
Brocken::Runtime::incref_shared($got, $hb);
if (Brocken::load_u16($got) != 1) { exit 23; }

# A second ICB view over the same state block shares allocator cursors but keeps its own control words.
Brocken::Runtime::set_shared_heap($view, $sh);
Brocken::Runtime::set_fuel($view, 777);
Brocken::Runtime::set_err_code($view, 789);
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($view), Brocken::Runtime::immix_cursor($hb) ) == 0) { exit 31; }

# The same published object takes a second reference through the other view, so the lock must be process-wide.
Brocken::Runtime::incref_shared($got, $view);
if (Brocken::load_u16($got) != 2) { exit 24; }

# Re-entrancy state is private: entering through the second view must not write the first view's owner word.
Brocken::Runtime::shared_heap_enter($view);
if (Brocken::load_i64( Brocken::Runtime::shared_heap_lock_owner_ptr($view) ) == 0) { exit 26; }
if (Brocken::load_i64($owner_ptr) != 0) { exit 27; }
if (Brocken::load_i64( Brocken::Runtime::shared_heap_lock_depth_ptr($view) ) != 1) { exit 28; }
Brocken::Runtime::shared_heap_leave($view);
if (Brocken::load_i64( Brocken::Runtime::shared_heap_lock_owner_ptr($view) ) != 0) { exit 29; }

my ptr $got2 = Brocken::Runtime::bump_alloc($view, 16);
if (Brocken::ptr_cmp_eq($got2, Brocken::ptr_add($line0, 16)) == 0) { exit 32; }
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), Brocken::ptr_add($line0, 32) ) == 0) { exit 33; }
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($view), Brocken::Runtime::immix_cursor($hb) ) == 0) { exit 34; }
if (Brocken::Runtime::get_fuel($view) < 700) { exit 35; }
if (Brocken::Runtime::get_err_code($view) != 789) { exit 36; }
Brocken::Runtime::set_fuel($hb, 123);
if (Brocken::Runtime::get_fuel($view) < 700) { exit 37; }
if (Brocken::Runtime::get_fuel($hb) > 123) { exit 38; }

# Decrement takes the same process lock and leaves the shared object live for another view.
Brocken::Runtime::decref($got, $hb);
if (Brocken::load_u16($got) != 1) { exit 25; }

# maybe_gc_drain -> gc_drain is a nested acquisition; the re-entrant owner word must unwind to zero.
Brocken::Runtime::set_suspect_buffer_head($hb, 0);
Brocken::Runtime::set_suspect_count($hb, 256);
Brocken::Runtime::maybe_gc_drain($hb);
if (Brocken::Runtime::get_suspect_count($hb) != 0) { exit 40; }
if (Brocken::load_i64($owner_ptr) != 0) { exit 41; }
if (Brocken::load_i64($depth_ptr) != 0) { exit 42; }

# Clearing the field restores the original single-heap alias.
Brocken::Runtime::set_shared_heap($hb, 0);
if (Brocken::ptr_cmp_eq( Brocken::Runtime::immix_cursor($hb), $main_ic ) == 0) { exit 50; }
exit 0;
BROCKEN
        my $funcs = $brocken->codegen->emit_functions( $module->functions );
        my $file  = $brocken->tmpdir . '/r_shared_heap' . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $host );
        run_status($file, expected_exit => 0);
        is( $? >> 8, 0, 'shared state block is locked, shared by ICB views, and private words stay on each view' );
        unlink $file;
    }
};
done_testing;
