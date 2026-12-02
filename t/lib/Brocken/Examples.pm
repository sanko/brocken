package Brocken::Examples v0.0.1 {
    use v5.42;
    use Carp           qw[croak];
    use Exporter       qw[import];
    use File::Basename qw[dirname];
    use File::Spec     ();
    use File::Temp     qw[tempdir];
    use lib dirname(__FILE__) . '/..', 'lib', '../lib';
    #
    our @EXPORT_OK   = qw[example_names example_path run_example];
    our %EXPORT_TAGS = ( all => [@EXPORT_OK] );
    my %SPECS = (
        fibers => {
            file   => 'fibers.brocken',
            exit   => 0,
            stdout => join "\n",
            'main: created fiber', 'fiber: started', 'main: received yielded value', '10', 'fiber: resumed', '7', 'main: finished fiber', '7',
            'awaiter: started',    '41',             'main: awaited', '42', 'main: done'
        },
        channels => {
            file   => 'channels.brocken',
            exit   => 0,
            stdout => join "\n",
            'queue: first', '11', 'queue: second', '22', 'slot: accepted', '1', 'slot: refused', '0', 'slot: value', '7', 'channels: closed'
        },
        ffi      => { file => 'ffi.brocken', exit => 0, stdout => join "\n", 'libc: abs(-142) == 142' },
        isolates => {
            file   => 'isolates.bkn',
            exit   => 0,
            stdout => join "\n",
            'isolates: started two workers', 'isolates: square result', '36', 'isolates: bump result', '141'
        },
        isolate_channels => {
            file   => 'isolate_channels.bkn',
            exit   => 0,
            stdout => join "\n",
            'channels: started two workers', 'channels: joined workers', '0', 'channels: received from workers', '56', 'channels: closed'
        },
        work_stealing => {
            file   => 'work_stealing.bkn',
            exit   => 0,
            stdout => join "\n",
            'work stealing: started two workers', 'work stealing: joined workers', '91', '294', 'work stealing: total', '385'
        }
    );

    sub example_names () {
        return sort keys %SPECS;
    }

    sub example_path ($name) {
        my $spec = $SPECS{$name} or croak "unknown example '$name'";
        my $dir  = File::Spec->catdir( dirname(__FILE__), '..', '..', '60000_examples', 'ex' );
        return File::Spec->catfile( $dir, $spec->{file} );
    }

    # Compiles one example exactly as `bkn build` does, links it into a temporary directory, and runs it with inherited
    # stderr. Only stdout is read, so a diagnostic written by the child is still visible to the caller.
    sub run_example ( $name, %args ) {
        my $spec = $SPECS{$name} or croak "unknown example '$name'";
        my $path = example_path($name);
        open my $source_fh, '<:raw', $path or croak "cannot read $path: $!";
        my $source = do { local $/; <$source_fh> };
        close $source_fh;
        require Brocken;
        my $brocken = $args{brocken} // Brocken->new();
        my $module  = $brocken->compile( $source, $path );
        my $funcs   = $brocken->codegen->emit_functions( $module->functions );

        if ( $module->rodata && keys %{ $module->rodata } ) {
            $brocken->linker->set_rodata( $module->rodata );
        }
        my $dir  = './';                                                 #tempdir( 'brocken-example-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
        my $file = File::Spec->catfile( $dir, $name . $brocken->ext );
        $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
        open my $run, '-|', $file or croak "cannot run $file: $!";
        my $stdout = do { local $/; <$run> };
        close $run;
        my $raw = $?;
        $stdout //= '';
        $stdout =~ s/\r\n/\n/g;
        $stdout =~ s/\n\z//;
        return {
            name            => $name,
            exe             => $file,
            file            => $path,
            exit            => $raw >> 8,
            signal          => $raw & 127,
            stdout          => $stdout,
            expected_exit   => $spec->{exit},
            expected_stdout => $spec->{stdout}
        };
    }
};
#
1;
