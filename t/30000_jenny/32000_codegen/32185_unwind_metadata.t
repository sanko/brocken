use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
no warnings qw[experimental::class experimental::builtin];

my $host = Brocken->new->platform;
SKIP: {
    skip 'x86_64 frame descriptors are only emitted by the native x86_64 codegen', 1
        unless $host->is_native && $host->is_x64;

    subtest 'Katsuro records nested protected regions in Lindsay IR' => sub {
        my $source = <<'BROCKEN';
sub boom(i64 $n) :returns(i64) {
    throw $n;
    return 0;
}
sub f(i64 $n) :returns(i64) {
    my i64 $r = 0;
    try {
        try {
            $r = boom($n);
        }
        catch ($inner) {
            $r = $inner + 1;
        }
        finally {
            $r = $r + 2;
        }
        $r = $r + 4;
    }
    catch ($outer) {
        $r = 100;
    }
    finally {
        $r = $r + 8;
    }
    return $r;
}
exit f(7);
BROCKEN
        my $brocken = Brocken->new;
        my $module  = $brocken->compile($source);
        my ($ir_fn) = grep { $_->name eq 'f' } $module->functions->@*;
        ok $ir_fn, 'compiled the user function';

        my $regions = $ir_fn->unwind_regions;
        is scalar( @$regions ), 2, 'outer and inner try bodies each produce a region';
        for my $region ( @$regions ) {
            ok !!( $region->{body_blocks} && @{ $region->{body_blocks} } ), 'region names at least one protected block';
            ok defined $region->{landing}, 'region names a landing block';
            ok defined $region->{merge},   'region names a merge block';
            is $region->{has_catch},   1, 'region records a catch clause';
            is $region->{has_finally}, 1, 'region records a finally clause';
            ok defined $region->{line} && $region->{line} > 0, 'region carries a source line';
        }
        my @lines = sort { $a <=> $b } map { $_->{line} } @$regions;
        is \@lines, [ 7, 8 ], 'nested regions retain their source order';

        my $blobs = $brocken->codegen->emit_functions( $module->functions );
        my ($blob) = grep { $_->{name} eq 'f' } @$blobs;
        ok $blob, 'emitted the user function into a code blob';

        my $frame = $blob->{unwind}{frame};
        ok $frame, 'code blob carries a frame descriptor';
        cmp_ok $frame->{frame_size}, '>', 0, 'frame descriptor records the fixed allocation';
        cmp_ok $frame->{prolog_end}, '>=', $frame->{alloc_end}, 'prolog end follows the stack allocation';
        is scalar( @{$frame->{cfa_rows}} ), 3, 'CFI rows cover entry, push, and frame register setup';
        is $frame->{cfa_rows}[0]{offset}, 0, 'first CFI row starts at function entry';
        is $frame->{cfa_rows}[0]{reg}, 'rsp', 'entry CFA is RSP-relative';
        is $frame->{cfa_rows}[0]{cfa_offset}, 8, 'entry CFA skips the return address';
        is $frame->{cfa_rows}[1]{offset}, 1, 'push row starts after the rbp push';
        is $frame->{cfa_rows}[2]{reg}, 'rbp', 'body CFA switches to the frame register';
        my ($rbp) = grep { $_->{reg} eq 'rbp' } $frame->{saved_regs}->@*;
        ok $rbp, 'saved-register list includes rbp';
        is $rbp->{at}, 1, 'rbp save offset follows the push opcode';
        is $rbp->{cfa_offset}, -16, 'rbp save slot is expressed relative to the CFA';

        my $resolved = $blob->{unwind}{regions};
        is scalar( @$resolved ), 2, 'both IR regions resolve to code offsets';
        my $len = length $blob->{bytes};
        for my $i ( 0 .. $#$resolved ) {
            my $region = $resolved->[$i];
            cmp_ok scalar( @{ $region->{ranges} } ), '>', 0, 'resolved region has protected byte ranges';
            for my $range ( $region->{ranges}->@* ) {
                cmp_ok $range->{start}, '>=', 0, 'range start is non-negative';
                cmp_ok $range->{end}, '<=', $len, 'range end stays inside the blob';
                cmp_ok $range->{end}, '>', $range->{start}, 'range is non-empty';
            }
            cmp_ok $region->{landing}, '>=', 0, 'landing pad resolves to a byte offset';
            cmp_ok $region->{landing}, '<', $len, 'landing pad lies inside the blob';
            cmp_ok $region->{merge}, '>=', 0, 'merge block resolves to a byte offset';
            cmp_ok $region->{merge}, '<', $len, 'merge block lies inside the blob';
            is $region->{has_catch},   $regions->[$i]{has_catch},   'catch flag survives resolution';
            is $region->{has_finally}, $regions->[$i]{has_finally}, 'finally flag survives resolution';
        }
    };
}
done_testing;
