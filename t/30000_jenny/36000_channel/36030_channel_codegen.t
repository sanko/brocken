use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Test2::Tools::Brocken qw[temp_path];

# Native execution is not available in every lane, but compilation and linking are. This pins down the parts the IR
# lowering test cannot see: source-level `Brocken::chan_*` reaches the CCB helpers, the helpers really call the platform
# synchronisation primitives, and the linker accepts the resulting import set.
subtest 'x86-64 Linux compiles and links a channel program' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $brocken  = Brocken->new( platform => $platform );
    my $src
        = 'my ptr $c = Brocken::chan_create(2);' .
        'my ptr $s = Brocken::chan_create_shared(2);' .
        'Brocken::chan_send($c, 5);' .
        'my i64 $v = Brocken::chan_recv($c);' .
        'Brocken::chan_close($c);' .
        'Brocken::chan_close($s);' .
        'exit $v;';
    my $module = eval { $brocken->compile($src) };
    ok( !$@, 'compile succeeded' ) or diag($@);
    my $ir = $module->as_string;
    for my $name (qw[chan_create chan_create_shared chan_send chan_recv chan_close chan_deep_copy]) {
        like( $ir, qr/\@Brocken::Runtime::\Q$name\E/, "IR calls $name" );
    }
    for my $name (
        qw[pthread_mutex_init pthread_mutex_lock pthread_mutex_unlock pthread_cond_init pthread_cond_wait
        pthread_cond_signal pthread_cond_broadcast]
    ) {
        like( $ir, qr/\@\Q$name\E/, "IR calls $name" );
    }
    my ($native_create) = $ir =~ /(define ptr \@Brocken::Runtime::chan_create\(.*?\n\})\n/s;
    ok( $native_create, 'native chan_create body is present' );
    like( $native_create, qr/icmp ne i64 0, 0/, 'native chan_create folds the Wasm arena fallback to a false guard' );
    my $funcs  = $brocken->codegen->emit_functions( $module->functions );
    my $file   = temp_path('channel_codegen') . $brocken->ext;
    my $linked = eval { $brocken->linker->write_executable( $file, $funcs, $brocken->platform ); 1 };
    ok( $linked,  'link succeeded' ) or diag($@);
    ok( -f $file, 'ELF executable was written' );
    unlink $file if -f $file;
};
done_testing;
