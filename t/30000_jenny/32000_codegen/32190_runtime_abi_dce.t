use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use Test2::Tools::Brocken qw[run_exec temp_path];
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use File::Basename qw[basename dirname];
use File::Spec;
use Fcntl qw[O_RDONLY];
no warnings qw[experimental::class experimental::builtin portable];

sub _elf_needed ($path) {
    sysopen my $fh, $path, O_RDONLY or return;
    binmode $fh;
    my $ehdr;
    read $fh, $ehdr, 64 or return;
    return unless substr( $ehdr, 0, 4 ) eq "\x7FELF";
    my ($phoff) = unpack 'Q<', substr $ehdr, 32, 8;
    my ( $phentsize, $phnum ) = unpack 'S< S<', substr $ehdr, 54, 4;
    my ( @loads, $dynamic );

    for my $i ( 0 .. $phnum - 1 ) {
        seek $fh, $phoff + ( $i * $phentsize ), 0;
        my $phdr;
        read $fh, $phdr, $phentsize;
        my ( $type, undef, $offset, $vaddr, undef, $filesz ) = unpack 'V V Q< Q< Q< Q<', substr $phdr, 0, 48;
        push @loads, [ $vaddr, $offset, $filesz ] if $type == 1;
        $dynamic = [ $offset, $filesz ] if $type == 2;
    }
    return unless $dynamic;
    my ( $doff, $dsize ) = $dynamic->@*;
    seek $fh, $doff, 0;
    my $bytes;
    read $fh, $bytes, $dsize;
    my $strtab_vaddr;
    my @entries;

    for ( my $i = 0; $i + 16 <= length($bytes); $i += 16 ) {
        my ( $tag, $val ) = unpack 'Q< Q<', substr $bytes, $i, 16;
        push @entries, [ $tag, $val ];
        $strtab_vaddr = $val if $tag == 5;
        last                 if $tag == 0;
    }
    return unless defined $strtab_vaddr;
    my $strtab_off;
    for my $seg (@loads) {
        if ( $strtab_vaddr >= $seg->[0] && $strtab_vaddr < $seg->[0] + $seg->[2] ) {
            $strtab_off = $seg->[1] + ( $strtab_vaddr - $seg->[0] );
            last;
        }
    }
    return unless defined $strtab_off;
    seek $fh, $strtab_off, 0;
    my $strtab;
    read $fh, $strtab, $dsize;
    close $fh;
    my @needed;
    for my $entry (@entries) {
        next unless $entry->[0] == 1;
        my $name = substr $strtab, $entry->[1];
        $name =~ s/\0.*//s;
        push @needed, $name;
    }
    return @needed;
}

