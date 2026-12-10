package Test2::Tools::Brocken v0.0.1 {
    use v5.40;
    use Exporter 'import';
    use Test2::API qw[context];

    # The assertion functions are used in their function form rather than through a context object, so they land in
    # whatever context the calling test already has -- a subtest, say -- instead of opening a nested one of their own.
    use Test2::Tools::Basic   qw[fail diag skip];
    use Test2::Tools::Compare qw[is];
    use Carp                  qw[croak];
    use File::Spec;
    use File::Temp;
    use JSON::PP ();
    use POSIX    qw[WNOHANG];
    our @EXPORT_OK = qw[run_exec run_status temp_path cross_available wasm_runner wasmtime_binary node_binary wasm_platform wasm_entry_value
        wasm_validates validates executable_targets answers phys_operands];
    our %EXPORT_TAGS = ( all => [@EXPORT_OK] );
    #
    # Each call gets its own name even when callers reuse a basename. A timed-out native child can hold its image open
    # on Windows, so later cases must not try to overwrite that path; a serial suffix also leaves the harness safe to
    # use from parallel prove jobs without sharing a filename between snippets inside one process.
    sub temp_path ($basename) {
        state $TMPDIR //= File::Temp->newdir( CLEANUP => 1, TMPDIR => 1 );
        state $serial = 0;
        my $dir = $TMPDIR->dirname;
        $dir =~ s/\\/\//g;
        my ( $stem, $ext ) = $basename =~ /^(.*?)(\.[^.\/\\]*)?$/;
        $stem = 'brocken_case' unless defined $stem && length $stem;
        return $dir . '/' . $stem . '_' . ++$serial . ( $ext // '' );
    }

    # A locked image is usually released as soon as its process is reaped, but Windows can take a moment to drop the
    # last handle. Retry briefly before giving up so a timeout does not turn into a cascade of `Permission denied`
    # failures in later cases.
    sub _unlink_file ($file) {
        return 1 unless defined $file && length $file && -e $file;
        for my $attempt ( 1 .. 5 ) {
            return 1 if unlink $file;
            return 1 unless -e $file;
            select undef, undef, undef, 0.05 * $attempt;
        }
        return 0;
    }

    # Looks a binary up on PATH and returns where it was found, or nothing. The test suite carries no absolute path of
    # its own, so a missing tool leaves the caller free to skip rather than fail.
    #
    # The suffixes in PATHEXT are what `where` searches and this does not, so they are tried explicitly. Without that,
    # `wasmtime` is not found on a Windows host at all, because the file on disk is `wasmtime.exe`.
    sub _find_binary ($exe) {
        my @suffixes = ( '', ( $^O eq 'MSWin32' ? split /;/, ( $ENV{PATHEXT} // '.COM;.EXE;.BAT;.CMD' ) : () ) );
        for my $dir ( File::Spec->path ) {
            for my $suffix (@suffixes) {
                my $found = File::Spec->catfile( $dir, $exe . $suffix );
                return $found if -f $found;
            }
        }
        return undef;
    }
    sub wasmtime_binary () { state $found //= _find_binary('wasmtime') }
    sub node_binary ()     { state $found //= _find_binary('node') }

    # Which runner can execute a Wasm module here. wasmtime is preferred; node can instantiate a module without it,
    # which is enough to read the entry's return value. Nothing at all means the Wasm target cannot be exercised, and
    # the caller is expected to skip.
    sub wasm_runner () {
        return 'wasmtime' if wasmtime_binary();
        return 'node'     if node_binary();
        return undef;
    }

    sub wasm_platform () {
        require Brocken::Katsuro::Platform;
        return Brocken::Katsuro::Platform::parse('wasm32-unknown-wasi');
    }

    # Whether a linked `.wasm` is accepted by a validator, as a system() status: zero when the module is valid. Nothing
    # at all when no runner is present, so the caller can skip rather than report a module as broken.
    sub wasm_validates ($file) {
        my $runner = wasm_runner() or return undef;
        if ( $runner eq 'wasmtime' ) {
            my $null = $^O eq 'MSWin32' ? 'NUL' : '/dev/null';
            return system qq["@{[ wasmtime_binary() ]}" compile "$file" -o "$null" 2>&1];
        }
        return system( node_binary(), '-e', "const fs=require('fs');process.exit(WebAssembly.validate(fs.readFileSync('$file'))?0:1);" );
    }

    # A qemu binary and the sysroot it needs are named for the host that has them, which on a Windows host is normally
    # WSL.  Both are named through
    # the environment so the test suite carries no absolute path of its own: without them there is nothing to run a
    # foreign ELF with, and the caller is expected to skip rather than fail.
    my %QEMU = ( aarch64 => 'qemu-aarch64', riscv64 => 'qemu-riscv64', x86_64 => 'qemu-x86_64' );

    sub _wsl_path ($path) {
        return undef unless defined $path && length $path;
        $path =~ s{\\}{/}g;

        # A path that already crosses into the distribution, whether written as a share (`//wsl$/Ubuntu/...`) or as the
        # path inside it, is passed through.  A Windows path is a drive letter, and the drive is mounted under /mnt by
        # default.
        return $1                          if $path =~ m{^(//wsl\$/[^/]+(?:/.*)?)$};
        return '/' . $1                    if $path =~ m{^/(wsl\$/[^/]+/.*)$};
        return '/mnt/' . lc($1) . '/' . $2 if $path =~ m{^([A-Za-z]):/(.*)$};
        return $path;
    }

    # A path that already names a place inside the distribution is what qemu wants, but it is not something this host
    # can stat, so the check goes through the share and the two forms are kept apart.
    sub _sysroot ($platform) {
        my $sysroot = $ENV{ 'BROCKEN_SYSROOT_' . uc $platform->arch } // $ENV{BROCKEN_SYSROOT};
        return undef unless $sysroot && length $sysroot;
        if ( $^O eq 'MSWin32' && $sysroot =~ m{^/} && $sysroot !~ m{^/mnt/} ) {
            my $distro = $ENV{BROCKEN_WSL_DISTRO} // 'Ubuntu';
            return ( '\\\\wsl$\\' . $distro . $sysroot, $sysroot );
        }
        return ( _wsl_path($sysroot), _wsl_path($sysroot) );
    }

    sub cross_command ( $file, $platform, $argv ) {
        return [ $file, @$argv ] if !$platform || $platform->is_native;
        my $emu = $QEMU{ $platform->arch } or return undef;

        # A dynamically linked binary needs the target's loader, so the
        # sysroot is not optional.
        my ( $check, $sysroot ) = _sysroot($platform);
        return undef unless $check && -d $check;
        if ( $^O eq 'MSWin32' ) {

            # The executable bit does not survive the drive, and qemu refuses
            # to run a file without it.
            my $target = _wsl_path($file);
            system( 'wsl', '-e', 'chmod', '+x', $target ) if defined $target;
            return [ 'wsl', '-e', $emu, '-L', $sysroot, _wsl_path($file), @$argv ];
        }
        return [ $emu, '-L', $sysroot, $file, @$argv ];
    }

    sub cross_available ($platform) {
        return 1 if !$platform || $platform->is_native;
        my $emu = $QEMU{ $platform->arch } or return 0;
        my ($check) = _sysroot($platform);
        return 0 unless $check && -d $check;
        return $^O eq 'MSWin32' ? 1 : !!_which($emu);
    }

    sub _which ($exe) {
        return _find_binary($exe) ? 1 : 0;
    }

    # BROCKEN_TEST_TARGETS narrows the executable matrix for fast local runs. The default remains the full matrix so
    # CI and nightly runs still cover every target available on the host. Exact target tags are accepted, along with
    # the `native`, `cross`, `wasm` and `all` aliases; tags are comma- or whitespace-separated.
    sub _target_profile () {
        my $raw = $ENV{BROCKEN_TEST_TARGETS};
        return '' unless defined $raw && length $raw;
        my @tags  = grep {length} map {lc} split /[\s,]+/, $raw;
        my %known = map  { $_ => 1 } qw[
            all host native cross wasm
            aarch64-unknown-linux-gnu riscv64-unknown-linux-gnu wasm32-unknown-wasi
        ];
        for my $tag (@tags) {
            croak "BROCKEN_TEST_TARGETS: unknown target '$tag'" unless $known{$tag};
        }
        return join ',', @tags;
    }

    # Every target a snippet can be run on here: the host always, a cross target only when its emulator and sysroot are
    # present, and Wasm only when a runner for it is. A target that cannot be executed is left out rather than reported
    # as a failure, since its absence says nothing about the compiler.
    sub executable_targets () {
        state ( $cached_profile, $cached );
        my $profile = _target_profile();
        return @$cached if $cached && defined $cached_profile && $cached_profile eq $profile;
        require Brocken::Katsuro::Platform;
        my %want    = map { $_ => 1 } grep {length} split /,/, $profile;
        my $all     = !%want || $want{all};
        my @targets = ( [ 'host', undef ] );
        if ( $all || $want{cross} || $want{'aarch64-unknown-linux-gnu'} || $want{'riscv64-unknown-linux-gnu'} ) {
            for my $triple ( 'aarch64-unknown-linux-gnu', 'riscv64-unknown-linux-gnu' ) {
                my $platform = eval { Brocken::Katsuro::Platform::parse($triple) };
                push @targets, [ $triple, $platform ] if $platform && cross_available($platform);
            }
        }
        if ( $all || $want{wasm} || $want{'wasm32-unknown-wasi'} ) {
            push @targets, [ 'wasm32-unknown-wasi', wasm_platform() ] if wasm_runner();
        }
        if ( !$all && %want ) {
            @targets = grep {
                my $tag = $_->[0];
                $want{$tag}                                              ||
                    ( $want{native} && $tag eq 'host' )                  ||
                    ( $want{cross} && $tag ne 'host' && $tag !~ /wasm/ ) ||
                    ( $want{wasm} && $tag =~ /wasm/ );
            } @targets;
        }
        $cached_profile = $profile;
        $cached         = \@targets;
        return @targets;
    }

    # Runs a linked `.wasm` and returns the value `_BROCKEN_ENTRY` returned, followed by whatever the runner printed.
    # The entry returns an i64 that the test compares as a number, so it is the last line rather than the whole
    # output: a runner writes its own warnings alongside the value.
    sub wasm_entry_value ( $file, %args ) {
        my $runner = $args{runner} // wasm_runner();
        return ( undef, "no Wasm runner is available\n" ) unless $runner;
        my $memory = $args{memory} // 1024;
        my @argv   = @{ $args{args} // [] };
        my %env    = %{ $args{env}  // {} };
        local %ENV = ( %ENV, map { $_ => "$env{$_}" } keys %env );
        my $output;
        if ( $runner eq 'wasmtime' ) {

            # `--invoke` takes the heap base as a function argument, so trailing words cannot also be WASI argv. Environment
            # variables are inherited, though, which is enough for tests that only need %ENV. Callers that need argv on
            # Wasm select the Node runner, whose import object supplies it directly.
            $output = qx["@{[ wasmtime_binary() ]}" run --invoke _BROCKEN_ENTRY "$file" $memory 2>&1];
        }
        else {
            # The entry returns an i64. `process.exit` can only carry a status inside Node's safe-integer range
            # (`>= -2^53 && <= 2^53`), so a wide return value threw `ERR_OUT_OF_RANGE` and the process died as exit
            # status 1 before the number was ever delivered. Write the value through fd 1 instead, which routes the
            # whole symbol the same way `wasmtime run --invoke` prints it.
            #
            # A module that reads @ARGV/%ENV imports four WASI helpers. Supplying them here keeps `_BROCKEN_ENTRY`
            # directly callable: no `_start`, no `proc_exit`, and no loss of the returned value. The linker reserves
            # separate pointer-table and string regions above the literals, so these imports follow the real WASI
            # contract and write into the addresses the module passes them.
            my $payload = JSON::PP->new->canonical->encode( { args => \@argv, env => \%env } );
            local $ENV{BROCKEN_WASM_PROCESS_JSON} = $payload;
            local $ENV{BROCKEN_WASM_PROCESS_FILE} = $file;
            local $ENV{BROCKEN_WASM_PROCESS_HEAP} = $memory;
            my $js = <<'JS';
const fs = require('fs');
const payload = JSON.parse(process.env.BROCKEN_WASM_PROCESS_JSON);
const file = process.env.BROCKEN_WASM_PROCESS_FILE;
const heapArg = BigInt(process.env.BROCKEN_WASM_PROCESS_HEAP);
let memory = null;
let bytes = null;
let view = null;
function ensureMemory() {
    if (!bytes) { bytes = new Uint8Array(memory.buffer); view = new DataView(memory.buffer); }
}
function put32(at, value) { ensureMemory(); view.setUint32(at, value >>> 0, true); }
function encoded(parts) { return parts.map(s => Buffer.from(String(s), 'utf8')); }
function totalSize(parts) { return encoded(parts).reduce((n, b) => n + b.length + 1, 0); }
function writeTable(parts, tablePtr, bufPtr) {
    const values = encoded(parts);
    let at = bufPtr;
    ensureMemory();
    for (let i = 0; i < values.length; i++) {
        put32(tablePtr + i * 4, at);
        bytes.set(values[i], at);
        bytes[at + values[i].length] = 0;
        at += values[i].length + 1;
    }
    put32(tablePtr + parts.length * 4, 0);
    return 0;
}
function envParts() { return Object.keys(payload.env).map(k => k + '=' + payload.env[k]); }
const wasi = {
    args_sizes_get(argcPtr, sizePtr) {
        put32(argcPtr, payload.args.length);
        put32(sizePtr, totalSize(payload.args));
        return 0;
    },
    args_get(argvPtr, argvBuf) { return writeTable(payload.args, argvPtr, argvBuf); },
    environ_sizes_get(envcPtr, sizePtr) {
        const parts = envParts();
        put32(envcPtr, parts.length);
        put32(sizePtr, totalSize(parts));
        return 0;
    },
    environ_get(envpPtr, envBuf) { return writeTable(envParts(), envpPtr, envBuf); }
};
WebAssembly.instantiate(fs.readFileSync(file), { wasi_snapshot_preview1: wasi }).then(r => {
    memory = r.instance.exports.memory;
    fs.writeSync(1, String(r.instance.exports._BROCKEN_ENTRY(heapArg)) + '\n');
}).catch(e => { console.error(e); process.exit(1); });
JS
            open my $node, '-|', node_binary(), '-e', $js or do {
                $output = "could not start node: $!\n";
                return ( undef, $output );
            };
            $output = do { local $/; <$node> }
                // '';
            close $node;
        }
        my @lines = grep {/\S/} split /\n/, $output;
        return ( @lines ? $lines[-1] : '', $output );
    }

    # Compiles a snippet and asserts the value it returns, on every target that can be run here. `targets` defaults to
    # `executable_targets`, and each entry is a `[ tag, platform ]` pair, with an undefined platform meaning the host.
    # A Wasm platform is linked to a `.wasm` and run through whichever runner is available; anything else is run as a
    # native executable and compared on its exit status. `basename` names the file each target is written to.
    sub answers ( $src, $want, $name, %args ) {
        require Brocken;
        require Brocken::Jenny::Linker::Wasm;
        my @targets  = @{ $args{targets} // [ executable_targets() ] };
        my $basename = $args{basename} // 'brocken';
        my $argv     = $args{args}     // [];
        my $env      = $args{env}      // {};
        for my $target (@targets) {
            my ( $tag, $platform ) = @$target;
            my $label    = $tag eq 'host' ? $name : "$name [$tag]";
            my %new_args = ( output => $args{output} // {} );
            $new_args{platform} = $platform if $platform;
            my $brocken = Brocken->new(%new_args);
            my $module  = eval { $brocken->compile($src) };
            if ($@) { fail("$label: compile died: $@"); next }
            my $funcs = $brocken->codegen->emit_functions( $module->functions );

            # String literals live in rodata, and the linker needs that map before it writes the image. Nothing else
            # seeds it here, so a snippet that mentions a string would otherwise be linked with the constants missing
            # and read a dangling address.
            $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };

            # The module is done after codegen produced `$funcs` and rodata was read. Its IR graph is acyclic, so
            # ordinary scope exit reclaims it; no explicit teardown is needed.
            my $rodata = $module->rodata;
            if ( $platform && $platform->arch =~ /^wasm/ ) {
                my $file               = temp_path($basename) . '.wasm';
                my $linker             = Brocken::Jenny::Linker::Wasm->new;
                my $uses_process_state = $brocken->linker->uses_process_state;
                $linker->set_process_state_imports($uses_process_state);
                $linker->set_rodata($rodata) if $rodata && keys %$rodata;
                $linker->write_executable( $file, $funcs, $platform );
                my ( $got, $output ) = wasm_entry_value( $file, runner => $args{runner}, args => $argv, env => $env );
                is( $got + 0, $want, $label ) or diag($output);
                _unlink_file($file);
                next;
            }

            # The linker's platform is the one the instance was built with, not this loop's `$platform`, which is undef
            # for the host target:
            # MachO reads `->arch` and `->os` off it to pick the slice.
            my $file = temp_path($basename) . $brocken->ext;
            $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
            run_exec( $file, expected_exit => $want, platform => $platform, name => $label, args => $argv, env => $env );
        }
        return;
    }

    # Compiles a snippet for the Wasm target, links it, and asserts that the module validates. This is the check that
    # catches an operand width or a stack type the validator objects to, which is a different failure from
    # returning a wrong number: the module never runs at all. `answers` covers the running side.
    sub validates ( $src, $name, %args ) {
        require Brocken;
        require Brocken::Jenny::Linker::Wasm;
        my $platform = $args{platform} // wasm_platform();
        my $brocken  = $args{brocken}  // Brocken->new( platform => $platform );
        my $basename = $args{basename} // 'brocken';
        my $module   = eval { $brocken->compile($src) };
        if ($@) { fail("$name: compile died: $@"); return }
        my $file   = temp_path($basename) . '.wasm';
        my $linker = Brocken::Jenny::Linker::Wasm->new;
        $linker->set_process_state_imports( $brocken->linker->uses_process_state );
        my $rodata = $module->rodata;
        $linker->set_rodata($rodata) if $rodata && keys %$rodata;
        $linker->write_executable( $file, $brocken->codegen->emit_functions( $module->functions ), $platform );
    SKIP: {
            skip 'no Wasm runner is available', 1 unless wasm_runner();
            my $status = wasm_validates($file);
            is( $status, 0, $name ) or diag('the module did not validate');
        }
        _unlink_file($file);
        return;
    }

    # The physical registers named by operand `$which` of every `$opcode` instruction in a machine function, in the
    # order they appear. A test that cares which register an argument landed in reads it through here rather than
    # walking the block and instruction lists itself.
    sub phys_operands ( $mf, $opcode, $which ) {
        my @names;
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                next unless $inst->opcode eq $opcode;
                my @ops = $inst->operands->@*;
                next unless @ops > $which;
                my $op = $ops[$which];
                push @names, $op->value if $op->kind eq 'phys_reg';
            }
        }
        return @names;
    }

    # Native programs inherit stdio exactly as they did with a plain `system` call. A pipe cannot be used here: waiting
    # for a child that fills the pipe before draining it deadlocks, and Windows pipes cannot be polled with `select`.
    # On Windows a real process object also gives a positive pid for timeout handling; Perl's fork emulation reports a
    # negative pseudo-pid that cannot be signalled reliably.
    sub _win_arg ($arg) {
        my $value = "$arg";
        return $value if $value =~ /^[^\s"]+$/;
        $value                  =~ s/(\\*)"/$1$1\\"/g;
        $value                  =~ s/(\\*)$/$1$1/;
        return '"' . $value . '"';
    }

    sub _spawn_child (@exec) {
        croak "run_exec: no command to run" unless @exec;
        if ( $^O eq 'MSWin32' && eval { require Win32::Process; 1 } ) {
            my $process;
            my $command = join ' ', map { _win_arg($_) } @exec;
            my $created = Win32::Process::Create( $process, $exec[0], $command, 1, Win32::Process::NORMAL_PRIORITY_CLASS(), '.' );
            croak "run_exec: cannot start $exec[0]: $^E" unless $created;
            return { process => $process, pid => $process->GetProcessID };
        }
        my $pid = fork();
        croak "run_exec: fork failed: $!" unless defined $pid;
        if ( !$pid ) {
            exec { $exec[0] } @exec or POSIX::_exit(127);
        }
        return { pid => $pid };
    }

    # Returns the raw wait status, or undef when the deadline passes. A timed-out child is left for the caller to kill
    # and reap, so the same helper works for a normal run and for the timeout path.
    sub _wait_child ( $child, $timeout ) {
        my $deadline = time + $timeout;
        if ( $child->{process} ) {
            while ( time < $deadline ) {
                my $slice = ( $deadline - time ) * 1000;
                $slice = 100 if $slice > 100;
                if ( $child->{process}->Wait($slice) ) {
                    my $code;
                    Win32::Process::GetExitCode( $child->{process}, $code );
                    return $code << 8;
                }
            }
            return undef;
        }
        while (1) {
            my $waited = waitpid( $child->{pid}, WNOHANG );
            croak "run_exec: waitpid($child->{pid}) failed: $!" if $waited == -1;
            return $?                                           if $waited == $child->{pid};
            return undef                                        if time >= $deadline;
            select undef, undef, undef, 0.02;
        }
    }

    # On Windows, killing the launcher alone can leave qemu or `wsl -e` holding the image open. `taskkill /T` takes the
    # whole tree down; on other hosts the direct child is the process that has the file mapped. The plain kill is kept
    # as a fallback for systems without taskkill.
    sub _kill_child_tree ($pid) {
        return unless $pid && $pid > 0;
        if ( $^O eq 'MSWin32' ) {
            system("taskkill /PID $pid /T /F >NUL 2>&1");
        }
        kill 'KILL', $pid;
    }

    sub _reap_child ($child) {
        if ( $child->{process} ) {
            return $child->{process}->Wait(5000) ? 1 : 0;
        }
        my $waited = waitpid( $child->{pid}, 0 );
        return $waited == $child->{pid} ? 1 : 0;
    }

    sub run_exec ( $file, %args ) {

        # Most callers pass the path of an image that was just linked, but `$^X` can be a bare command name such as
        # `perl` on a runtime that puts no path in it. exec() searches PATH for a name without a directory separator,
        # so only a value that names a path has to exist up front.
        croak "run_exec: file '$file' not found"
            unless -e $file || ( $file !~ m{[/\\]} && _find_binary($file) );
        my $TIMEOUT  = $args{timeout} // 30;
        my $expected = $args{expected_exit};
        my $name     = $args{name} // "Run $file";
        my $platform = $args{platform};
        my $do_gdb   = $args{gdb}  // 0;
        my $keep     = $args{keep} // 0;
        my $argv     = $args{args} // [];
        my $env      = $args{env}  // {};
        local %ENV = ( %ENV, map { $_ => "$env->{$_}" } keys %$env );
        my $ctx = context();

        # A foreign target needs an emulator, and this one is not always present.  Returning nothing leaves the caller
        # free to skip; running the file directly would only report a bad-executable error that says nothing about the
        # compiler.
        my $cross = cross_command( $file, $platform, $argv );
        if ( !$cross ) {
            _unlink_file($file) unless $keep;
            $ctx->release;
            return undef;
        }
        my $cmd  = $cross;
        my @exec = @$cmd;
        my $actual;

        # The assertion is reported here, not at the end, so that a caller that returns early still gets one.  Holding
        # the context open to the end meant a subtest died inside it and the whole subtest was reported as failing with
        # no assertion of its own.
        # A child killed by a signal reports `$? & 127`, and `$? >> 8` is then 0: the harness used to call that a clean
        # `exit 0`, which let real crashes (an isolate segfaulting with SIGSEGV reported as 139) pass any test expecting
        # 0. Signal death is now always a failure in its own right.
        my $signal;
        my $timed_out = 0;
        my $run_once  = sub {
            my ( $code, $sig, $raw );
            if ($do_gdb) {
                my $gdb_out;
                if (
                    open my $fh, '-|', 'gdb', '-batch', '-nx', '-ex',
                    'run', '-ex', 'bt', '-ex', 'info registers', '-ex',
                    'x/30i $rip-10', '-ex', 'quit', '--args', @exec
                ) {
                    $gdb_out = do { local $/; <$fh> };
                    close $fh;
                }
                $raw  = $?;
                $code = $raw >> 8;
                if ( $gdb_out =~ /Inferior.*exited with code (\d+)\]/ ) {
                    $code = oct($1);
                }
                elsif ( $gdb_out =~ /Thread.*exited with code (\d+)\]/ ) {
                    $code = $1;
                }
                elsif ( $gdb_out =~ /Program received signal (\w+)/ ) {

                    # gdb reports the signal instead of an exit code, and gdb itself
                    # still exits 0, so record it separately.
                    $sig = $1;
                }
                $ctx->diag("GDB output for $name:\n$gdb_out") if length $gdb_out;
            }
            else {
                my $child  = _spawn_child(@exec);
                my $status = _wait_child( $child, $TIMEOUT );
                if ( defined $status ) {
                    $timed_out = 0;
                    $raw       = $status;
                    $code      = $raw >> 8;
                    $sig       = $raw & 127;
                }
                else {
                    $timed_out = 1;
                    $ctx->diag("run_exec timed out for $name; killing and reaping child $child->{pid}");
                    _kill_child_tree( $child->{pid} );
                    _reap_child($child);
                    $code = -1;
                    $sig  = 0;
                }
            }
            return ( $code, $sig, $raw );
        };
        my $raw;
        ( $actual, $signal, $raw ) = $run_once->();

        # Cross runners and freshly linked images occasionally stall for longer than the deadline even though the same
        # image runs immediately afterwards. Rerun once with a diagnostic before calling it a real hang; a second
        # timeout is still reported as a failure.
        if ($timed_out) {
            $ctx->diag("run_exec: $name timed out on first launch; rerunning the same image once");
            ( $actual, $signal, $raw ) = $run_once->();
        }

        # A freshly linked PE has been observed exiting 0 on its first launch even when the image is byte-identical to
        # one that immediately returns the expected nonzero code on every rerun. Patching the entry stub to `mov eax,42;
        # ret` still produced 0 on those launches, so the program never reached its own return path. This is not a
        # compiler result: rerun the exact same file once before reporting a nonzero-expected/zero-observed mismatch,
        # and keep the anomaly visible as a diagnostic. A second 0 is treated as a real failure.
        if ( defined $expected && $expected != 0 && !$signal && defined $actual && $actual == 0 ) {
            $ctx->diag("run_exec: $name returned exit code 0 on first launch (raw status \$?=$raw); rerunning the same image once");
            ( $actual, $signal, $raw ) = $run_once->();
        }
        my $mismatch = $signal || ( defined $expected && $actual != $expected );

        # The result is asserted before anything can go wrong on the way out,
        # so a test that dies afterwards still records what the run found.
        $ctx->ok( !$mismatch, $name ) if defined $expected;
        if ($mismatch) {
            my $how = $signal ? " (killed by signal $signal)" : '';
            warn "$name: expected exit code $expected, got $actual$how (raw status \$?=" . ( $raw // 'unknown' ) . ")\n";

            #            if ( -e $file ) {
            #                if ( open my $fh, '<:raw', $file ) {
            #                    my $bytes = do { local $/; <$fh> };
            #                    close $fh;
            #                    my $len = length $bytes;
            #                    for ( my $i = 0; $i < $len; $i += 16 ) {
            #                        my $chunk = substr( $bytes, $i, 16 );
            #                        my $hex   = join( ' ', map { sprintf '%02X', ord $_ } split( //, $chunk ) );
            #                        my $pad   = 16 - length($chunk);
            #                        $hex .= '   ' x $pad if $pad;
            #                        my $ascii = join( '', map { ord $_ >= 32 && ord $_ < 127 ? $_ : '.' } split( //, $chunk ) );
            #                        warn sprintf( '%08x: %-48s %s', $i, $hex, $ascii ) . "\n";
            #                    }
            #                    warn "(hex dump of $file, $len bytes)\n";
            #                }
            #                else {
            #                    warn "Cannot open $file for hex dump: $!\n";
            #                }
            #            }
        }
        unless ($keep) {
            $ctx->diag("run_exec: could not remove $file: $!") unless _unlink_file($file);
        }
        $ctx->release;
        return $actual;
    }

    # Runs a linked image and returns its raw wait status. Tests that assert on `$? >> 8` themselves use this instead
    # of a bare `system` so a freshly linked PE that returns 0 without running its entry point is launched once more
    # before the result is believed. `run_exec` asserts and cleans up; this helper only runs the image, leaves the raw
    # status in `$?`, and returns it, so `is( $? >> 8, $want, ... )` directly after the call keeps working. Passing
    # `expected_exit => 0` disables the retry, because 0 is then the answer the caller actually expects.
    sub run_status ( $file, %args ) {
        my $expected = $args{expected_exit};
        system { $file } $file;
        my $raw = $?;
        if ( !( $raw & 127 ) && !( $raw >> 8 ) && !( defined $expected && $expected == 0 ) ) {
            diag("run_status: $file returned exit code 0 on first launch (raw status \$?=$raw); rerunning the same image once");
            system { $file } $file;
            $raw = $?;
        }
        $? = $raw;
        return $raw;
    }
};
1;