sub _abi_source {
    return <<'BROCKEN';
my ptr $hb = Brocken::heap_base();
my ptr $a  = "abc";
my ptr $b  = "abc";
if (Brocken::Runtime::str_eq($a, $b) == 0) { exit 1; }
my ptr $n  = Brocken::Runtime::make_box_i64($hb, 42);
if (Brocken::Runtime::unbox_i64($n) != 42) { exit 2; }
if (Brocken::Runtime::str_cmp($a, "abd") >= 0) { exit 3; }
if (Brocken::Runtime::str_len($a) != 3) { exit 4; }
my ptr $boxed = Brocken::Runtime::make_box_str($hb, $a);
if (Brocken::ptr_cmp_eq(Brocken::Runtime::unbox_ptr($boxed), $a) == 0) { exit 5; }
if (Brocken::Runtime::str_hash($a) != Brocken::Runtime::str_hash($b)) { exit 6; }
if (Brocken::Runtime::str_hash($a) == Brocken::Runtime::str_hash("abd")) { exit 7; }
if (Brocken::Runtime::str_to_i64("42abc") != 42) { exit 8; }
if (Brocken::Runtime::str_to_i64("-15") != -15) { exit 9; }
if (Brocken::Runtime::str_is_numeric("42") != 1) { exit 10; }
if (Brocken::Runtime::str_is_numeric("42abc") != 2) { exit 11; }
if (Brocken::Runtime::str_is_numeric("abc") != 0) { exit 12; }
if (Brocken::Runtime::str_is_incrementable("Az9") != 1) { exit 13; }
if (Brocken::Runtime::str_is_incrementable("9Az") != 0) { exit 14; }
if (Brocken::Runtime::str_is_space(32) != 1) { exit 15; }
if (Brocken::Runtime::str_is_space(65) != 0) { exit 16; }
if (Brocken::Runtime::load_unaligned_i64("01234567") != 3978425819141910832) { exit 17; }
my ptr $wide = Brocken::Runtime::make_box_i128($hb, 7, 9, 0);
if (Brocken::Runtime::unbox_i128_hi($wide, 0) != 9) { exit 18; }
my ptr $neg = Brocken::Runtime::make_box_i64($hb, -1);
if (Brocken::Runtime::unbox_i128_hi($neg, 0) != -1) { exit 19; }
if (Brocken::Runtime::unbox_i128_hi($neg, 1) != 0) { exit 20; }
my ptr $slots  = Brocken::Runtime::bump_alloc($hb, 16);
my ptr $out_lo = $slots;
my ptr $out_hi = Brocken::ptr_add($slots, 8);
Brocken::Runtime::shift_i128_words(7, 9, 3, 1, 0, $out_lo, $out_hi);
if (Brocken::load_i64($out_lo) != 56) { exit 21; }
if (Brocken::load_i64($out_hi) != 72) { exit 22; }
Brocken::Runtime::shift_i128_words(7, 9, 128, 1, 0, $out_lo, $out_hi);
if (Brocken::load_i64($out_lo) != 0) { exit 23; }
if (Brocken::load_i64($out_hi) != 0) { exit 24; }
if (Brocken::Runtime::str_index("abcabc", "bc", 0) != 1) { exit 25; }
if (Brocken::Runtime::str_rindex("abcabc", "bc", 5) != 4) { exit 26; }
if (Brocken::Runtime::str_rindex_end("abcabc", "bc") != 4) { exit 27; }
my ptr $arr = Brocken::Runtime::alloc_array($hb, 3, 8);
if (Brocken::Runtime::array_len($arr) != 3) { exit 28; }
Brocken::Runtime::array_set_i64($arr, 0, 7);
Brocken::Runtime::array_set_i64($arr, 1, 8);
Brocken::Runtime::array_set_i64($arr, 2, 9);
if (Brocken::Runtime::array_get_i64($arr, 1) != 8) { exit 29; }
if (Brocken::Runtime::array_pop_i64($arr) != 9) { exit 30; }
if (Brocken::Runtime::array_len($arr) != 2) { exit 31; }
if (Brocken::Runtime::array_shift_i64($arr) != 7) { exit 32; }
if (Brocken::Runtime::array_get_i64($arr, 0) != 8) { exit 33; }
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $hv = Brocken::Runtime::make_box_i64($hb, 11);
$h = Brocken::Runtime::hash_set($hb, $h, "k", $hv);
if (Brocken::Runtime::hash_capacity($h) != 8) { exit 34; }
if (Brocken::Runtime::hash_len($h) != 1) { exit 35; }
if (Brocken::ptr_cmp_eq(Brocken::Runtime::hash_bucket($h, 0), 0)) { exit 36; }
if (Brocken::Runtime::hash_find($h, "k") < 0) { exit 37; }
if (Brocken::Runtime::hash_has($h, "k") == 0) { exit 38; }
if (Brocken::Runtime::hash_has($h, "absent") != 0) { exit 39; }
if (Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "k")) != 11) { exit 40; }
exit 42;
BROCKEN
}

sub _abi_helpers {
    return qw[
        Brocken::Runtime::array_get_i64
        Brocken::Runtime::array_len
        Brocken::Runtime::array_pop_i64
        Brocken::Runtime::array_set_i64
        Brocken::Runtime::array_shift_i64
        Brocken::Runtime::hash_bucket
        Brocken::Runtime::hash_capacity
        Brocken::Runtime::hash_find
        Brocken::Runtime::hash_get
        Brocken::Runtime::hash_has
        Brocken::Runtime::hash_len
        Brocken::Runtime::load_unaligned_i64
        Brocken::Runtime::shift_i128_words
        Brocken::Runtime::str_cmp
        Brocken::Runtime::str_eq
        Brocken::Runtime::str_hash
        Brocken::Runtime::str_index
        Brocken::Runtime::str_is_incrementable
        Brocken::Runtime::str_is_numeric
        Brocken::Runtime::str_is_space
        Brocken::Runtime::str_len
        Brocken::Runtime::str_rindex
        Brocken::Runtime::str_rindex_end
        Brocken::Runtime::str_to_i64
        Brocken::Runtime::unbox_i128_hi
        Brocken::Runtime::unbox_i64
        Brocken::Runtime::unbox_ptr
    ];
}
subtest 'ABI-DCE is opt-in and restricted to the safe helper allowlist' => sub {
    is Brocken->new->output->{abi_dce},                                    0,        'ABI-DCE is off by default';
    is Brocken->new->output->{runtime_mode},                               'client', 'the default image is a client';
    is Brocken::Jenny::Codegen::normalize_output_options( {} )->{abi_dce}, 0,        'partial output hashes default ABI-DCE off';
    ok !defined Brocken->new->output->{runtime_library}, 'no shared runtime is named by default';
    my @helpers = _abi_helpers();
    my @exports = Brocken::Jenny::Codegen::default_runtime_exports()->@*;
    for my $helper (@helpers) {
        my ($short) = $helper =~ /::([^:]+)\z/;
        ok scalar( grep { $_ eq $helper } @exports ), "$short is exportable";
    }
    ok !scalar( grep { $_ eq 'Brocken::Runtime::heap_cursor' } @exports ), 'heap state is not exportable';
    my $marker = Brocken::Jenny::Codegen::runtime_abi_marker();
    is $marker,                                        'Brocken::Runtime::abi_v1', 'the published compatibility marker is v1';
    is Brocken::Jenny::Codegen::runtime_abi_version(), 1,                          'the ABI version is explicitly versioned';
    ok !scalar( grep { $_ eq $marker } @exports ),                 'the marker is not part of the narrowing allowlist';
    ok !scalar( grep {/^Brocken::Runtime::abi_v\d+\z/} @exports ), 'no versioned marker is exportable';
    my $platform = Brocken->new->platform;
    my $narrow   = Brocken::Jenny::Codegen::runtime_abi_options( { runtime_exports => [@helpers] }, $platform );
    is scalar $narrow->{runtime_exports}->@*, scalar @helpers, 'a custom export list can narrow the allowlist';
    like dies {
        Brocken::Jenny::Codegen::runtime_abi_options( { runtime_exports => ['Brocken::Runtime::heap_cursor'] }, $platform );
    }, qr/unsupported runtime export 'Brocken::Runtime::heap_cursor'/, 'the allowlist cannot be widened';
    like dies {
        Brocken::Jenny::Codegen::runtime_abi_options( { runtime_exports => ['Brocken::Runtime::i64_to_str'] }, $platform );
    }, qr/unsupported runtime export 'Brocken::Runtime::i64_to_str'/, 'nearby image-local helpers stay local';
    for my $case (
        [ 'Wasm',   'wasm32-unknown-wasi',  qr/shared runtime ABI is not supported for wasm targets/ ],
        [ 'Mach-O', 'aarch64-apple-darwin', qr/shared runtime ABI is not supported for macho targets/ ]
    ) {
        my ( $label, $triple, $expected ) = $case->@*;
        my $target = Brocken::Katsuro::Platform::parse($triple);
        like dies {
            Brocken::Jenny::Codegen::runtime_abi_options( { abi_dce => 1 }, $target );
        }, $expected, "$label rejects the shared runtime ABI";
    }
};
subtest 'ABI-DCE imports only allowlisted helpers and never mutates cached blobs' => sub {
    my $host = Brocken->new->platform;
    my $lib  = Brocken::Jenny::Codegen::default_runtime_library($host);
SKIP: {
        skip 'no ELF/PE import path on this host', 1 if !defined $lib || ( $host->format ne 'elf' && $host->format ne 'pe' );
        my $source  = _abi_source();
        my $client  = Brocken->new( output => { dce => 1, abi_dce => 1, runtime_library => $lib } );
        my $module  = $client->compile( $source, 'runtime_abi_dce.brocken' );
        my $blobs   = $client->codegen->emit_functions( $module->functions );
        my %names   = map { $_->{name} => 1 } @$blobs;
        my @imports = map {
            my $fx = $_;
            ( $fx->{library} // '' ) eq $lib ? $fx->{target} : ();
        } map { ( $_->{fixups} // [] )->@* } @$blobs;
        for my $helper ( _abi_helpers() ) {
            my ($short) = $helper =~ /::([^:]+)\z/;
            ok !$names{$helper},                          "imported $short is removed from the client image";
            ok scalar( grep { $_ eq $helper } @imports ), "$short fixup names the runtime library";
        }
        ok scalar( grep { $_ eq Brocken::Jenny::Codegen::runtime_abi_marker() } @imports ),
            'client imports the versioned marker from the runtime library';
        ok !$names{ Brocken::Jenny::Codegen::runtime_abi_marker() }, 'client does not define the marker locally';
        ok $names{_BROCKEN_ENTRY},                                   'the client entry stays local';
        ok $names{'Brocken::Runtime::_bt_anchor'},                   'the backtrace anchor stays local';
        ok $names{'Brocken::Runtime::gc_scan_class'},                'GC dispatch stays local';
        my $plain         = Brocken->new;
        my @plain_blobs   = @{ $plain->codegen->emit_functions( $plain->compile( $source, 'runtime_abi_dce.brocken' )->functions ) };
        my @plain_imports = map {
            my $fx = $_;
            ( $fx->{library} // '' ) eq $lib ? $fx->{target} : ();
        } map { ( $_->{fixups} // [] )->@* } @plain_blobs;
        for my $helper ( _abi_helpers() ) {
            my ($short) = $helper =~ /::([^:]+)\z/;
            ok scalar( grep { $_->{name} eq $helper } @plain_blobs ), "a later plain compile still has $short";
        }
        is scalar @plain_imports, 0, 'ABI-DCE does not leak import tags into cached blobs';
    }
};
subtest 'the versioned marker survives helper allowlist narrowing' => sub {
    my $host = Brocken->new->platform;
    my $lib  = Brocken::Jenny::Codegen::default_runtime_library($host);
SKIP: {
        skip 'no ELF/PE import path on this host', 1 if !defined $lib || ( $host->format ne 'elf' && $host->format ne 'pe' );
        my $client  = Brocken->new( output => { abi_dce => 1, runtime_library => $lib, runtime_exports => [] } );
        my $module  = $client->compile( 'exit 0;', 'runtime_abi_marker.brocken' );
        my $blobs   = $client->codegen->emit_functions( $module->functions );
        my @imports = map {
            my $fx = $_;
            ( $fx->{library} // '' ) eq $lib ? $fx->{target} : ();
        } map { ( $_->{fixups} // [] )->@* } @$blobs;
        for my $helper ( _abi_helpers() ) {
            my ($short) = $helper =~ /::([^:]+)\z/;
            is scalar( grep { $_ eq $helper } @imports ), 0, "narrowing away $short removes its import";
        }
        ok scalar( grep { $_ eq Brocken::Jenny::Codegen::runtime_abi_marker() } @imports ), 'the compatibility marker cannot be narrowed away';
    }
};
subtest 'an ELF client records the shared runtime in DT_NEEDED' => sub {
    my $platform        = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $libname         = 'libbrocken_runtime.so';
    my $libfile         = temp_path('brocken_runtime_elf') . '.so';
    my $exefile         = temp_path('runtime_abi_elf_client');
    my $library_brocken = Brocken->new( platform => $platform, output => { runtime_library => $libname } );
    my $exports         = $library_brocken->build_runtime_library($libfile);
    ok -e $libfile, 'cross-target shared runtime library was written';
    for my $helper ( _abi_helpers() ) {
        my ($short) = $helper =~ /::([^:]+)\z/;
        ok scalar( grep { $_ eq $helper } @$exports ), "ELF library exports $short";
    }
    ok scalar( grep { $_ eq Brocken::Jenny::Codegen::runtime_abi_marker() } @$exports ), 'ELF library exports the versioned marker';
    my $source = _abi_source();
    my $client = Brocken->new( platform => $platform, output => { dce => 1, abi_dce => 1, runtime_library => $libname } );
    my $module = $client->compile( $source, 'runtime_abi_elf.brocken' );
    my $blobs  = $client->codegen->emit_functions( $module->functions );
    $client->linker->write_executable( $exefile, $blobs, $platform );
    my @needed = _elf_needed($exefile);
    ok scalar( grep { $_ eq $libname } @needed ), 'ELF client records the runtime in DT_NEEDED';
    my @imports = map { ( $_->{fixups} // [] )->@* } @$blobs;
    ok scalar( grep { $_->{target} eq Brocken::Jenny::Codegen::runtime_abi_marker() } @imports ), 'ELF client imports the versioned marker';

    for my $helper ( _abi_helpers() ) {
        my ($short) = $helper =~ /::([^:]+)\z/;
        ok scalar( grep { $_->{target} eq $helper } @imports ), "ELF client imports $short";
    }
    my %names = map { $_->{name} => 1 } @$blobs;
    for my $helper ( _abi_helpers() ) {
        my ($short) = $helper =~ /::([^:]+)\z/;
        ok !$names{$helper}, "ELF client drops $short";
    }
};
subtest 'a shared runtime and its client form a runnable image' => sub {
    my $host = Brocken->new->platform;
SKIP: {
        skip 'native ELF/PE host needed to run a shared-runtime image', 1
            if !$host->is_native || ( $host->format ne 'elf' && $host->format ne 'pe' );
        my $suffix          = $host->format eq 'pe' ? '.dll' : '.so';
        my $libfile         = temp_path('brocken_runtime') . $suffix;
        my $exefile         = temp_path('runtime_abi_client') . ( $host->bin_ext // '' );
        my $libname         = basename($libfile);
        my $library_brocken = Brocken->new( output => { runtime_library => $libname } );
        my $exports         = $library_brocken->build_runtime_library( $libfile, filename => '(runtime library)' );
        ok -e $libfile, 'shared runtime library was written';

        for my $helper ( _abi_helpers() ) {
            my ($short) = $helper =~ /::([^:]+)\z/;
            ok scalar( grep { $_ eq $helper } @$exports ), "library exports $short";
        }
        ok scalar( grep { $_ eq Brocken::Jenny::Codegen::runtime_abi_marker() } @$exports ), 'library exports the versioned marker';
        ok !scalar( grep { /^Brocken::Runtime::abi_v\d+\z/ && $_ ne Brocken::Jenny::Codegen::runtime_abi_marker() } @$exports ),
            'library exports no stale versioned marker';
        ok !scalar( grep { $_ eq 'Brocken::Runtime::heap_cursor' } @$exports ), 'library does not export heap state';
        my $source = _abi_source();
        my $client = Brocken->new( output => { dce => 1, abi_dce => 1, runtime_library => $libname } );
        my $module = $client->compile( $source, 'runtime_abi_run.brocken' );
        my $blobs  = $client->codegen->emit_functions( $module->functions );
        $client->linker->write_executable( $exefile, $blobs, $host );
        ok -e $exefile, 'client executable was linked';
        my %names   = map { $_->{name} => 1 } @$blobs;
        my @imports = map { ( $_->{fixups} // [] )->@* } @$blobs;

        for my $helper ( _abi_helpers() ) {
            my ($short) = $helper =~ /::([^:]+)\z/;
            ok scalar( grep { $_->{target} eq $helper } @imports ), "runnable client imports $short";
            ok !$names{$helper},                                    "runnable client does not emit $short locally";
        }
        # Haiku's runtime_loader reads LIBRARY_PATH for B_LIBRARY_IMAGE; it ignores LD_LIBRARY_PATH.
        my %env =
            $host->is_haiku          ? ( LIBRARY_PATH    => dirname($libfile) )
            : $host->format eq 'elf' ? ( LD_LIBRARY_PATH => dirname($libfile) )
            : ();
        run_exec( $exefile, expected_exit => 42, env => \%env, name => 'shared-runtime client returns 42' );
    }
};
done_testing;
