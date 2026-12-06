use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Fuzz v0.0.1 {
    use Time::HiRes qw[time];
    use File::Copy;

    # Utility subroutines callable as Brocken::Fuzz::encode_case_id(...)
    # without instantiating a Fuzz object. General-profile IDs keep the original ten-byte layout; a non-default profile
    # appends one profile byte so a reported ID always replays the program that produced the failure.
    my %PROFILE_ID   = ( general => 0, eh => 1, wide => 2 );
    my @PROFILE_NAME = qw[general eh wide];

    sub encode_case_id ( $seed, $case_num, $max_ops, $max_vars, $profile = 'general' ) {
        my $id     = $PROFILE_ID{$profile} // die "Unknown fuzz profile '$profile'";
        my $packed = pack 'V V C C', $seed, $case_num, $max_ops, $max_vars;
        $packed .= pack 'C', $id if $id;
        return unpack 'H*', $packed;
    }

    sub decode_case_id ($id) {
        my $packed = pack 'H*', $id;
        return ( unpack( 'V V C C', $packed ), 'general' ) if length($packed) == 10;
        my ( $seed, $case_num, $max_ops, $max_vars, $profile_id ) = unpack 'V V C C C', $packed;
        die "Unsupported fuzz case id length " . length($packed) unless length($packed) == 11;
        my $profile = $PROFILE_NAME[$profile_id] // die "Unknown fuzz profile id $profile_id";
        return ( $seed, $case_num, $max_ops, $max_vars, $profile );
    }

    # Quote a string for diagnostic display (non-printable chars as \xNN).
    sub _dquot ($s) {
        $s =~ s/\\/\\\\/g;
        $s =~ s/"/\\"/g;
        $s =~ s/\n/\\n/g;
        $s =~ s/\r/\\r/g;
        $s =~ s/\t/\\t/g;
        $s =~ s/([^\x20-\x7E])/ sprintf "\\x%02x", ord($1) /ge;
        return qq{"$s"};
    }

    # -------------------------------------------------------------------------
    # Failure signatures and source minimization helpers.
    #
    # A fuzz case is "the same bug" after rewriting when its status, the stable shape of its reason, and both the
    # expected and observed result fields are unchanged. The unstable parts of the reason -- constants, quoted strings,
    # source variable names, source locations, and paths -- are erased. The expected and observed fields are kept
    # exactly: without the expected side, the reducer could change the oracle's own expectation while keeping the same
    # observed value and return a "reproducer" that no longer exercises the original disagreement. The status is never
    # erased, so a compile failure cannot be silently accepted as an exec failure.
    sub _failure_signature ( $result, $source = undef ) {
        my $status = $result->{status} // 'unknown';
        my $reason = $result->{reason} // '';
        $reason =~ s/\s+/ /g;

        # Compiler/runtime locations carry line numbers and machine-specific paths; neither is part of the bug.
        $reason =~ s/ at \S+ line \d+(?:, col \d+)?\.?//g;

        # Quoted payloads vary with generated literals and string constants.
        $reason =~ s/"(?:\\.|[^"\\])*"/"S"/g;
        $reason =~ s/'(?:\\.|[^'\\])*'/'S'/g;

        # Generated variable names encode the random case, not the failure class.
        $reason =~ s/\$\w+/\$V/g;
        $reason =~ s/\@\w+/\@A/g;
        $reason =~ s/%\w+/%H/g;

        # Constants are deliberately collapsed last so normalized line numbers above do not interfere.
        $reason =~ s/0[xX][0-9A-Fa-f]+/N/g;
        $reason =~ s/-?\b\d+(?:\.\d+)?\b/N/g;
        $reason =~ s/\A\s+|\s+\z//g;
        my $signature = "$status|$reason";
        for my $field (qw[expected exp_stdout exp_stderr got got_stdout got_stderr]) {
            next unless defined $result->{$field};
            my $value = "$result->{$field}";
            $value =~ s/\s+/ /g;
            $signature .= '|' . $field . '=' . _dquot($value);
        }
        $signature .= '|anchor=' . _source_anchor($source) if defined $source;
        return $signature;
    }

    # Observable statements that a minimized program must keep. `exit`/`return` carry their expression: a reducer that
    # kept only the keyword could replace `exit $wrong_value;` with `exit 0;`, preserving the observed exit code while
    # destroying the very mismatch being reduced. Output producers keep just the keyword because exp_stdout/exp_stderr
    # already pin their payloads, and simplifying a `say($big_expr)` to `say("S")` is useful.
    sub _source_anchor ($source) {
        my @observable;
        for my $line ( $source =~ /[^\n]*\n|[^\n]+\z/g ) {
            next unless $line =~ /\A\s*\b(exit|return|say|print|die|warn|throw)\b(.*)/s;
            my ( $kind, $rest ) = ( $1, $2 );
            $rest =~ s/\s+/ /g;
            $rest =~ s/\s*;?\s*\z//;
            push @observable, ( $kind eq 'exit' || $kind eq 'return' ) ? "$kind $rest" : $kind;
        }
        return join ',', @observable;
    }

    # Split source into removable chunks. Simple statements are one chunk each. A line that opens a brace starts a
    # chunk that continues until the brace balance returns to zero, so a whole sub/try/if body is removed atomically.
    # String literals are stripped before counting braces so braces inside strings do not confuse the balance.
    sub _source_chunks ($source) {
        my @lines = $source =~ /[^\n]*\n|[^\n]+\z/g;
        my @chunks;
        my $buffer = '';
        my $depth  = 0;
        for my $line (@lines) {
            ( my $code = $line ) =~ s/'(?:\\.|[^'\\])*'//g;
            $code =~ s/"(?:\\.|[^"\\])*"//g;
            my $open  = () = $code =~ /\{/g;
            my $close = () = $code =~ /\}/g;
            $depth += $open - $close;
            $buffer .= $line;
            if ( $depth <= 0 ) {
                push @chunks, $buffer;
                $buffer = '';
                $depth  = 0;
            }
        }
        push @chunks, $buffer if length $buffer;
        return @chunks;
    }

    # Candidate rewrites that replace one assignment's right-hand side with 0. This is deliberately syntactic: the
    # fuzz generator emits simple `lhs = expr;` statements, and a failed candidate is simply rejected by the acceptor.
    # The negative lookarounds keep `==`, `+=`, `<=`, and friends from being mistaken for plain assignment.
    sub _assignment_variants ($source) {
        my @lines = $source =~ /[^\n]*\n|[^\n]+\z/g;
        my @candidates;

        # Match a plain assignment whose left side ends in a scalar/array/hash lvalue. The lookarounds reject `==`,
        # `+=`, `<=`, and similar operators without needing to know the full declaration grammar.
        my $pattern = qr/\A(.*[\$\@\%]\w+(?:\[[^\]]*\]|\{[^}]*\})?\s*)(?<![<>=!+*\/%&|^])=(?!=)\s*([^;]*)(;.*\z)/s;
        for my $i ( 0 .. $#lines ) {
            next unless $lines[$i] =~ $pattern;
            my ( $head, $rhs, $tail ) = ( $1, $2, $3 );
            next if $rhs =~ /\A\s*\z/;
            my @copy = @lines;
            $copy[$i] = $head . '= 0' . $tail;
            push @candidates, join '', @copy;
            last if @candidates >= 100;
        }
        return @candidates;
    }

    # Candidate rewrites that replace one numeric or string literal with the smallest useful value. Numeric literals
    # become 0 and then 1; string literals become the empty string of the same quote style. Identifiers are skipped by
    # requiring that a numeric literal not be adjacent to word characters or `$`.
    sub _literal_variants ($source) {
        my @lines = $source =~ /[^\n]*\n|[^\n]+\z/g;
        my @candidates;
        for my $i ( 0 .. $#lines ) {
            my @matches;
            while ( $lines[$i] =~ /(?<![\w\$])(-?\d+(?:\.\d+)?)(?![\w])/g ) {
                push @matches, [ $-[1], $+[1] - $-[1], 'num' ];
            }
            while ( $lines[$i] =~ /("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')/g ) {
                push @matches, [ $-[1], $+[1] - $-[1], 'str', substr( $1, 0, 1 ) ];
            }
            @matches = sort { $a->[0] <=> $b->[0] } @matches;
            for my $m (@matches) {
                my @replacements = $m->[2] eq 'num' ? ( '0', '1' ) : ( $m->[3] eq '"' ? '""' : "''" );
                for my $replacement (@replacements) {
                    my @copy = @lines;
                    substr( $copy[$i], $m->[0], $m->[1], $replacement );
                    push @candidates, join '', @copy;
                    last if @candidates >= 200;
                }
                last if @candidates >= 200;
            }
            last if @candidates >= 200;
        }
        return @candidates;
    }

    # Flag set when simulation encounters a fatal error (div-by-zero) that would crash the real program.  Checked in
    # generate_program to set expected=255 for programs that will crash.
    my $expect_crash = 0;

    # Flag set when simulation detects division by zero.  The runtime now
    # handles this uniformly: err_code=4 and the function returns 0.
    my $div_zero_hit = 0;

    # Raw values last written into declared-`bool` slots, keyed by the simulation's type hash. The compiler promotes a
    # bool for the whole function when any later assignment needs a wider value, so an earlier array/field/call read
    # keeps its full value. The oracle learns about that promotion only when it reaches the later assignment; keeping
    # the raw write lets it restore the value the compiler would have stored all along.
    my %bool_raw_store;

    # Bool variables the compiler will promote somewhere in the function. A second generation pass starts with these
    # slots already boxed so earlier unknown-source writes keep their full value, matching whole-function promotion.
    my $force_promote = {};

    # Number of seeded rand() draws consumed by generation. A second generation pass can start from the same point,
    # then the stream is restored to the first pass's end so replaying case N never changes case N+1.
    my $rand_calls = 0;
    field $seed         : param = undef;
    field $profile      : param = 'general';
    field $bail_on_fail : param = 0;
    field $brocken      : reader;
    field $codegen      : reader;
    field $linker       : reader;
    field $host         : reader;
    field $host_str     : reader;
    field $tmpdir       : reader;
    field $ext          : reader;
    ADJUST {
        die "Unknown fuzz profile '$profile'" unless exists $PROFILE_ID{$profile};
        $seed //= int( rand(2147483647) );
        require Brocken;
        my $b = Brocken->new();
        $brocken  = $b;
        $codegen  = $b->codegen;
        $linker   = $b->linker;
        $host     = $b->platform;
        $host_str = ref( $b->platform ) ? $b->platform->friendly : $b->platform;
        $tmpdir   = $b->tmpdir;
        $tmpdir =~ tr{/}{\\} if $^O eq 'MSWin32';
        $ext = $b->ext;
        srand($seed);
    }
    method seed()    { return $seed }
    method profile() { return $profile }

    # All generator randomness goes through here so a generation pass can be replayed from a saved draw count.
    method _rand( $max = undef ) {
        ++$rand_calls;
        return defined $max ? rand($max) : rand();
    }
    method _rand_call_count() { return $rand_calls }

    method _restore_rand_state($calls) {
        srand($seed);
        $rand_calls = 0;
        $self->_rand() for 1 .. $calls;
        die "rand replay landed on $rand_calls draws, expected $calls" if $rand_calls != $calls;
    }

    # Encode a (seed, case_num, max_ops, max_vars) tuple into a compact reversible hex string for use as a
    # single-argument case identifier.
    method fuzz( $count = 100, $max_ops = 20, $max_vars = 5 ) {
        srand( $self->seed );
        $rand_calls = 0;
        my @results;
        for my $i ( 1 .. $count ) {
            my $program = $self->generate_program( $max_ops, $max_vars );
            my $result  = $self->test_program($program);
            my $case_id = encode_case_id( $seed, $i, $max_ops, $max_vars, $profile );
            $result->{case_num} = $i;
            $result->{max_ops}  = $max_ops;
            $result->{max_vars} = $max_vars;
            $result->{case_id}  = $case_id;
            push @results, $result;

            if ( $result->{status} ne 'pass' ) {
                my $host = $result->{host} // '(unknown)';
                my $msg  = sprintf "Fuzz #%d FAILED (id=%s, seed=%d, case=%d, max_ops=%d, max_vars=%d, host=%s): %s\n  Source:\n%s\n", $i, $case_id,
                    $seed, $i, $max_ops, $max_vars, $host, $result->{reason}, $result->{source};
                if ($bail_on_fail) {
                    die $msg;
                }
                warn $msg;
            }
            $self->log_progress( $i, $count, $result );
        }
        return \@results;
    }

    method fuzz_until_time( $time_limit_sec = 300, $max_ops = 20, $max_vars = 5 ) {
        srand( $self->seed );
        $rand_calls = 0;
        my $start    = time;
        my $i        = 0;
        my $n_pass   = 0;
        my $n_fail   = 0;
        my $progress = 0;
        while (1) {
            $i++;
            my $program = $self->generate_program( $max_ops, $max_vars );
            my $result  = $self->test_program($program);
            if ( $result->{status} eq 'pass' ) {
                $n_pass++;
            }
            else {
                $n_fail++;
                my $host    = $result->{host} // '(unknown)';
                my $case_id = encode_case_id( $seed, $i, $max_ops, $max_vars, $profile );
                my $msg = sprintf "Fuzz #%d FAILED (id=%s, seed=%d, case=%d, max_ops=%d, max_vars=%d, host=%s): %s\n  Source:\n%s\n", $i, $case_id,
                    $seed, $i, $max_ops, $max_vars, $host, $result->{reason}, $result->{source};
                if ($bail_on_fail) {
                    warn sprintf "Stopped after %d iterations (%d pass, 1 fail) in %.0fs\n", $i, $n_pass, time - $start;
                    die $msg;
                }
                warn $msg;
            }
            my $elapsed      = time - $start;
            my $new_progress = int( $elapsed / 30 );
            if ( $new_progress > $progress ) {
                $progress = $new_progress;
                warn sprintf "Progress: %d iterations (%d pass, %d fail) in %.0fs\n", $i, $n_pass, $n_fail, $elapsed;
            }
            last if $elapsed >= $time_limit_sec;
        }
        my $elapsed = time - $start;
        warn sprintf "Fuzzing complete: %d iterations (%d pass, %d fail) in %.1fs (%.1f iters/sec)\n", $i, $n_pass, $n_fail, $elapsed, $i / $elapsed;
        return [];
    }

    # Run a single specific fuzz case by index.  Reseeds srand to guarantee deterministic output regardless of other
    # objects or intervening calls to rand().  Any (seed, case_num, max_ops, max_vars) tuple always produces the same
    # program, in any process or session.
    method run_case( $case_num, $max_ops = 20, $max_vars = 5 ) {
        srand( $self->seed );
        $rand_calls = 0;
        my $program;
        for my $i ( 1 .. $case_num ) {
            $program = $self->generate_program( $max_ops, $max_vars );
        }
        my $result = $self->test_program($program);
        $result->{case_num} = $case_num;
        $result->{max_ops}  = $max_ops;
        $result->{max_vars} = $max_vars;
        $result->{case_id}  = encode_case_id( $self->seed, $case_num, $max_ops, $max_vars, $profile );
        return $result;
    }

    # Delta-debugging engine. This method knows nothing about Brocken programs: $accept is a predicate that receives a
    # candidate source string and returns true when the candidate still reproduces the bug. Keeping the engine generic
    # makes the reduction passes easy to unit-test without compiling anything.
    #
    # Each round runs three passes, restarting a pass whenever a rewrite succeeds:
    #   1. delete syntactic chunks (statements and whole brace-delimited bodies),
    #   2. replace one assignment RHS with 0,
    #   3. replace one literal with 0/1/empty string.
    # A round is repeated while any pass made progress. The seen-set and test cap make the search deterministic and
    # bounded; fuzz programs are small, so this greedy strategy is enough and avoids the quadratic partition dumps of
    # textbook ddmin.
    method _minimize_source ( $source, $accept, %opts ) {
        my $max_tests  = $opts{max_tests}  // 500;
        my $max_rounds = $opts{max_rounds} // 20;
        my $current    = $source;
        my $tests      = 0;
        my $rounds     = 0;
        my %seen       = ( $source => 1 );
        my $try        = sub ($candidate) {
            return 0 if $candidate eq $current;
            return 0 if $seen{$candidate}++;
            return 0 if $tests >= $max_tests;
            $tests++;
            return 0 unless $accept->($candidate);
            $current = $candidate;
            return 1;
        };
        while ( $rounds < $max_rounds ) {
            $rounds++;
            my $changed = 0;
        CHUNK: while (1) {
                my @chunks  = _source_chunks($current);
                my $deleted = 0;
                for my $i ( 0 .. $#chunks ) {
                    my @remaining = @chunks;
                    splice @remaining, $i, 1;
                    if ( $try->( join '', @remaining ) ) {
                        $deleted = 1;
                        last;
                    }
                }
                last CHUNK unless $deleted;
                $changed = 1;
            }
            for my $candidate ( _assignment_variants($current) ) {
                if ( $try->($candidate) ) { $changed = 1; last }
            }
            for my $candidate ( _literal_variants($current) ) {
                if ( $try->($candidate) ) { $changed = 1; last }
            }
            last unless $changed;
        }
        return { source => $current, tests => $tests, rounds => $rounds };
    }

    # Public entry point for minimizing one failing program. The original expected value and all other program options
    # are reused for every candidate, so only the source changes. A candidate is accepted only when it still fails and
    # its failure signature matches the baseline; passing cases and different failure classes are rejected.
    method minimize ( $program, %opts ) {
        my $source   = $program->{source} // die "minimize() requires a source program\n";
        my %original = %$program;
        my $baseline = $self->test_program( \%original );

        # A passing program is already minimal for our purposes. Returning a no-op result keeps the CLI contract from
        # docs/fuzzing.md (passing case exits 0) without forcing callers to catch an exception.
        if ( $baseline->{status} eq 'pass' ) {
            return {
                source    => $source,
                case_id   => $program->{case_id},
                signature => _failure_signature( $baseline, $source ),
                tests     => 0,
                rounds    => 0,
                baseline  => $baseline,
                result    => $baseline
            };
        }
        my $anchor    = _source_anchor($source);
        my $signature = $opts{signature} // _failure_signature( $baseline, $source );
        my $last      = $baseline;
        my $accept    = sub ($candidate_source) {

            # A candidate must keep the same observable statements. Without this, a wrong-exit-code case whose observed
            # code is 0 reduces to an empty program, which exits 0 for an unrelated reason.
            return 0 unless _source_anchor($candidate_source) eq $anchor;
            my %candidate = ( %original, source => $candidate_source );
            my $result    = $self->test_program( \%candidate );
            return 0 if $result->{status} eq 'pass';
            return 0 unless _failure_signature( $result, $candidate_source ) eq $signature;
            $last = $result;
            return 1;
        };
        my $reduced = $self->_minimize_source( $source, $accept, max_tests => $opts{max_tests} // 500, max_rounds => $opts{max_rounds} // 20 );
        return {
            source    => $reduced->{source},
            case_id   => $program->{case_id},
            signature => $signature,
            tests     => $reduced->{tests},
            rounds    => $reduced->{rounds},
            baseline  => $baseline,
            result    => $last
        };
    }

    method log_progress( $i, $count, $result ) {
        return;
    }

    # Generate a random Brocken program with typed variables.
    # May include sub declarations, inter-procedural calls (Phase F2), arrays (Phase F3a), and class instances (Phase
    # F3b).
    #
    # The lowerer decides `bool` promotions from the whole function body, but the oracle first learns about a promotion
    # when it simulates the widening assignment. A late discovery leaves earlier array/field/call reads clamped to one
    # bit even though the compiler stored them in a box from the declaration onward. Generate once to discover the set,
    # then replay with those slots already promoted. Promoting a slot can itself change the generated source (and thus
    # the promotion set), so repeat until the set is a fixed point. Every replay starts from the saved rand() position,
    # and the global stream is restored to the first pass's end so the next case keeps its original source.
    method generate_program( $max_ops = 15, $max_vars = 5 ) {
        $force_promote = {};
        my $start_draws = $rand_calls;
        my $candidate   = $self->_generate_program_once( $max_ops, $max_vars );
        return $candidate if $profile ne 'general';
        my $after_first = $rand_calls;
        my %state;
        for ( 1 .. 6 ) {
            my $promoted = $self->_detect_promotions( $candidate->{source} );
            my $same     = keys(%$promoted) == keys(%state) && !grep { !$promoted->{$_} } sort keys %state;
            last if $same;
            %state         = %$promoted;
            $force_promote = \%state;
            $self->_restore_rand_state($start_draws);
            $candidate = $self->_generate_program_once( $max_ops, $max_vars );
        }
        $force_promote = {};
        $self->_restore_rand_state($after_first);
        return $candidate;
    }

    # Parse the generated source and ask the lowerer's own promotion scan which declared `bool` slots will be boxed for
    # the whole function. Parsing cannot shift the seeded stream, so this is safe between the two generation passes.
    method _detect_promotions($source) {
        require Brocken::Katsuro::Lowerer;
        my $ast = eval { $self->brocken->parse( $source, '(fuzz-promotions)' ) };
        return {} if $@ || !$ast;
        my $lowerer = eval { Brocken::Katsuro::Lowerer->new() };
        return {} if $@ || !$lowerer;
        my $promoted = eval { $lowerer->_scan_promotions( $ast, {} ) };
        return {} if $@ || !$promoted;
        return { map { $_ => 1 } sort keys %$promoted };
    }

    method _generate_program_once( $max_ops = 15, $max_vars = 5 ) {
        $expect_crash   = 0;
        $div_zero_hit   = 0;
        %bool_raw_store = ();
        return $self->generate_wide_stringify_program( $max_ops, $max_vars ) if $profile eq 'wide';
        return $self->generate_eh_program( $max_ops, $max_vars )             if $profile eq 'eh';
        my $vars      = {};
        my $var_types = {};
        my @stmts;
        my $n_vars = $self->_rand_int($max_vars) + 1;

        # Array tracking: name => [elem0, elem1, ...]
        my $arrays = {};

        # Class definitions: ClassName => { fields => [{name, bits, signed}] }
        my $classes = {};

        # Instance tracking: var_name => { class => Name, fields => { field => val } }
        my $instances = {};

        # Optionally generate class declarations (0-1)
        my @class_names;
        my @class_pool = qw[Point Counter Box Vec Item];
        my $n_classes  = $self->_rand_int(2);              # 0-1 classes
        for my $ci ( 1 .. $n_classes ) {
            my $cdecl = $self->_gen_class_decl( \@class_pool );
            next unless $cdecl;
            push @stmts, $cdecl->{code};
            $classes->{ $cdecl->{name} } = $cdecl->{meta};
            push @class_names, $cdecl->{name};
        }

        # Optionally generate array declarations (0-1)
        my @arr_names;
        my $n_arrs = $self->_rand_int(2);                  # 0-1 arrays
        for my $ai ( 1 .. $n_arrs ) {
            my $aname = 'arr' . $ai;
            my $size  = $self->_rand_int(3) + 2;           # 2-4 elements
            my @elems;
            for my $ei ( 0 .. $size - 1 ) {
                push @elems, $self->_rand_i64_val() & 0xFF;
            }
            $arrays->{$aname} = \@elems;
            my $init_list = join ', ', @elems;
            push @stmts, "my [i64; $size] \@$aname;";
            for my $ei ( 0 .. $size - 1 ) {
                push @stmts, "\@$aname\[$ei\] = $elems[$ei];";
            }
            push @arr_names, $aname;
        }

        # Declare variables with random types and initial values
        my @var_names;
        for my $vi ( 1 .. $n_vars ) {
            my $name = 'v' . $vi;
            push @var_names, $name;
            my ( $bits, $signed ) = $self->_rand_type();
            my $init_val = $self->_rand_typed_val( $bits, $signed );
            my $keyword  = $self->_type_keyword( $bits, $signed );
            my $fmt      = $self->_fmt_val( $init_val, $bits, $signed );
            push @stmts, "my $keyword \$$name = $fmt;";

            # The source still declares `bool`; the compiler widens that slot for the entire function. Model the same
            # thing here so an early array/field/call read keeps its full value instead of being clamped to one bit.
            if ( $force_promote->{$name} ) {
                $var_types->{$name} = { bits => 64, signed => 1, kind => 'Any', promoted => 1 };
                $vars->{$name}      = $self->_clamp_to_type( $init_val, 64, 1 );
            }
            else {
                $var_types->{$name} = { bits => $bits, signed => $signed };
                $vars->{$name}      = $init_val;
            }
        }

        # Dedicated managed-container values. These are deliberately kept out of @var_names/@var_types: the numeric
        # generators only know about machine-width slots, while boxed values are exercised through say and literal
        # reassignment so the oracle stays exact.
        my $boxed = {};
        my @boxed_names;
        my @str_pool = qw[hello world foo bar baz test ok hi yo];
        my $n_boxed  = $self->_rand_int(2);                         # 0-2 boxed values
        for my $bi ( 1 .. $n_boxed ) {
            my $name = 'b' . $bi;
            if ( $self->_rand_int(1) ) {
                my $val  = $self->_rand_i64_val();
                my $code = "my Int \$$name = $val;";
                push @stmts, $code;
                $boxed->{$name} = { kind => 'int', value => $val };
            }
            else {
                my $val  = $str_pool[ $self->_rand_int($#str_pool) ];
                my $code = "my String \$$name = \"$val\";";
                push @stmts, $code;
                $boxed->{$name} = { kind => 'string', value => $val };
            }
            push @boxed_names, $name;
        }

        # Optionally generate sub definitions (0-3)
        my @subs_meta;
        my $n_subs = $self->_rand_int(3);
        my %used_sub_names;
        for my $si ( 1 .. $n_subs ) {
            my $sub = $self->_gen_sub_decl( \%used_sub_names );
            next unless $sub && $sub->{code};
            push @subs_meta, $sub;
        }

        # Optionally construct class instances (0-2)
        my @instance_names;
        for my $ci ( 1 .. scalar(@class_names) ) {
            last if $self->_rand_int(3) == 0;    # 50% chance per class
            my $cname  = $class_names[ $ci - 1 ];
            my $meta   = $classes->{$cname};
            my $ivname = 'obj' . $ci;
            my $cdecl  = $self->_gen_class_construct( $cname, $meta, $vars, $var_types, \@var_names, $ivname );
            next unless $cdecl;
            push @stmts, $cdecl->{code};
            $instances->{$ivname} = $cdecl->{instance};
            push @instance_names, $ivname;
        }

        # Generate random operations (with call, array, class, and say support)
        my $n_ops           = $self->_rand_int($max_ops) + 1;
        my $expected_stdout = '';
        for my $oi ( 1 .. $n_ops ) {
            my $stmt = $self->_random_stmt(
                $vars,       $var_types, \@var_names,      $oi == $n_ops, \@subs_meta, $arrays,
                \@arr_names, $instances, \@instance_names, $boxed,        \@boxed_names
            );
            push @stmts, $stmt->{code} if $stmt->{code};
            $expected_stdout .= $stmt->{expected_output} if $stmt->{expected_output};

            # Division by zero exits the process in Brocken. Anything the oracle would generate after this point is
            # unreachable, so stop before it can add expected stdout for a `say` the program never reaches.
            last if $div_zero_hit;
        }
        my $result_var = $var_names[ $self->_rand_int($#var_names) ];
        if ( $var_types->{$result_var}{signed} eq 'f' ) {
            push @stmts, "my i64 \$__r0 = \$$result_var;";
            push @stmts, "exit \$__r0;";
        }
        else {
            push @stmts, "exit \$$result_var;";
        }

        # Compute whether we need 'brocken_native_types' for 128-bit types.
        # Check both top-level vars and sub body/param types.
        my $uses_big = scalar( grep { $var_types->{$_}{bits} >= 128 } sort keys $var_types->%* );
        if ( !$uses_big ) {
            for my $sub (@subs_meta) {
                if ( $sub->{return_type}{bits} >= 128 ) { $uses_big = 1; last }
                for my $p ( $sub->{params}->@* ) {
                    if ( $p->{bits} >= 128 ) { $uses_big = 1; last }
                }
                last if $uses_big;
                for my $v ( values $sub->{body_var_types}->%* ) {
                    if ( $v->{bits} >= 128 ) { $uses_big = 1; last }
                }
                last if $uses_big;
            }
        }
        my $header   = $uses_big ? q{use feature 'brocken_native_types';} . "\n" : '';
        my $sub_code = join "\n\n", map { $_->{code} } @subs_meta;
        my $source   = $header . ( $sub_code ? "$sub_code\n\n" : '' ) . join "\n", @stmts;
        my $expected = $div_zero_hit ? 0 : $expect_crash ? 255 : $self->_exit_low_byte( $vars->{$result_var}, $var_types->{$result_var} );
        my $prog     = { source => $source, expected => $expected, vars => $vars, subs => \@subs_meta };
        $prog->{expected_stdout} = $expected_stdout if length $expected_stdout;
        return $prog;
    }

    # Exception-focused profile. These programs are deliberately small but exercise the paths the table-driven
    # unwinder will take over from SJLJ: nested protected regions, callee throws, string payloads, finally blocks,
    # non-local loop exits that must pop handlers, and uncaught die. Wasm has no SJLJ path, so
    # unsupported hosts still get a valid (EH-free) program rather than a false compile failure.
    method generate_eh_program( $max_ops = 20, $max_vars = 5 ) {
        my $limit = 2 + $self->_rand_int( $max_ops > 8 ? 8 : $max_ops );
        unless ( $self->host->is_native && !$self->host->is_wasm ) {
            my $v = $self->_rand_int(200);
            return { source => "exit $v;", expected => $v };
        }
        my $variant = $self->_rand_int(7);
        if ( $variant == 0 ) {
            my $a   = 10 + $self->_rand_int(40);
            my $b   = $self->_rand_int(40);
            my $c   = 1 + $self->_rand_int(50);
            my $d   = 1 + $self->_rand_int(20);
            my $src = <<"BROCKEN";
my i64 \$r = $a;
try {
    if (\$r > $b) { throw \$r; }
    \$r = $c;
}
catch (\$e) {
    \$r = \$e + $d;
}
exit \$r;
BROCKEN
            my $expected = $a > $b ? $a + $d : $c;
            return { source => $src, expected => $expected };
        }
        if ( $variant == 1 ) {
            my $a   = 5 + $self->_rand_int(30);
            my $b   = $self->_rand_int(30);
            my $c   = 1 + $self->_rand_int(30);
            my $d   = 1 + $self->_rand_int(20);
            my $e   = 1 + $self->_rand_int(20);
            my $f   = 40 + $self->_rand_int(40);
            my $g   = 1 + $self->_rand_int(20);
            my $src = <<"BROCKEN";
my i64 \$r = $a;
try {
    try {
        if (\$r == $b) { throw \$r; }
        \$r = $c;
    }
    catch (\$inner) {
        \$r = \$inner + $d;
    }
    \$r = \$r + $e;
}
catch (\$outer) {
    \$r = $f;
}
finally {
    \$r = \$r + $g;
}
exit \$r;
BROCKEN
            my $expected = ( $a == $b ? $a + $d : $c ) + $e + $g;
            return { source => $src, expected => $expected };
        }
        if ( $variant == 2 ) {
            my $a   = 1 + $self->_rand_int(60);
            my $b   = 1 + $self->_rand_int(30);
            my $src = <<"BROCKEN";
sub boom(i64 \$n) :returns(i64) {
    throw \$n;
    return 0;
}
my i64 \$r = 0;
try {
    \$r = boom($a);
}
catch (\$e) {
    \$r = \$e + $b;
}
exit \$r;
BROCKEN
            return { source => $src, expected => $a + $b };
        }
        if ( $variant == 3 ) {
            my @messages = qw[boom bang oops];
            my $msg      = $messages[ $self->_rand_int($#messages) ];
            my $hit      = 10 + $self->_rand_int(40);
            my $miss     = 1 + $self->_rand_int(9);
            my $src      = <<"BROCKEN";
my i64 \$r = 0;
try {
    die "$msg";
}
catch (\$e) {
    if (\$e eq "$msg") { \$r = $hit; }
    else { \$r = $miss; }
}
exit \$r;
BROCKEN
            return { source => $src, expected => $hit };
        }
        if ( $variant == 4 ) {
            my $k   = 1 + $self->_rand_int( $limit - 1 );
            my $b   = 1 + $self->_rand_int(30);
            my $src = <<"BROCKEN";
my i64 \$r = 0;
my i64 \$i = 0;
try {
    while (\$i < $limit) {
        \$i = \$i + 1;
        try {
            if (\$i == $k) { last; }
        }
        catch (\$inner) {
            \$r = 99;
        }
    }
    throw 7;
}
catch (\$outer) {
    \$r = \$r + $b;
}
exit \$r;
BROCKEN
            return { source => $src, expected => $b };
        }
        if ( $variant == 5 ) {
            my $start = 1 + $self->_rand_int( $limit - 1 );
            my $src   = <<"BROCKEN";
my i64 \$r = 0;
my i64 \$i = 0;
while (\$i < $limit) {
    \$i = \$i + 1;
    try {
        if (\$i == $start) { next; }
        \$r = \$r + 1;
    }
    catch (\$inner) {
        \$r = 99;
    }
}
try { throw 3; }
catch (\$outer) { \$r = \$r + 1; }
exit \$r;
BROCKEN
            return { source => $src, expected => $limit };
        }
        if ( $variant == 6 ) {

            # A non-local `last` out of a try now runs its `finally`, so the finalizer's value is what exits the loop.
            my $a   = 1 + $self->_rand_int(40);
            my $b   = 1 + $self->_rand_int(40);
            my $src = <<"BROCKEN";
my i64 \$r = 0;
my i64 \$i = 0;
while (\$i < 2) {
    \$i = \$i + 1;
    try {
        \$r = $a;
        last;
    }
    finally {
        \$r = $b;
    }
}
exit \$r + \$i;
BROCKEN
            return { source => $src, expected => $b + 1 };
        }
        my @messages = qw[boom bang oops];
        my $msg      = $messages[ $self->_rand_int(2) ];
        my $src      = qq{die "$msg";\nexit 0;\n};
        return { source => $src, expected => 255, expected_stderr => "$msg\n" };
    }

    # Wide-stringification and float-conversion profile. Generates full-width typed values, untyped tag-6 boxes, and
    # f64 values converted into i128/u128 slots, then stringifies the integers. The conversion cases cover the 2**64
    # split, truncation toward zero, and saturation, from both literal and runtime f64 sources. Keeping this as a
    # separate profile leaves the general profile's rand() stream untouched, so existing case IDs still regenerate the
    # same programs. The f64 values themselves are never `say`ed: the runtime's software float formatter diverges from
    # the oracle's %.1f at full width, so only their exact integer conversions are asserted.
    method generate_wide_stringify_program( $max_ops = 15, $max_vars = 5 ) {
        my $limit = 1 + $self->_rand_int( $max_ops > 8 ? 8 : $max_ops );
        my @values;
        my $typed_i = $self->_clamp_i128( $self->_rand_wide_literal(), 1 );
        push @values, { name => 'wi', decl => 'my i128 $wi = ' . "$typed_i" . ';', text => "$typed_i" };
        my $typed_u = $self->_clamp_i128( $self->_rand_wide_literal(), 0 );
        push @values, { name => 'wu', decl => 'my u128 $wu = ' . "$typed_u" . ';', text => "$typed_u" };
        for my $i ( 1 .. 2 ) {
            my $wide = $self->_rand_wide_literal(1);
            my $name = "wb$i";
            push @values, { name => $name, decl => "my \$$name = $wide;", text => "$wide" };
        }

        # Each f64 case contributes a runtime source and i128/u128 conversions whose text is the exact fptosi result.
        # Plain decimal literals also feed constant-folded conversions into wide destinations. Builtin calls are only
        # used as runtime sources, since a compiler constant-fold would treat them differently from a decimal token.
        my @f64_cases = $self->_rand_wide_f64_cases(2);
        for my $i ( 0 .. $#f64_cases ) {
            my $case  = $f64_cases[$i];
            my $fname = 'wf' . ( $i + 1 );
            push @values, { name => $fname, decl => 'my f64 $' . $fname . ' = ' . $case->{lit} . ';' };
            my $iname = 'wi' . ( $i + 3 );
            my $uname = 'wu' . ( $i + 3 );
            push @values, { name => $iname, decl => 'my i128 $' . $iname . ' = $' . $fname . ';', text => $case->{i128} };
            push @values, { name => $uname, decl => 'my u128 $' . $uname . ' = $' . $fname . ';', text => $case->{u128} };
            next unless $case->{literal};
            my $ciname = 'cwi' . ( $i + 1 );
            my $cuname = 'cwu' . ( $i + 1 );
            push @values, { name => $ciname, decl => 'my i128 $' . $ciname . ' = ' . $case->{lit} . ';', text => $case->{i128} };
            push @values, { name => $cuname, decl => 'my u128 $' . $cuname . ' = ' . $case->{lit} . ';', text => $case->{u128} };
        }

        # Only values with oracle text are said; the f64 sources are conversion inputs, never printed directly.
        my @sayable         = grep { defined $_->{text} } @values;
        my @stmts           = map  { $_->{decl} } @values;
        my $expected_stdout = '';
        for ( 1 .. $limit ) {
            my $pattern = $self->_rand_int(3);
            my $v       = $self->_rand_int($#sayable);
            my $name    = $sayable[$v]{name};
            my $text    = $sayable[$v]{text};
            if ( $pattern == 0 ) {
                push @stmts, "say(\$$name);";
                $expected_stdout .= $text . "\n";
            }
            elsif ( $pattern == 1 ) {
                push @stmts, 'say("p" . $' . $name . ");";
                $expected_stdout .= 'p' . $text . "\n";
            }
            elsif ( $pattern == 2 ) {
                push @stmts, 'say($' . $name . ' . "s");';
                $expected_stdout .= $text . "s\n";
            }
            else {
                my $b = ( $v + 1 + $self->_rand_int($#sayable) ) % scalar(@sayable);
                push @stmts, 'say($' . $name . ' . $' . $sayable[$b]{name} . ");";
                $expected_stdout .= $text . $sayable[$b]{text} . "\n";
            }
        }
        push @stmts, 'exit 0;';
        my $source = "use feature 'brocken_native_types';\n" . join( "\n", @stmts ) . "\n";
        return { source => $source, expected => 0, expected_stdout => $expected_stdout };
    }

    # Generate a single random statement (optionally including function calls,
    # array ops, and class field ops).
    method _random_stmt(
        $vars,
        $var_types,
        $var_names,
        $is_last,
        $subs_meta      = [],
        $arrays         = {},
        $arr_names      = [],
        $instances      = {},
        $instance_names = [],
        $boxed          = {},
        $boxed_names    = []
    ) {
        my $n_vars     = scalar( $var_names->@* );
        my @i1_vars    = grep { $var_types->{$_}{bits} == 1 } $var_names->@*;
        my @f64_vars   = grep { $var_types->{$_}{signed} eq 'f' } $var_names->@*;
        my $n_f64_vars = scalar(@f64_vars);
        my $n_int_vars = $n_vars - $n_f64_vars;
        my $n_subs     = scalar( $subs_meta->@* );
        my $n_arrs     = scalar( $arr_names->@* );
        my $n_insts    = scalar( $instance_names->@* );
        my $n_boxed    = scalar( $boxed_names->@* );

        # Build the set of generators that are actually available, then choose from it. The old $n_total arithmetic
        # reserved only one slot per sub/array/instance feature but dispatched to five fixed tail branches, which made
        # say(), most array reads, and class field access unreachable unless every optional feature was present.
        my @choices = ( 0, 1 );
        push @choices, 2  if $n_vars >= 2;
        push @choices, 3  if $n_vars >= 2 && !$is_last;
        push @choices, 4  if @i1_vars >= 2;
        push @choices, 5  if @i1_vars >= 1;
        push @choices, 6  if $n_f64_vars >= 2;
        push @choices, 7  if $n_f64_vars >= 1 && $n_int_vars >= 1;
        push @choices, 8  if $n_f64_vars >= 1 && $n_int_vars >= 1;
        push @choices, 9  if $n_vars >= 2     && !$is_last;
        push @choices, 10 if $n_vars >= 2     && !$is_last;
        push @choices, 11 if $n_vars >= 2     && !$is_last;
        push @choices, 12 if $n_subs >= 1;
        push @choices, 13 if $n_vars >= 3;
        push @choices, 14 if $n_vars >= 2;
        push @choices, 15 if $n_vars >= 2 && !$is_last;
        push @choices, 16 if $n_arrs >= 1;
        push @choices, 17 if $n_arrs >= 1  && $n_vars >= 1;
        push @choices, 18 if $n_insts >= 1 && $n_vars >= 1;
        push @choices, 19 if $n_insts >= 1 && $n_vars >= 1;
        push @choices, 20;
        push @choices, 21 if $n_boxed >= 1;
        my $type = $choices[ $self->_rand_int($#choices) ];

        if ( $type == 0 ) {
            return $self->_gen_binop_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 1 ) {
            return $self->_gen_unop_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 2 && $n_vars >= 2 ) {
            return $self->_gen_cmp_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 3 && $n_vars >= 2 && !$is_last ) {
            return $self->_gen_if_else( $vars, $var_types, $var_names );
        }
        elsif ( $type == 4 && scalar(@i1_vars) >= 2 ) {
            return $self->_gen_bool_binop( $vars, $var_types, $var_names );
        }
        elsif ( $type == 5 && scalar(@i1_vars) >= 1 ) {
            return $self->_gen_bool_unop( $vars, $var_types, $var_names );
        }
        elsif ( $type == 6 && $n_f64_vars >= 2 ) {
            return $self->_gen_fbinop_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 7 && $n_f64_vars >= 1 && $n_int_vars >= 1 ) {
            return $self->_gen_f2i_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 8 && $n_f64_vars >= 1 && $n_int_vars >= 1 ) {
            return $self->_gen_mixed_binop_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 9 && $n_vars >= 2 && !$is_last ) {
            return $self->_gen_while( $vars, $var_types, $var_names );
        }
        elsif ( $type == 10 && $n_vars >= 2 && !$is_last ) {
            return $self->_gen_nested_if( $vars, $var_types, $var_names );
        }
        elsif ( $type == 11 && $n_vars >= 2 && !$is_last ) {
            return $self->_gen_multi_cmp( $vars, $var_types, $var_names );
        }
        elsif ( $type == 12 && $n_subs >= 1 ) {
            return $self->_gen_call_assign( $vars, $var_types, $var_names, $subs_meta );
        }
        elsif ( $type == 13 && $n_vars >= 3 ) {
            return $self->_gen_ternary_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 14 && $n_vars >= 2 ) {
            return $self->_gen_logic_assign( $vars, $var_types, $var_names );
        }
        elsif ( $type == 15 && $n_vars >= 2 && !$is_last ) {
            return $self->_gen_block( $vars, $var_types, $var_names, $subs_meta );
        }
        elsif ( $type == 16 && $n_arrs >= 1 && scalar( $arr_names->@* ) >= 1 ) {
            return $self->_gen_array_write( $vars, $var_types, $arrays, $arr_names );
        }
        elsif ( $type == 17 && $n_arrs >= 1 && $n_vars >= 1 ) {
            return $self->_gen_array_read( $vars, $var_types, $var_names, $arrays, $arr_names );
        }
        elsif ( $type == 18 && $n_insts >= 1 && $n_vars >= 1 ) {
            return $self->_gen_class_read( $vars, $var_types, $var_names, $instances, $instance_names );
        }
        elsif ( $type == 19 && $n_insts >= 1 && $n_vars >= 1 ) {
            return $self->_gen_class_write( $vars, $var_types, $var_names, $instances, $instance_names );
        }
        elsif ( $type == 20 ) {
            return $self->_gen_say_stmt( $vars, $var_types, $var_names );
        }
        elsif ( $type == 21 ) {
            return $self->_gen_boxed_stmt( $boxed, $boxed_names );
        }
        else {
            return $self->_gen_binop_assign( $vars, $var_types, $var_names );
        }
    }

    # Generate a bare block { ... } containing 1-3 simple statements
    # (assignments only, no next/last which require an enclosing loop).
    method _gen_block( $vars, $var_types, $var_names, $subs_meta ) {
        my $n_body = $self->_rand_int(3) + 1;
        my @items;
        for my $bi ( 1 .. $n_body ) {
            my $item = $self->_gen_body_assign( $vars, $var_types, $var_names );
            push @items, $item if $item->{code};
        }
        return { code => undef } if @items == 0;
        for my $item (@items) {
            $item->{apply}->() if $item->{apply};
        }
        my $body_code = join "\n", map { "    " . $_->{code} } @items;
        return { code => "{\n$body_code\n}" };
    }

    # Generate a block that creates and destroys scoped Any-typed variables, exercising bump_alloc (allocation) and
    # decref (R3 suspect push on RC > 0) during scope exit.
    method _gen_gc_stress( $vars, $var_types, $var_names ) {
        my $n_new = $self->_rand_int(3) + 2;    # 2-4 new vars
        my @block_lines;
        my @scope_names;
        for my $si ( 1 .. $n_new ) {
            my $sname = "_s${si}";
            push @scope_names, $sname;
            my $val = $self->_rand_i64_val();
            $val = 1 if $val == 0;
            push @block_lines, "my \$$sname = $val;";
        }
        my @inner_items;
        my $n_inner = $self->_rand_int(2) + 1;    # 1-2 inner assignments
        for my $ii ( 1 .. $n_inner ) {
            my $item = $self->_gen_body_assign( $vars, $var_types, $var_names );
            if ( $item->{code} ) {
                push @inner_items, $item;
                push @block_lines, $item->{code};
            }
        }
        my $body_code = join "\n", map {"    $_"} @block_lines;
        my $code      = "{\n$body_code\n}";
        my $apply     = sub {
            for my $item (@inner_items) {
                $item->{apply}->() if $item->{apply};
            }
            for my $sn (@scope_names) {
                delete $vars->{$sn};
            }
        };
        return { code => $code, apply => $apply };
    }

    method _gen_binop_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $dst = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $lhs = $int_names[ $self->_rand_int($#int_names) ];

        # One draw picks the RHS.  The top of the range (index == @int_names) selects an integer literal instead of a
        # variable, so the immediate-operand lowering paths are exercised too.
        my $sel = $self->_rand( @int_names + 1 );
        my $ri  = int($sel);
        my ( $rhs, $rhs_expr, $rv, $rt );
        if ( $ri == @int_names ) {
            my $imm = int( ( $sel - $ri ) * 200 ) - 100;
            $rhs_expr = $imm < 0 ? "($imm)" : "$imm";
            $rv       = $imm;
            $rt       = { bits => 64, signed => 1 };
        }
        else {
            $rhs      = $int_names[$ri];
            $rv       = $vars->{$rhs};
            $rhs_expr = "\$$rhs";
            $rt       = $var_types->{$rhs};
        }
        my $op;
        for my $try ( 0 .. 9 ) {
            $op = $self->_rand_binop();
            last unless defined $rv && ( $rv == 0 && ( $op eq '/' || $op eq '%' ) );
        }
        $op = '+' if defined $rv && $rv == 0 && ( $op eq '/' || $op eq '%' );
        return { code => "\$$dst = \$$lhs $op $rhs_expr;" } unless defined $vars->{$lhs} && defined $rv;
        my $result = $self->_eval_i64_typed( $op, $vars->{$lhs}, $rv, $var_types->{$lhs}, $rt );
        if ( defined $result ) {
            $self->_store_var( $vars, $var_types, $dst, $result, 1 );
        }
        else {
            $div_zero_hit = 1;
            $self->_store_var( $vars, $var_types, $dst, 0, 1 );
        }
        return { code => "\$$dst = \$$lhs $op $rhs_expr;" };
    }

    method _gen_unop_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 1;
        my $dst = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $src = $int_names[ $self->_rand_int($#int_names) ];
        my $sv  = $vars->{$src};
        return { code => "\$$dst = -\$$src;" } unless defined $sv;
        $self->_store_var( $vars, $var_types, $dst, $self->_eval_unop_neg( $sv, $var_types->{$src} ), 1 );
        return { code => "\$$dst = -\$$src;" };
    }

    method _gen_if_else( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $lhs     = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs     = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp     = $self->_rand_cmpop();
        my $lv      = $vars->{$lhs} // 0;
        my $rv      = $vars->{$rhs} // 0;
        my $cond    = $self->_eval_cmp_typed( $cmp, $lv, $rv, $var_types->{$lhs}, $var_types->{$rhs} );
        my $var     = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $then_l  = $int_names[ $self->_rand_int($#int_names) ];
        my $then_r  = $int_names[ $self->_rand_int($#int_names) ];
        my $else_l  = $int_names[ $self->_rand_int($#int_names) ];
        my $else_r  = $int_names[ $self->_rand_int($#int_names) ];
        my $then_rv = $vars->{$then_r} // 0;
        my $then_op;

        for my $try ( 0 .. 9 ) {
            $then_op = $self->_rand_binop();
            last unless $then_rv == 0 && ( $then_op eq '/' || $then_op eq '%' );
        }
        $then_op = '+' if $then_rv == 0 && ( $then_op eq '/' || $then_op eq '%' );
        my $else_rv = $vars->{$else_r} // 0;
        my $else_op;
        for my $try ( 0 .. 9 ) {
            $else_op = $self->_rand_binop();
            last unless $else_rv == 0 && ( $else_op eq '/' || $else_op eq '%' );
        }
        $else_op = '+' if $else_rv == 0 && ( $else_op eq '/' || $else_op eq '%' );
        my $then_v = $self->_eval_i64_typed( $then_op, $vars->{$then_l} // 0, $then_rv, $var_types->{$then_l}, $var_types->{$then_r} );
        my $else_v = $self->_eval_i64_typed( $else_op, $vars->{$else_l} // 0, $else_rv, $var_types->{$else_l}, $var_types->{$else_r} );
        $self->_store_var( $vars, $var_types, $var, $cond ? $then_v : $else_v, 1 );
        return {
            code => join "\n",
            "if (\$$lhs $cmp \$$rhs) {", "    \$$var = \$$then_l $then_op \$$then_r;", "} else {", "    \$$var = \$$else_l $else_op \$$else_r;", "}"
        };
    }

    # Compare two variables and assign the boolean (1/0) result to a destination.
    method _gen_cmp_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $dst  = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $lhs  = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs  = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp  = $self->_rand_cmpop();
        my $lv   = $vars->{$lhs} // 0;
        my $rv   = $vars->{$rhs} // 0;
        my $cond = $self->_eval_cmp_typed( $cmp, $lv, $rv, $var_types->{$lhs}, $var_types->{$rhs} );
        my $t    = $var_types->{$dst};
        $vars->{$dst} = $self->_clamp_to_type( $cond ? 1 : 0, $t->{bits}, $t->{signed} );
        return { code => join( "\n", "if (\$$lhs $cmp \$$rhs) {", "    \$$dst = 1;", "} else {", "    \$$dst = 0;", "}" ) };
    }

    # Generate a boolean binary operation (and/or/xor) on i1-typed variables.
    method _gen_bool_binop( $vars, $var_types, $var_names ) {
        my @i1_vars = grep { $var_types->{$_}{bits} == 1 } $var_names->@*;
        my $dst     = $i1_vars[ $self->_rand_int($#i1_vars) ];
        my $lhs     = $i1_vars[ $self->_rand_int($#i1_vars) ];
        my $rhs     = $i1_vars[ $self->_rand_int($#i1_vars) ];
        my @bops    = qw[and or xor];
        my $bop     = $bops[ $self->_rand_int($#bops) ];
        my $lv      = $vars->{$lhs} ? 1 : 0;
        my $rv      = $vars->{$rhs} ? 1 : 0;
        my ( $sim_val, $code );

        if ( $bop eq 'and' ) {
            $sim_val = $lv && $rv;
            $code    = join( "\n", "if (\$$lhs) {", "    \$$dst = \$$rhs;", "} else {", "    \$$dst = 0;", "}" );
        }
        elsif ( $bop eq 'or' ) {
            $sim_val = $lv || $rv;
            $code    = join( "\n", "if (\$$lhs) {", "    \$$dst = 1;", "} else {", "    \$$dst = \$$rhs;", "}" );
        }
        else {    # xor
            $sim_val = $lv ^ $rv;
            $code    = "\$$dst = \$$lhs ^ \$$rhs;";
        }
        $self->_store_var( $vars, $var_types, $dst, $sim_val, $bop eq 'xor' ? 1 : 0 );
        return { code => $code };
    }

    # Generate a boolean unary operation (not) on i1-typed variables.
    method _gen_bool_unop( $vars, $var_types, $var_names ) {
        my @i1_vars = grep { $var_types->{$_}{bits} == 1 } $var_names->@*;
        my $dst     = $i1_vars[ $self->_rand_int($#i1_vars) ];
        my $src     = $i1_vars[ $self->_rand_int($#i1_vars) ];
        my $sv      = $vars->{$src} ? 1 : 0;
        $vars->{$dst} = $self->_clamp_to_type( $sv ? 0 : 1, 1, 1 );
        return { code => join( "\n", "if (\$$src) {", "    \$$dst = 0;", "} else {", "    \$$dst = 1;", "}" ) };
    }

    # Generate a while loop with tracked expected values.
    # The condition compares two different int vars; the body contains 1-3 simple statements (assignments, last, or
    # next).  Simulation detects non-terminating loops (max 1000 iterations) and skips.
    method _gen_while( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;

        # Pick two DIFFERENT variables for the condition (same-var
        # comparison like $v >= $v is always true / non-terminating).
        my $cond_lhs = $int_names[ $self->_rand_int($#int_names) ];
        my $cond_rhs = $cond_lhs;
        for my $try ( 0 .. 9 ) {
            $cond_rhs = $int_names[ $self->_rand_int($#int_names) ];
            last if $cond_rhs ne $cond_lhs;
        }
        return { code => undef } if $cond_rhs eq $cond_lhs;
        my $cmp = $self->_rand_cmpop();

        # Snapshot the pre-loop state.  Body items are applied as they are generated so later items are chosen against
        # current values, then the snapshot is restored and the simulation below is the only thing that decides the
        # expected values.
        my @saved_vars_keys = sort keys %$vars;
        my %saved_vars;
        @saved_vars{@saved_vars_keys} = @$vars{@saved_vars_keys};

        # Generate 1-3 body statements (may include last/next). The speculative applies below only pick later items;
        # they are not part of the program's execution, so they must not leave `div_zero_hit` set for a division that
        # the real loop may never perform.
        my $saved_div_zero = $div_zero_hit;
        my $n_body         = $self->_rand_int(3) + 1;
        my @body_items;
        for my $bi ( 1 .. $n_body ) {
            my $item = $self->_gen_loop_body_item( $vars, $var_types, $var_names );
            if ( $item->{code} ) {
                push @body_items, $item;
                $item->{apply}->() if $item->{apply};
            }
        }
        $div_zero_hit = $saved_div_zero;
        return { code => undef } if @body_items == 0;

        # Rewind so the simulation starts from the loop's real entry state.
        @$vars{@saved_vars_keys} = @saved_vars{@saved_vars_keys};

        # Simulate the loop to update expected variable values.
        # If we hit max_iter without the condition becoming false, this is probably a non-terminating loop, skip it.
        # A wall-clock timeout prevents pathological BigInt iterations from hanging the simulation (e.g. on slow CI
        # hardware).
        my $max_iter    = 1000;
        my $n_sim       = 0;
        my $sim_start   = time;
        my $sim_timeout = 2;
    LOOP: for my $iter ( 1 .. $max_iter ) {
            last if time - $sim_start > $sim_timeout;
            my $lv = $vars->{$cond_lhs} // 0;
            my $rv = $vars->{$cond_rhs} // 0;
            last unless $self->_eval_cmp_typed( $cmp, $lv, $rv, $var_types->{$cond_lhs}, $var_types->{$cond_rhs} );
            $n_sim = $iter;
            for my $item (@body_items) {
                if ( defined( $item->{type} ) && $item->{type} eq 'last' ) {
                    next unless $item->{guard}->();    # guard false: continue to next body item
                    $n_sim = $iter;                    # this iteration counts
                    last LOOP;                         # exit loop
                }
                elsif ( defined( $item->{type} ) && $item->{type} eq 'next' ) {
                    next unless $item->{guard}->();    # guard false: continue to next body item
                    $n_sim = $iter;                    # this iteration counts
                    last;                              # skip remaining body, re-check cond
                }
                else {
                    $item->{apply}->();
                }
            }
        }

        # If simulation ended with the condition still true (whether
        # by max_iter or wall-clock timeout), skip (non-terminating).
        my $lv_end = $vars->{$cond_lhs} // 0;
        my $rv_end = $vars->{$cond_rhs} // 0;
        if ( $n_sim > 0 && $self->_eval_cmp_typed( $cmp, $lv_end, $rv_end, $var_types->{$cond_lhs}, $var_types->{$cond_rhs} ) ) {
            @$vars{@saved_vars_keys} = @saved_vars{@saved_vars_keys};

            # A rejected loop emits no code. Its simulated divide-by-zero must not survive into `expected` either.
            $div_zero_hit = $saved_div_zero;
            return { code => undef };
        }
        my $body_code = join "\n", map { "    " . $_->{code} } @body_items;
        return { code => "while (\$$cond_lhs $cmp \$$cond_rhs) {\n$body_code\n}" };
    }

    # Generate a single loop body item: assignment (via _gen_body_assign) or a conditional last/next.  Returns { code,
    # type, apply/guard }.
    method _gen_loop_body_item( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return $self->_gen_body_assign( $vars, $var_types, $var_names ) if @int_names < 2;
        my $kind = $self->_rand_int(4);
        if ( $kind < 2 ) {
            return $self->_gen_body_assign( $vars, $var_types, $var_names );
        }
        my $lhs   = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs   = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp_c = $self->_rand_cmpop();
        my $ctrl  = $kind == 2 ? 'last' : 'next';
        my $code  = "if (\$$lhs $cmp_c \$$rhs) { $ctrl; }";
        my $guard = sub {
            my $lv = $vars->{$lhs} // 0;
            my $rv = $vars->{$rhs} // 0;
            return $self->_eval_cmp_typed( $cmp_c, $lv, $rv, $var_types->{$lhs}, $var_types->{$rhs} );
        };
        return { type => $ctrl, guard => $guard, code => $code };
    }

    # Generate a single replayable body statement for use inside while/nested blocks.  Returns { code => '...', apply =>
    # sub { ... } } where apply() updates $vars to match the Brocken compiler's effect.
    method _gen_body_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 1;
        my $kind = $self->_rand_int(2);
        if ( $kind == 0 && @int_names >= 2 ) {

            # Binop: $dst = $lhs op $rhs
            my $dst = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
            my $lhs = $int_names[ $self->_rand_int($#int_names) ];
            my $rhs = $int_names[ $self->_rand_int($#int_names) ];
            my $lv  = $vars->{$lhs};
            my $rv  = $vars->{$rhs};
            my $op;
            for my $try ( 0 .. 9 ) {
                $op = $self->_rand_binop();
                last unless ( $op eq '/' || $op eq '%' ) && ( !defined $rv || $rv == 0 );
            }
            $op = '+' if ( $op eq '/' || $op eq '%' ) && ( !defined $rv || $rv == 0 );
            my $code  = "\$$dst = \$$lhs $op \$$rhs;";
            my $apply = sub {
                my $lv2 = $vars->{$lhs};
                my $rv2 = $vars->{$rhs};
                return unless defined $lv2 && defined $rv2;
                my $result = $self->_eval_i64_typed( $op, $lv2, $rv2, $var_types->{$lhs}, $var_types->{$rhs} );
                if ( defined $result ) {
                    $self->_store_var( $vars, $var_types, $dst, $result, 1 );
                }
                else {
                    $div_zero_hit = 1;
                    $self->_store_var( $vars, $var_types, $dst, 0, 1 );
                }
            };
            return { code => $code, apply => $apply };
        }
        else {
            # Unop: $dst = -$src
            my $dst   = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
            my $src   = $int_names[ $self->_rand_int($#int_names) ];
            my $code  = "\$$dst = -\$$src;";
            my $apply = sub {
                my $sv = $vars->{$src};
                return unless defined $sv;
                $self->_store_var( $vars, $var_types, $dst, $self->_eval_unop_neg( $sv, $var_types->{$src} ), 1 );
            };
            return { code => $code, apply => $apply };
        }
    }

    # Generate an if/else whose branches contain 1-2 body statements instead of a single assignment.  Uses
    # _gen_body_assign for simulation and replay, same as _gen_while.
    method _gen_nested_if( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $cond_lhs = $int_names[ $self->_rand_int($#int_names) ];
        my $cond_rhs = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp      = $self->_rand_cmpop();
        my $lv       = $vars->{$cond_lhs} // 0;
        my $rv       = $vars->{$cond_rhs} // 0;
        my $cond     = $self->_eval_cmp_typed( $cmp, $lv, $rv, $var_types->{$cond_lhs}, $var_types->{$cond_rhs} );
        my $n_then   = $self->_rand_int(2) + 1;
        my @then_items;

        for ( 1 .. $n_then ) {
            my $item = $self->_gen_body_assign( $vars, $var_types, $var_names );
            push @then_items, $item if $item->{code};
        }
        return { code => undef } if @then_items == 0;
        my @else_items;
        my $has_else = $self->_rand_int(1);
        if ($has_else) {
            my $n_else = $self->_rand_int(2) + 1;
            for ( 1 .. $n_else ) {
                my $item = $self->_gen_body_assign( $vars, $var_types, $var_names );
                push @else_items, $item if $item->{code};
            }
        }
        if ($cond) {
            for my $item (@then_items) { $item->{apply}->() }
        }
        elsif ($has_else) {
            for my $item (@else_items) { $item->{apply}->() }
        }
        my $then_code = join "\n", map { "    " . $_->{code} } @then_items;
        if ( $has_else && @else_items > 0 ) {
            my $else_code = join "\n", map { "    " . $_->{code} } @else_items;
            return { code => "if (\$$cond_lhs $cmp \$$cond_rhs) {\n$then_code\n} else {\n$else_code\n}" };
        }
        return { code => "if (\$$cond_lhs $cmp \$$cond_rhs) {\n$then_code\n}" };
    }

    # Generate a chained comparison condition:
    #   if ($v < $w && $x > $y) { $dst = 1; } else { $dst = 0; }
    # Uses && or || to combine two comparisons.
    method _gen_multi_cmp( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $lhs1  = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs1  = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp1  = $self->_rand_cmpop();
        my $lhs2  = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs2  = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp2  = $self->_rand_cmpop();
        my $logic = $self->_rand_int(1) ? '&&' : '||';
        my $c1    = $self->_eval_cmp_typed( $cmp1, $vars->{$lhs1} // 0, $vars->{$rhs1} // 0, $var_types->{$lhs1}, $var_types->{$rhs1} );
        my $c2    = $self->_eval_cmp_typed( $cmp2, $vars->{$lhs2} // 0, $vars->{$rhs2} // 0, $var_types->{$lhs2}, $var_types->{$rhs2} );
        my $cond  = $logic eq '&&' ? ( $c1 && $c2 ) : ( $c1 || $c2 );
        my $dst   = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $t     = $var_types->{$dst};
        $vars->{$dst} = $self->_clamp_to_type( $cond ? 1 : 0, $t->{bits}, $t->{signed} );
        return {
            code => join( "\n", "if (\$$lhs1 $cmp1 \$$rhs1 $logic \$$lhs2 $cmp2 \$$rhs2) {", "    \$$dst = 1;", "} else {", "    \$$dst = 0;", "}" )
        };
    }

    # Generate a ternary expression: $dst = $cond ? $t_val : $f_val The condition compares two arbitrary int vars; the
    # true/false branches are existing variable values.
    method _gen_ternary_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 3;
        my $dst       = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $lhs       = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs       = $int_names[ $self->_rand_int($#int_names) ];
        my $cmp       = $self->_rand_cmpop();
        my $lv        = $vars->{$lhs} // 0;
        my $rv        = $vars->{$rhs} // 0;
        my $cond      = $self->_eval_cmp_typed( $cmp, $lv, $rv, $var_types->{$lhs}, $var_types->{$rhs} );
        my $t_val     = $int_names[ $self->_rand_int($#int_names) ];
        my $f_val     = $int_names[ $self->_rand_int($#int_names) ];
        my $result    = $cond ? ( $vars->{$t_val} // 0 ) : ( $vars->{$f_val} // 0 );
        my $both_bool = scalar( grep { ( $var_types->{$_}{bits} // 0 ) == 1 && $var_types->{$_}{signed} ne 'f' } ( $t_val, $f_val ) ) == 2;
        $self->_store_var( $vars, $var_types, $dst, $result, !$both_bool );
        return { code => "\$$dst = \$$lhs $cmp \$$rhs ? \$$t_val : \$$f_val;" };
    }

    # Generate a logical expression: $dst = $lhs && $rhs or $dst = $lhs || $rhs
    # In brocken, && and || are true boolean short-circuit logic operators evaluating to 0 or 1.
    method _gen_logic_assign( $vars, $var_types, $var_names ) {
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @int_names < 2;
        my $dst   = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $lhs   = $int_names[ $self->_rand_int($#int_names) ];
        my $rhs   = $int_names[ $self->_rand_int($#int_names) ];
        my $logic = $self->_rand_int(1) ? '&&' : '||';
        my $lv    = $vars->{$lhs} // 0;
        my $rv    = $vars->{$rhs} // 0;
        my $result;
        my $c1 = $lv ? 1 : 0;
        my $c2 = $rv ? 1 : 0;

        # Perl semantics:
        # A || B -> if A is true, A. Else B.
        # A && B -> if A is false, A. Else B.
        if   ( $logic eq '&&' ) { $result = $c1 ? $rv : $lv; }
        else                    { $result = $c1 ? $lv : $rv; }
        $self->_store_var( $vars, $var_types, $dst, $result, 1 );
        return { code => "\$$dst = \$$lhs $logic \$$rhs;" };
    }

    # Phase F3a: Array support
    # Generate an array write: @arr[idx] = value;
    # Value can be a literal or an existing variable.
    method _gen_array_write( $vars, $var_types, $arrays, $arr_names ) {
        return { code => undef } unless $arr_names->@*;
        my $aname     = $arr_names->[ $self->_rand_int($#$arr_names) ];
        my $elems     = $arrays->{$aname};
        my $size      = scalar @$elems;
        my $idx       = $self->_rand_int( $size - 1 );
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } sort keys $vars->%*;
        my $val_code;
        my $val;

        if ( @int_names && $self->_rand_int(3) ) {
            my $vn = $int_names[ $self->_rand_int($#int_names) ];
            $val_code = "\$$vn";
            $val      = $vars->{$vn};
        }
        else {
            $val      = $self->_rand_i64_val() & 0xFF;
            $val_code = "$val";
        }
        $elems->[$idx] = $val if defined $val;
        return { code => "\@$aname\[$idx\] = $val_code;" };
    }

    # Generate an array read: $var = @arr[idx];
    method _gen_array_read( $vars, $var_types, $var_names, $arrays, $arr_names ) {
        return { code => undef } unless $arr_names->@* && $var_names->@*;
        my $aname = $arr_names->[ $self->_rand_int($#$arr_names) ];
        my $elems = $arrays->{$aname};
        my $size  = scalar @$elems;
        my $idx   = $self->_rand_int( $size - 1 );
        my $dst   = $var_names->[ $self->_rand_int($#$var_names) ];
        my $val   = $elems->[$idx] // 0;
        $self->_store_var( $vars, $var_types, $dst, $val, 0 );
        return { code => "\$$dst = \@$aname\[$idx\];" };
    }

    # Phase F3b: Class instance support
    # Generate a class declaration with 1-2 i64 :param :reader fields.
    # Returns { code => '...', name => 'ClassName', meta => { fields => [...] } }
    method _gen_class_decl($class_pool) {
        return undef unless $class_pool->@*;
        my $name     = shift @$class_pool;
        my $n_fields = $self->_rand_int(2) + 1;    # 1-2 fields
        my @fields;
        my @field_decls;
        for my $fi ( 1 .. $n_fields ) {
            my $fname = 'f' . $fi;
            push @fields, { name => $fname, bits => 64, signed => 1 };
            push @field_decls, "    field i64 \$$fname :param :reader :writer;";
        }
        my $code = "class $name {\n" . join( "\n", @field_decls ) . "\n}";
        return { code => $code, name => $name, meta => { fields => \@fields } };
    }

    # Generate a constructor call: my ptr $obj = ClassName->new(field => val, ...); Returns { code => '...', instance =>
    # { class => Name, fields => { field => val } } }
    method _gen_class_construct( $cname, $meta, $vars, $var_types, $var_names, $ivname ) {
        my @pairs;
        my $fields = {};
        for my $f ( $meta->{fields}->@* ) {
            my @int_names = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
            my $val;
            my $val_code;
            if ( @int_names && $self->_rand_int(3) ) {
                my $vn = $int_names[ $self->_rand_int($#int_names) ];
                $val      = $vars->{$vn};
                $val_code = "\$$vn";
            }
            else {
                $val      = $self->_rand_i64_val() & 0xFF;
                $val_code = "$val";
            }
            $fields->{ $f->{name} } = $val;
            push @pairs, "$f->{name} => $val_code";
        }
        my $code = "my ptr \$$ivname = $cname->new(" . join( ', ', @pairs ) . ");";
        return { code => $code, instance => { class => $cname, fields => $fields } };
    }

    # Generate a class field read: $var = $obj->field();
    method _gen_class_read( $vars, $var_types, $var_names, $instances, $instance_names ) {
        return { code => undef } unless $instance_names->@* && $var_names->@*;
        my $ivname      = $instance_names->[ $self->_rand_int($#$instance_names) ];
        my $inst        = $instances->{$ivname};
        my $fields      = $inst->{fields};
        my @field_names = sort keys $fields->%*;
        return { code => undef } unless @field_names;
        my $fname = $field_names[ $self->_rand_int($#field_names) ];
        my $dst   = $var_names->[ $self->_rand_int($#$var_names) ];
        my $val   = $fields->{$fname} // 0;
        $self->_store_var( $vars, $var_types, $dst, $val, 0 );
        return { code => "\$$dst = \$$ivname->$fname();" };
    }

    # Generate a class field write: $obj->set_field(val);
    method _gen_class_write( $vars, $var_types, $var_names, $instances, $instance_names ) {
        return { code => undef } unless $instance_names->@*;
        my $ivname      = $instance_names->[ $self->_rand_int($#$instance_names) ];
        my $inst        = $instances->{$ivname};
        my $fields      = $inst->{fields};
        my @field_names = sort keys $fields->%*;
        return { code => undef } unless @field_names;
        my $fname     = $field_names[ $self->_rand_int($#field_names) ];
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' } sort keys $vars->%*;
        my $val;
        my $val_code;

        if ( @int_names && $self->_rand_int(3) ) {
            my $vn = $int_names[ $self->_rand_int($#int_names) ];
            $val      = $vars->{$vn};
            $val_code = "\$$vn";
        }
        else {
            $val      = $self->_rand_i64_val() & 0xFF;
            $val_code = "$val";
        }
        $fields->{$fname} = $val if defined $val;
        my $set_method = "set_$fname";
        return { code => "\$$ivname->$set_method($val_code);" };
    }

    # Exercise boxed Int/String values through the paths that actually understand them: stringification in say() and
    # literal reassignment. Values are kept literal-only so the expected stdout remains exact and no numeric simulation
    # for a managed box is needed.
    method _gen_boxed_stmt( $boxed, $boxed_names ) {
        return { code => undef } unless $boxed_names->@*;
        my $name    = $boxed_names->[ $self->_rand_int($#$boxed_names) ];
        my $meta    = $boxed->{$name};
        my $kind    = $meta->{kind};
        my @pool    = qw[hello world foo bar baz test ok hi yo];
        my $value   = $meta->{value};
        my $pattern = $self->_rand_int(3);
        if ( $pattern == 0 ) {
            return { code => "say(\$$name);", expected_output => "$value\n" };
        }
        if ( $pattern == 1 ) {
            my $new = $kind eq 'int' ? $self->_rand_i64_val() : $pool[ $self->_rand_int($#pool) ];
            my $lit = $kind eq 'int' ? "$new"                 : "\"$new\"";
            $meta->{value} = $new;
            return { code => "\$$name = $lit;\nsay(\$$name);", expected_output => "$new\n" };
        }
        return { code => "say(\"boxed:\" . \$$name);", expected_output => "boxed:$value\n" };
    }

    # Native one-bit slots use Perl's boolean stringification: false is the empty string, not "0". A promoted `bool`
    # has already been retyped to a 64-bit boxed slot, so it keeps its full numeric text.
    method _oracle_stringify( $name, $vars, $var_types ) {
        my $val = $vars->{$name};
        return '0' unless defined $val;
        my $t = $var_types->{$name};
        return '' if $t && ( $t->{bits} // 0 ) == 1 && $t->{signed} ne 'f' && $val == 0;

        # The runtime renders f64 through C `sprintf("%.1f")`, while Perl's plain stringification of the oracle's
        # float marker would show every significant digit (`1.0` is fine, `0.33333333333333331` is not).
        return sprintf( '%.1f', 0.0 + $val ) if !ref($val) && "$val" =~ /(?:\.|e[+-]?\d+|nan|inf)/i;
        return "$val";
    }

    # Float binary ops (+, -, *, / only; no shift/bitwise for float) Generate a say() statement with string concat
    # patterns.
    # Exercises: string constant emission, constant fold, runtime concat (strlen+malloc+strcpy+strcat), int-to-string
    # (_stringify), and puts.
    # Returns { code => '...', expected_output => '...' }.
    method _gen_say_stmt( $vars, $var_types, $var_names ) {

        # Only widths below 128 are stringified: the runtime's int-to-string handles at most 64 bits, so saying a
        # 128-bit value is a known gap.
        my @int_names = grep { $var_types->{$_}{signed} ne 'f' && ( $var_types->{$_}{bits} // 64 ) < 128 } $var_names->@*;
        my @str_pool  = qw[hello world foo bar baz test ok hi yo];
        my $n_ints    = scalar @int_names;
        my $pattern   = $self->_rand_int(4);

        # Pattern 0: say("literal") - basic string constant
        if ( $pattern == 0 ) {
            my $s = $str_pool[ $self->_rand_int($#str_pool) ];
            return { code => "say(\"$s\");", expected_output => "$s\n" };
        }

        # Pattern 1: say("a" . "b") - compile-time constant fold
        if ( $pattern == 1 ) {
            my $a = $str_pool[ $self->_rand_int($#str_pool) ];
            my $b = $str_pool[ $self->_rand_int($#str_pool) ];
            return { code => "say(\"$a\" . \"$b\");", expected_output => "$a$b\n" };
        }

        # Pattern 2: say("prefix" . $v) - runtime str . int concat
        if ( $pattern == 2 && $n_ints >= 1 ) {
            my $s   = $str_pool[ $self->_rand_int($#str_pool) ];
            my $v   = $int_names[ $self->_rand_int($#int_names) ];
            my $val = $self->_oracle_stringify( $v, $vars, $var_types );
            return { code => "say(\"$s\" . \$$v);", expected_output => "$s$val\n" };
        }

        # Pattern 3: say($v . "suffix") - runtime int . str concat
        if ( $pattern == 3 && $n_ints >= 1 ) {
            my $s   = $str_pool[ $self->_rand_int($#str_pool) ];
            my $v   = $int_names[ $self->_rand_int($#int_names) ];
            my $val = $self->_oracle_stringify( $v, $vars, $var_types );
            return { code => "say(\$$v . \"$s\");", expected_output => "$val$s\n" };
        }

        # Pattern 4: say($v1 . $v2) - int . int, both stringified
        if ( $pattern == 4 && $n_ints >= 2 ) {
            my $v1   = $int_names[ $self->_rand_int($#int_names) ];
            my $v2   = $int_names[ $self->_rand_int($#int_names) ];
            my $val1 = $self->_oracle_stringify( $v1, $vars, $var_types );
            my $val2 = $self->_oracle_stringify( $v2, $vars, $var_types );
            return { code => "say(\$$v1 . \$$v2);", expected_output => "$val1$val2\n" };
        }

        # Fallback: say("literal")
        my $s = $str_pool[ $self->_rand_int($#str_pool) ];
        return { code => "say(\"$s\");", expected_output => "$s\n" };
    }

    method _rand_fbinop() {
        my @ops = qw[+ - * /];
        return $ops[ $self->_rand_int($#ops) ];
    }

    method _rand_binop() {
        my @ops = qw[+ - * / % & | ^ << >>];
        return $ops[ $self->_rand_int($#ops) ];
    }

    method _rand_cmpop() {
        my @ops = qw[== != < > <= >=];
        return $ops[ $self->_rand_int($#ops) ];
    }

    # Evaluate a float binop using Perl's native float arithmetic.
    # Division by zero yields 0 (matches Brocken's defined behavior).
    method _eval_f64_binop( $op, $l, $r ) {
        $l = $self->_f64_num($l);
        $r = $self->_f64_num($r);
        if ( $op eq '+' ) { return $l + $r }
        if ( $op eq '-' ) { return $l - $r }
        if ( $op eq '*' ) { return $l * $r }
        if ( $op eq '/' ) { return $r != 0 ? $l / $r : 0 }
        return undef;
    }

    # Generate a float-to-int assignment (fptosi via maybe_convert_type).
    # Source is f64, destination is any int type.
    method _gen_f2i_assign( $vars, $var_types, $var_names ) {
        my @f64_vars = grep { $var_types->{$_}{signed} eq 'f' } $var_names->@*;
        my @int_vars = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @f64_vars < 1 || @int_vars < 1;
        my $src = $f64_vars[ $self->_rand_int($#f64_vars) ];
        my $dst = $int_vars[ $self->_rand_int($#int_vars) ];
        my $sv  = $vars->{$src};
        if ( defined $sv ) {

            # Let `_clamp_to_type` pick the conversion from the destination width: a 128-bit slot now gets the full
            # truncated value instead of the 64-bit fptosi result the compiler used to write into its low word.
            $self->_store_var( $vars, $var_types, $dst, $sv, 1 );
        }
        return { code => "\$$dst = \$$src;" };
    }

    # Generate a mixed int/float binop assignment.
    # One operand is int, the other is f64.  The LHS determines the result type; the Brocken compiler converts RHS to
    # match via maybe_convert_type (sitofp for int->float, fptosi for float->int).
    method _gen_mixed_binop_assign( $vars, $var_types, $var_names ) {
        my @f64_vars = grep { $var_types->{$_}{signed} eq 'f' } $var_names->@*;
        my @int_vars = grep { $var_types->{$_}{signed} ne 'f' } $var_names->@*;
        return { code => undef } if @f64_vars < 1 || @int_vars < 1;
        my $flip = $self->_rand_int(1);
        my $lhs  = $flip ? $int_vars[ $self->_rand_int($#int_vars) ] : $f64_vars[ $self->_rand_int($#f64_vars) ];
        my $rhs  = $flip ? $f64_vars[ $self->_rand_int($#f64_vars) ] : $int_vars[ $self->_rand_int($#int_vars) ];
        my $dst  = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $lv   = $vars->{$lhs};
        my $rv   = $vars->{$rhs};
        my $op   = $self->_rand_fbinop();

        if ( defined $lv && defined $rv ) {
            if ( $op eq '/' && $rv == 0 ) { $op = '+' }

            # `_emit_binop_ir` promotes the integer operand to f64 for arithmetic ops, whichever side it is on, so the
            # result is computed in floating point and only converted when it reaches the destination slot.
            my $l      = ref($lv) && $lv->isa('Math::BigInt') ? $lv->numify : 0.0 + $lv;
            my $r      = ref($rv) && $rv->isa('Math::BigInt') ? $rv->numify : 0.0 + $rv;
            my $result = $self->_eval_f64_binop( $op, $l, $r );
            if ( defined $result ) {

                # An integral-looking NV such as -3.236e18 stringifies without a dot or exponent. Keep the float marker
                # so an integer destination takes fptosi/saturation rather than wrapping the decimal digits as an i128.
                $self->_store_var( $vars, $var_types, $dst, $self->_f64_scalar($result), 1 );
            }
        }
        return { code => "\$$dst = \$$lhs $op \$$rhs;" };
    }

    # Generate a float binop assignment between two f64 vars.
    # Dst is also f64; all three operands must be f64-typed.
    method _gen_fbinop_assign( $vars, $var_types, $var_names ) {
        my @f64_vars = grep { $var_types->{$_}{signed} eq 'f' } $var_names->@*;
        return { code => undef } if @f64_vars < 2;
        my $dst = $f64_vars[ $self->_rand_int($#f64_vars) ];
        my $lhs = $f64_vars[ $self->_rand_int($#f64_vars) ];
        my $rhs = $f64_vars[ $self->_rand_int($#f64_vars) ];
        my $lv  = $vars->{$lhs};
        my $rv  = $vars->{$rhs};
        my $op  = $self->_rand_fbinop();

        if ( defined $lv && defined $rv ) {
            if ( $op eq '/' && $rv == 0 ) { $op = '+' }
            my $result = $self->_eval_f64_binop( $op, $lv, $rv );
            if ( defined $result ) {
                $vars->{$dst} = $self->_clamp_to_type( $self->_f64_scalar($result), 64, 'f' );
            }
        }
        return { code => "\$$dst = \$$lhs $op \$$rhs;" };
    }

    # Canonicalise an integer value to its raw bit pattern in [0, 2^bits).
    # Values arrive as Perl integers, as negative Perl IVs standing in for high unsigned 64-bit values, or as
    # Math::BigInt.
    method _int_raw ( $val, $bits ) {
        require Math::BigInt;
        my $n   = ref($val) && $val->isa('Math::BigInt') ? $val->copy : Math::BigInt->new($val);
        my $mod = Math::BigInt->new(1) << $bits;
        $n %= $mod;
        $n += $mod if $n < 0;
        return $n;
    }

    # Interpret a raw bit pattern of the given width as a signed value.
    # A one-bit value is left as 0/1: the codegen compares bools unsigned.
    method _raw_signed ( $raw, $bits ) {
        require Math::BigInt;
        return $raw if $bits <= 1;
        my $sign = Math::BigInt->new(1) << ( $bits - 1 );
        return $raw - ( Math::BigInt->new(1) << $bits ) if $raw >= $sign;
        return $raw;
    }

    # Extend an integer of the given type to a wider width, sign-extending a signed source and
    # zero-extending an unsigned one. The choice  maybe_convert_type makes in the lowerer.
    method _extend_raw ( $val, $bits, $signed, $width ) {
        require Math::BigInt;
        my $raw = $self->_int_raw( $val, $bits );
        return $raw if $width == $bits;

        # maybe_convert_type sign-extends only widths above one bit;
        # a bool widens with zext even though i1 reports itself signed.
        if ( $signed && $bits > 1 && $raw >= ( Math::BigInt->new(1) << ( $bits - 1 ) ) ) {
            $raw += ( Math::BigInt->new(1) << $width ) - ( Math::BigInt->new(1) << $bits );
        }
        return $raw;
    }

    method _eval_cmp ( $cmp, $l, $r ) {
        if ( $cmp eq '==' ) { return $l == $r }
        if ( $cmp eq '!=' ) { return $l != $r }
        if ( $cmp eq '<' )  { return $l < $r }
        if ( $cmp eq '>' )  { return $l > $r }
        if ( $cmp eq '<=' ) { return $l <= $r }
        if ( $cmp eq '>=' ) { return $l >= $r }
        return 0;
    }

    # Unary negation uses the *source* type, not the destination: the lowerer negates the operand at its own width and
    # only the store converts to the destination. i1 is widened to i8 first (negating one bit would wrap -1 to 1), and a
    # narrow unsigned source is widened to a signed type of twice the width so the magnitude survives the store.
    method _eval_unop_neg ( $value, $type ) {
        my $bits   = $type->{bits}   // 64;
        my $signed = $type->{signed} // 1;
        if ( $bits == 1 ) {
            $bits   = 8;
            $signed = 1;
        }
        elsif ( !$signed && $bits < 128 ) {
            $bits *= 2;
            $signed = 1;
        }
        my $converted = $self->_clamp_to_type( $value, $bits, $signed );
        return $self->_finish_int_result( -$converted, $bits, $signed );
    }

    # Evaluate a binary operation the way the frontend does.  The result width is the wider operand (LHS on a tie) and
    # its signedness decides division and remainder; the narrower operand is sign- or zero-extended to that width first.
    # Shifts are the exception: they keep the LHS width and shift arithmetic or logical according to its signedness.
    # Math::BigInt carries the arithmetic so every width up to 128 bits shares one path.
    method _eval_i64_typed ( $op, $lv, $rv, $lt, $rt ) {
        require Math::BigInt;
        my $lbits = $lt->{bits}   // 64;
        my $rbits = $rt->{bits}   // 64;
        my $lsig  = $lt->{signed} // 1;
        my $rsig  = $rt->{signed} // 1;
        my $lwide = ( $lt->{kind} // '' ) ne 'Any' && $lbits >= 128 && $lsig ne 'f';
        my $rwide = ( $rt->{kind} // '' ) ne 'Any' && $rbits >= 128 && $rsig ne 'f';
        my $boxed = ( ( $lt->{kind} // '' ) eq 'Any' || ( $rt->{kind} // '' ) eq 'Any' ) ? 1 : 0;

        # `_emit_binop_ir` normally unboxes an `Any` to f64 for `+ - * /`, but a native 128-bit operand overrides that:
        # the box is unboxed to the wide integer's width so the low payload bits survive. Without the same exception the
        # oracle numified a huge i128, hit fptosi's i64 indefinite value, and predicted a zero low word that the compiler
        # never produced (case 02293501010000001405).
        $boxed = 0 if $lwide || $rwide;
        if ( ( $lsig eq 'f' || $rsig eq 'f' || $boxed ) && scalar( grep { $op eq $_ } qw[+ - * /] ) ) {

            # A float operand keeps arithmetic in f64. The lowerer does the same for a boxed operand: `_emit_binop_ir`
            # unboxes an `Any` to f64 for `+ - * /` (integer-only ops stay in i64), so `1 / $boxed_int` is 1.0 and not
            # an integer quotient. Keep the float marker on the result so a boxed destination still prints "1.0".
            my $l      = ref($lv) && $lv->isa('Math::BigInt') ? $lv->numify : 0.0 + $lv;
            my $r      = ref($rv) && $rv->isa('Math::BigInt') ? $rv->numify : 0.0 + $rv;
            my $result = $self->_eval_f64_binop( $op, $l, $r );
            return defined $result ? $self->_f64_scalar($result) : undef;
        }
        if ( $lsig eq 'f' ) { $lv = $self->_fptosi_i64($lv); $lbits = 64; $lsig = 1 }
        if ( $rsig eq 'f' ) { $rv = $self->_fptosi_i64($rv); $rbits = 64; $rsig = 1 }
        if ( $lbits == 1 && $rbits == 1 && $op =~ /^(?:\+|-|\*|\/|%)$/ ) {

            # The backend executes i1 arithmetic in a byte register: `true + true` is 2, not the one-bit wrap 0, and
            # `false - true` is the byte 0xff. Keep that raw byte here; the final store applies the destination's
            # zero/sign extension.
            $lbits = $rbits = 8;
            $lsig  = $rsig  = 0;
        }
        if ( $op eq '<<' || $op eq '>>' ) {

            # The compiler passes every shift count as a signed i64, whatever the RHS variable's declared width. Mirror
            # that truncation here so an out-of-i64 RHS cannot make the oracle disagree about whether a count is in range.
            my $shift = ref($rv) && $rv->isa('Math::BigInt') ? $rv->copy : Math::BigInt->new($rv);
            my $count = $self->_raw_signed( $self->_int_raw( $shift, 64 ), 64 );
            my $raw   = $self->_int_raw( $lv, $lbits );
            my $mod   = Math::BigInt->new(1) << $lbits;
            my $res;
            if ( $count < 0 || $count >= $lbits ) {
                $res = ( $op eq '>>' && $lsig && $self->_raw_signed( $raw, $lbits ) < 0 ) ? $mod - 1 : Math::BigInt->new(0);
            }
            elsif ( $op eq '<<' ) {
                $res = ( $raw << $count ) % $mod;
            }
            elsif ($lsig) {
                $res = $self->_raw_signed( $raw, $lbits ) >> $count;
            }
            else {
                $res = ( $raw >> $count ) % $mod;
            }
            return $self->_finish_int_result( $res, $lbits, $lsig );
        }
        my ( $width, $sig ) = $lbits >= $rbits ? ( $lbits, $lsig ) : ( $rbits, $rsig );
        my $lr  = $self->_extend_raw( $lv, $lbits, $lsig, $width );
        my $rr  = $self->_extend_raw( $rv, $rbits, $rsig, $width );
        my $mod = Math::BigInt->new(1) << $width;
        my $res;
        if ( $op eq '+' ) {
            $res = ( $lr + $rr ) % $mod;
        }
        elsif ( $op eq '*' ) {
            $res = ( $lr * $rr ) % $mod;
        }
        elsif ( $op eq '-' ) {
            $res = ( $lr - $rr ) % $mod;
        }
        elsif ( $op eq '&' ) {
            $res = $lr & $rr;
        }
        elsif ( $op eq '|' ) {
            $res = $lr | $rr;
        }
        elsif ( $op eq '^' ) {
            $res = $lr ^ $rr;
        }
        elsif ( $op eq '/' || $op eq '%' ) {
            if ( $rr == 0 ) { $div_zero_hit = 1; return Math::BigInt->new(0) }
            my ( $a, $b ) = $sig ? ( $self->_raw_signed( $lr, $width ), $self->_raw_signed( $rr, $width ) ) : ( $lr, $rr );

            # bdiv floors for negatives; nudge to truncate toward zero.
            my ( $q, $rem ) = $a->copy->bdiv($b);
            $q += 1 if $q < 0 && !$rem->is_zero;
            $res = $op eq '/' ? $q : $a - $q * $b;
        }
        else {
            return undef;
        }
        return $self->_finish_int_result( $res, $width, $sig );
    }

    # Bring a computed value back to the represented value of its result type.  `_eval_i64_typed` computes in raw bit
    # patterns, which is exactly what integer destinations want, but an f64 destination uses sitofp/uitofp on the
    # *typed* value: `my i32 $a = 42; my i64 $b = -34; my f64 $c = $a | $b` must see -2, not 2**64-2.
    method _finish_int_result( $res, $width, $sig ) {
        return undef unless defined $res;
        my $raw = $self->_int_raw( $res, $width );
        return $sig ? $self->_raw_signed( $raw, $width ) : $raw;
    }

    # Evaluate a comparison the way the frontend does: the same promotion as the binary operations, plus the x86-64
    # quirk for same-width types under 64 bits with different signedness, where both operands are extended by the LHS
    # signedness to 32 bits before the compare.
    method _eval_cmp_typed ( $cmp, $lv, $rv, $lt, $rt ) {
        require Math::BigInt;
        my $lbits = $lt->{bits}   // 64;
        my $rbits = $rt->{bits}   // 64;
        my $lsig  = $lt->{signed} // 1;
        my $rsig  = $rt->{signed} // 1;
        if ( $lbits == $rbits && $lbits < 64 && $lsig != $rsig ) {
            my $width = 32;
            my $lr    = $self->_extend_raw( $lv, $lbits, $lsig, $width );
            my $rr    = $self->_extend_raw( $rv, $rbits, $lsig, $width );
            my ( $a, $b ) = $lsig ? ( $self->_raw_signed( $lr, $width ), $self->_raw_signed( $rr, $width ) ) : ( $lr, $rr );
            return $self->_eval_cmp( $cmp, $a, $b );
        }
        my ( $width, $sig ) = $lbits >= $rbits ? ( $lbits, $lsig ) : ( $rbits, $rsig );
        my $lr = $self->_extend_raw( $lv, $lbits, $lsig, $width );
        my $rr = $self->_extend_raw( $rv, $rbits, $rsig, $width );
        my ( $a, $b ) = $sig ? ( $self->_raw_signed( $lr, $width ), $self->_raw_signed( $rr, $width ) ) : ( $lr, $rr );
        return $self->_eval_cmp( $cmp, $a, $b );
    }

    method _rand_i64_val() {
        return int( $self->_rand(200) ) - 100;
    }

    method _rand_int($max) {
        return int( $self->_rand( $max + 1 ) );
    }

    # Return a random type as (bits, signed) tuple.
    # 'f' in signed field means f64.  Weighted toward wider int types.
    method _rand_type() {
        my @types = (
            [ 1,   1 ],      # i1  (bool)
            [ 8,   1 ],      # i8
            [ 8,   0 ],      # u8
            [ 16,  1 ],      # i16
            [ 16,  0 ],      # u16
            [ 32,  1 ],      # i32
            [ 32,  0 ],      # u32
            [ 64,  1 ],      # i64
            [ 64,  0 ],      # u64
            [ 64,  'f' ],    # f64
            [ 128, 1 ],      # i128
            [ 128, 0 ],      # u128
        );
        my @weights = ( 1, 2, 1, 2, 1, 3, 2, 4, 2, 2, 1, 1 );
        my $total   = 0;
        $total += $_ for @weights;
        my $r = $self->_rand_int( $total - 1 );
        for my $i ( 0 .. $#types ) {
            $r -= $weights[$i];
            return $types[$i]->@* if $r < 0;
        }
        return ( 64, 1 );
    }

    # Return the Brocken source-level type keyword for a (bits, signed) pair.
    method _type_keyword( $bits, $signed ) {
        return 'bool' if $bits == 1;
        return 'f64'  if $signed eq 'f';
        return $signed ? "i$bits" : "u$bits";
    }

    # Format a typed value for embedding in Brocken source code.
    method _fmt_val( $val, $bits, $signed ) {
        return 'true'  if $bits == 1 && $val;
        return 'false' if $bits == 1 && !$val;
        if ( $signed eq 'f' ) {
            my $s = "$val";
            return $s if $s =~ /(?:\.|e[+-]?\d+|nan|inf)/i;
            return $s . '.0';
        }
        return "$val";
    }

    # Keep a float distinguishable from an integer inside the oracle. A plain NV that happens to be integral stringifies
    # as decimal digits, which made a later f64 -> i8 store take the integer path and skip fptosi. Returning a string
    # with a decimal marker (or an exponent) keeps that information without changing the numeric value.
    method _f64_scalar($val) {
        my $n = ref($val) && $val->isa('Math::BigInt') ? $val->numify : 0.0 + $val;
        my $s = sprintf( '%.17g', $n );
        return $s if $s =~ /(?:\.|e|nan|inf)/i;
        return $s . '.0';
    }

    method _f64_num($val) {
        return 0.0 + $self->_f64_scalar($val);
    }

    # The generated exit takes the low byte of the final value after the same conversion the source performs: an f64
    # result first goes through fptosi into i64. Perl's string bitwise `&` on a float such as `1.84467440737096e+19`
    # produced 255 by operating on its digits, which was never the value the program exits with.
    method _exit_low_byte( $value, $type ) {
        require Math::BigInt;
        my $n = ( $type && $type->{signed} eq 'f' ) ? $self->_fptosi_i64($value) : $self->_clamp_to_type( $value, 64, 1 );
        $n = Math::BigInt->new("$n") unless ref($n) && $n->isa('Math::BigInt');
        my $mod  = Math::BigInt->new(256);
        my $byte = $n->copy->bmod($mod);
        $byte += $mod if $byte < 0;
        return $byte;
    }

    # Clamp a Perl value to the range of a given type.
    # For all integer types, the alloca is byte-granular and Store truncates to the alloca byte width, so i1/i8 clamp to
    # a single byte (0xFF), i16 to 0xFFFF, etc.  This matches Brocken's maybe_convert_type behavior which does NOT
    # narrow int-to-int (full lower bytes are retained).
    # Signed types additionally apply two's-complement wrapping. f64 values force float conversion (0.0 + $val) to match
    # sitofp semantics when int results are stored to f64 destinations by _gen_binop_assign etc.
    method _clamp_to_type( $val, $bits, $signed ) {
        return $val & 1 if $bits == 1;
        if ( $signed eq 'f' ) {

            # Round through the NV the backend actually stores, then preserve the float marker for later stores.
            return $self->_f64_scalar($val);
        }
        if ( !ref($val) && "$val" =~ /(?:\.|e[+-]?\d+|nan|inf)/i ) {
            $val = $bits >= 128 ? $self->_fptosi_i128( $val, $signed ) : $self->_fptosi_i64($val);
        }
        return $self->_clamp_i128( $val, $signed ) if $bits >= 128;
        if ( $bits >= 64 ) {
            require Math::BigInt;
            my $m  = Math::BigInt->new(1) << $bits;
            my $v2 = ref($val) && $val->isa('Math::BigInt') ? $val->copy : Math::BigInt->new($val);
            if ( $v2 < 0 ) { $v2 = $v2 + $m }
            $v2 = $v2 % $m;
            if ( $signed && $v2 >= ( $m >> 1 ) ) { $v2 = $v2 - $m }
            return $v2;
        }
        use integer;
        my $mask    = ( 1 << $bits ) - 1;
        my $clamped = $val & $mask;
        if ( $signed && ( $clamped & ( 1 << ( $bits - 1 ) ) ) ) {
            $clamped -= ( 1 << $bits );
        }
        return $clamped;
    }

    # Store into a simulated variable. `_scan_promotions` in the lowerer promotes a declared `bool` slot to boxed `Any`
    # only when the RHS has a statically known non-boolean type. An element read, field read or call has no static type,
    # so it keeps the native slot and the assigned value is truncated to the low bit. `$promote` therefore comes from
    # the generated expression's static type, never from the runtime value.
    method _store_var( $vars, $var_types, $name, $value, $promote = 0 ) {
        my $t        = $var_types->{$name};
        my $key      = "$var_types";
        my $restored = 0;
        if ( $t && ( $t->{bits} // 0 ) == 1 && $t->{signed} ne 'f' ) {
            $bool_raw_store{$key}{$name} = $value;
            if ($promote) {
                my $raw = $bool_raw_store{$key}{$name};
                $var_types->{$name} = { bits => 64, signed => 1, kind => 'Any', promoted => 1 };
                $t                  = $var_types->{$name};
                $vars->{$name}      = $self->_boxed_scalar( $raw, $t );
                $restored           = 1;
            }
        }
        $vars->{$name} = $self->_boxed_scalar( $value, $t ) unless $restored;
    }

    # A box keeps whatever kind the RHS produced: a float result becomes a float box, not an fptosi'd integer. Native
    # slots still go through the normal clamp, which converts an f64 result to the destination's integer or float type.
    method _boxed_scalar( $value, $type ) {
        my $bits   = $type->{bits}   // 64;
        my $signed = $type->{signed} // 1;
        return $self->_f64_scalar($value) if ( $type->{kind} // '' ) eq 'Any' && !ref($value) && "$value" =~ /(?:\.|e[+-]?\d+|nan|inf)/i;
        return $self->_clamp_to_type( $value // 0, $bits, $signed );
    }

    # x86-64 `cvttsd2si` returns the i64 indefinite value for NaN and for anything outside the signed 64-bit range.
    # The lowerer now converts through full i64 before masking narrower destinations, so the oracle must do the same
    # instead of taking the float's decimal low bits (`9.86e37` was being truncated to a zero divisor).
    method _fptosi_i64($val) {
        require Math::BigInt;
        my $n = ref($val) && $val->isa('Math::BigInt') ? $val->numify : 0.0 + $val;
        return Math::BigInt->new('-9223372036854775808') if $n != $n || $n >= 9223372036854775808.0 || $n < -9223372036854775808.0;

        # `fptosi`/`cvttsd2si` truncates toward zero, but `sprintf('%.0f', $n)` rounds to nearest: 82.0 / -53 became
        # -2 in the oracle while the compiler correctly produced -1. `int()` on the forced NV does the truncation;
        # `%.0f` only renders it in decimal notation so Math::BigInt parses large integral doubles reliably.
        return Math::BigInt->new( sprintf( '%.0f', int($n) ) );
    }

    # Full-width float-to-128 conversion. The compiler splits the double at the 2**64 boundary and saturates outside
    # the destination range, so the oracle must take the exact truncated value from the IEEE fields rather than going
    # through the 64-bit fptosi sentinel first (2**64 used to predict -2**63 for a u128 destination).
    method _fptosi_i128( $val, $signed ) {
        require Math::BigInt;
        my $n = ref($val) && $val->isa('Math::BigInt') ? $val->numify : 0.0 + $val;
        return Math::BigInt->new(0) if $n != $n;
        my $neg = $n < 0;
        my $raw = unpack( 'Q>', pack( 'd>', abs($n) ) );
        my $exp = ( $raw >> 52 ) & 0x7ff;
        my $max = ( Math::BigInt->new(1) << 128 ) - 1;
        my $min = Math::BigInt->new(0);

        if ($signed) {
            $max >>= 1;
            $min = -( Math::BigInt->new(1) << 127 );
        }
        return $neg ? $min : $max if $exp == 0x7ff;
        return Math::BigInt->new(0) if $exp == 0;
        my $m     = Math::BigInt->new( ( $raw & ( ( 1 << 52 ) - 1 ) ) | ( 1 << 52 ) );
        my $shift = $exp - 1023 - 52;
        if   ( $shift > 0 ) { $m->blsft($shift) }
        else                { $m->brsft( -$shift ) }
        $m->bneg    if $neg;
        return $min if $m < $min;
        return $max if $m > $max;
        return $m;
    }

    # Clamp a value to signed/unsigned 128-bit range using Math::BigInt.
    # Defensively adds max to negative values before AND so that older BigInt versions (pre-2.x) that don't
    # two's-complement & on negatives still produce the correct unsigned representation.
    method _clamp_i128( $val, $signed ) {
        require Math::BigInt;
        my $n    = ref($val) && $val->isa('Math::BigInt') ? $val->copy : Math::BigInt->new( int($val) );
        my $max  = ( Math::BigInt->new(1) << 128 );
        my $mask = $max - 1;
        if ( $n < 0 ) { $n = $n + $max }
        $n = $n & $mask;
        if ( $signed && $n >= ( Math::BigInt->new(1) << 127 ) ) {
            $n = $n - $max;
        }
        return $n;
    }

    # Generate a random value appropriate for the given type.
    method _rand_typed_val( $bits, $signed ) {
        return int( $self->_rand(2) )                                           if $bits == 1;
        return $self->_rand_f64_val()                                           if $signed eq 'f';
        return $self->_clamp_to_type( $self->_rand_i128_val(), $bits, $signed ) if $bits >= 128;
        if ( $bits >= 64 && !$signed ) {
            return $self->_clamp_to_type( $self->_rand_u64_val(), $bits, $signed );
        }
        return $self->_clamp_to_type( $self->_rand_i64_val(), $bits, $signed );
    }

    # Generate $n random bytes by drawing one rand() call per byte.  Byte-at-a-time keeps every value a function
    # of the seeded rand() stream, so a (seed, case_num) tuple still replays deterministically.
    method _rand_bytes($n) {
        require Math::BigInt;
        my $acc = Math::BigInt->new(0);
        for ( 1 .. $n ) {
            $acc->blsft(8);
            $acc->badd( int( $self->_rand(256) ) );
        }
        return $acc;
    }

    # Generate a random u64 spanning the full 0..2**64-1 range as a Math::BigInt.
    method _rand_u64_val() {
        return $self->_rand_bytes(8);
    }

    # Generate a random i128 spanning the full unsigned 128-bit range as a Math::BigInt.
    # _clamp_i128 reinterprets the top bit as a sign for i128 destinations.
    method _rand_i128_val() {
        return $self->_rand_bytes(16);
    }

    # Generate a wide decimal literal as a Math::BigInt. Half the draws come from explicit boundaries that straddle
    # the i64/i128/u128 limits; the other half are full 16-byte random values. When $want_box is true the result is
    # forced outside the i64 range so an untyped declaration is promoted to a tag-6 box rather than truncated.
    method _rand_wide_literal( $want_box = 0 ) {
        require Math::BigInt;
        my $two63      = Math::BigInt->new(1)->blsft(63);
        my $i64_max    = $two63->copy->bdec;
        my $i64_min    = $two63->copy->bneg;
        my @boundaries = (
            $two63->copy,                                                 $two63->copy->binc,
            Math::BigInt->new('18446744073709551617'),                    Math::BigInt->new('170141183460469231731687303715884105727'),
            Math::BigInt->new('170141183460469231731687303715884105728'), Math::BigInt->new('340282366920938463463374607431768211455'),
            $two63->copy->bneg->bdec,                                     Math::BigInt->new('-18446744073709551617'),
            Math::BigInt->new('-170141183460469231731687303715884105728')
        );
        my $value = $self->_rand_int(1) ? $boundaries[ $self->_rand_int($#boundaries) ]->copy : $self->_rand_i128_val();
        if ( $want_box && $value >= $i64_min && $value <= $i64_max ) {
            $value = Math::BigInt->new('18446744073709551617');
        }
        return $value;
    }

    # A small library of f64 sources for the wide profile. `num` is the exact value the oracle converts; `literal` marks
    # plain decimals that can also be folded directly into a wide destination. Builtin calls are runtime-only sources.
    method _rand_wide_f64_cases( $n = 2 ) {
        my @pool = (
            { lit => '18446744073709551616.0',                     num =>  18446744073709551616.0, literal => 1 },
            { lit => '-18446744073709551616.0',                    num => -18446744073709551616.0, literal => 1 },
            { lit => '9223372036854775808.0',                      num =>  9223372036854775808.0,  literal => 1 },
            { lit => '27670116110564327424.0',                     num =>  27670116110564327424.0, literal => 1 },
            { lit => '-27670116110564327424.0',                    num => -27670116110564327424.0, literal => 1 },
            { lit => '340282366920938463463374607431768211456.0',  num =>  3.4028236692093846e38,  literal => 1 },
            { lit => '-340282366920938463463374607431768211456.0', num => -3.4028236692093846e38,  literal => 1 },
            { lit => '0.9',                                        num =>  0.9,                    literal => 1 },
            { lit => '-0.9',                                       num => -0.9,                    literal => 1 },
            { lit => 'builtin::nan()',                             num => 'nan',                   literal => 0 },
            { lit => 'builtin::inf()',                             num => 'inf',                   literal => 0 },
            { lit => 'builtin::inf(-1)',                           num => '-inf',                  literal => 0 }
        );
        my @picked;
        for ( 1 .. $n ) {
            my $c = $pool[ $self->_rand_int($#pool) ];
            my ( $i, $u ) = $self->_wide_f64_conversion_text( $c->{num} );
            push @picked, { lit => $c->{lit}, literal => $c->{literal}, i128 => $i, u128 => $u };
        }
        return @picked;
    }

    # Exact decimal text for the compiler's float-to-128 rule. NaN becomes zero, infinities saturate, and finite values
    # use the same IEEE-field extraction as the compiler's 2**64 split (including truncation toward zero).
    method _wide_f64_conversion_text($num) {
        return ( '0',                                        '0' )                                       if !ref($num) && $num eq 'nan';
        return ( '170141183460469231731687303715884105727',  '340282366920938463463374607431768211455' ) if !ref($num) && $num eq 'inf';
        return ( '-170141183460469231731687303715884105728', '0' )                                       if !ref($num) && $num eq '-inf';
        return ( '' . $self->_fptosi_i128( $num, 1 ),        '' . $self->_fptosi_i128( $num, 0 ) );
    }

    # Generate a random f64-compatible value (non-negative integer stored as Perl float; avoids negative-literal parse
    # concerns in declarations).
    method _rand_f64_val() {
        return int( $self->_rand(100) );
    }

    # Break reference cycles in codegen output.
    method _release_funcs($funcs) {
        return unless $funcs && ref($funcs) eq 'ARRAY';
        for my $fd ( $funcs->@* ) {
            $fd->{fixups}     = undef if exists $fd->{fixups};
            $fd->{alloca_map} = undef if exists $fd->{alloca_map};
            $fd->{source_map} = undef if exists $fd->{source_map};
            $fd->{line_locs}  = undef if exists $fd->{line_locs};
        }
    }

    # Run a system() command and retry when Windows fails to spawn the child with the transient "Inappropriate I/O
    # control operation" error.  That failure arrives as a warning rather than an exception, so warnings are captured
    # and a few attempts are made before giving up.  A timeout is reported through the returned error, as before.
    method _system_retry ( $timeout, $code ) {
        my $status;
        my $timeout_retried = 0;
        for my $attempt ( 1 .. 5 ) {
            my @warn;
            my $err;
            {
                local $SIG{__WARN__} = sub { push @warn, @_ };
                eval {
                    local $SIG{ALRM} = sub { die "fuzz_timeout\n" };
                    alarm($timeout);
                    $status = $code->();
                    alarm(0);
                    1;
                } or $err = $@;
                alarm(0);
            }
            if ($err) {

                # A freshly linked image occasionally misses its first launch deadline even though the same bytes run
                # immediately afterwards. The test helper retries that first-launch anomaly once; do the same here so a
                # scheduler or antivirus stall is not reported as a compiler failure.
                if ( $err =~ /fuzz_timeout/ && !$timeout_retried++ ) {
                    next;
                }
                return { status => $status, error => $err };
            }
            my $spawn_failed = ( $status == -1 ) || grep {/Can't spawn/} @warn;
            return { status => $status, error => undef } unless $spawn_failed;
            select undef, undef, undef, 0.05 * $attempt;
        }
        return { status => $status, error => "spawn failed: $!" };
    }

    # A timed-out child can still hold its image open on Windows. Give the OS a moment to release it instead of
    # warning from an unlink that nobody can act on; a genuinely stuck process is reported by the exec timeout itself.
    sub _unlink_file ($file) {
        return 1 unless defined $file && length $file && -e $file;
        for my $attempt ( 1 .. 5 ) {
            return 1 if unlink $file;
            return 1 unless -e $file;
            select undef, undef, undef, 0.05 * $attempt;
        }
        return 0;
    }

    # Run a compiled executable, optionally with args and output capture.
    # Returns { exit_code, stdout, stderr, error }.
    # When capture is not requested, uses the no-shell system($file, @$argv) path for reliable exit-code propagation on
    # all platforms.
    method _exec_program( $file, %opts ) {
        my $timeout        = $opts{timeout}        // 10;
        my $argv           = $opts{args}           // [];
        my $capture_stdout = $opts{capture_stdout} // 0;
        my $capture_stderr = $opts{capture_stderr} // 0;
        my $exit_code;
        my $stdout;
        my $stderr;
        my $error;

        if ( $capture_stdout || $capture_stderr ) {
            my $out_file;
            my $err_file;
            $out_file = $self->tmpdir . '/fuzz_stdout_' . $$ . '.tmp' if $capture_stdout;
            $err_file = $self->tmpdir . '/fuzz_stderr_' . $$ . '.tmp' if $capture_stderr;
            my $qfile = $file;
            $qfile = qq{"$qfile"} if $qfile =~ /\s/;
            my $cmd = $qfile;
            $cmd .= ' ' . join ' ', map { /\s/ ? qq{"$_"} : $_ } @$argv if @$argv;
            $cmd .= ' > ' . qq{"$out_file"}  if defined $out_file;
            $cmd .= ' 2> ' . qq{"$err_file"} if defined $err_file;
            my $run = $self->_system_retry( $timeout, sub { system $cmd } );
            $error = $run->{error};

            if ( defined $out_file && -e $out_file ) {
                open my $fh, '<', $out_file or die "Cannot read $out_file: $!";
                local $/;
                $stdout = <$fh> // '';
                close $fh;
                _unlink_file($out_file);
            }
            if ( defined $err_file && -e $err_file ) {
                open my $fh, '<', $err_file or die "Cannot read $err_file: $!";
                local $/;
                $stderr = <$fh> // '';
                close $fh;
                _unlink_file($err_file);
            }
        }
        else {
            my $native_file = $file;
            $native_file =~ tr{/}{\\} if $^O eq 'MSWin32';
            my $run = $self->_system_retry( $timeout, sub { system( $native_file, @$argv ) } );
            $error = $run->{error};
        }
        unless ($error) {
            $exit_code = $? >> 8;
            $exit_code = undef if $? == -1;
            if ( $? & 127 ) {
                $error = "signal " . ( $? & 127 );
            }
        }
        return { exit_code => $exit_code, stdout => $stdout, stderr => $stderr, error => $error };
    }

    # Compile and run a generated program, return test result.
    # The program hash may include:
    #   source          - Brocken source code (required)
    #   expected        - expected integer return value (required)
    #   args            - arrayref of command-line arguments (optional)
    #   capture_stdout  - boolean, capture stdout into result (optional)
    #   capture_stderr  - boolean, capture stderr into result (optional)
    #   expected_stdout - expected stdout string for say() verification (optional)
    #   expected_stderr - expected stderr string for warn/die verification (optional)
    method test_program($program) {
        my $result
            = { source => $program->{source}, status => 'pass', expected => $program->{expected}, host => $self->host_str, seed => $self->seed };
        my $module;
        eval {
            # compile() only reads the policy fields, so this instance can be shared.  Building a throwaway one per case
            # would allocate a codegen, a linker, and a whole temporary directory, and
            # File::Temp draws from rand(), which would shift the seeded stream and change which program each case
            # number generates.
            $module = $self->brocken->compile( $program->{source} );
        };
        if ( my $err = $@ ) {
            return { %$result, status => 'compile_fail', reason => "Compile: $err" };
        }
        my $funcs;
        my $rodata;
        eval {
            $rodata = $module->rodata;
            $funcs  = $self->codegen->emit_functions( $module->functions );
        };
        undef $module;
        if ( my $err = $@ ) {
            return { %$result, status => 'codegen_fail', reason => "Codegen: $err" };
        }
        my $file;
        eval {
            my $case_tag = $program->{case_num} // $$;
            $file = $self->tmpdir . "/fuzz_output_${case_tag}" . $self->ext;

            # Always reset: a case with no string literals must not reuse the previous case's table.
            $self->linker->set_rodata( $rodata // {} );
            $self->linker->write_executable( $file, $funcs, $self->host );
        };
        $self->_release_funcs($funcs);
        undef $funcs;
        if ( my $err = $@ ) {
            _unlink_file($file);
            return { %$result, status => 'link_fail', reason => "Link: $err" };
        }
        my $want_stdout = exists $program->{expected_stdout};
        my $want_stderr = exists $program->{expected_stderr};
        my $exec_result = $self->_exec_program(
            $file,
            args           => $program->{args} // [],
            capture_stdout => ( $program->{capture_stdout} // 0 ) || $want_stdout,
            capture_stderr => ( $program->{capture_stderr} // 0 ) || $want_stderr,
            timeout        => 10
        );
        if ( $exec_result->{error} ) {
            if ( $exec_result->{error} =~ /Inappropriate/ && $file && -e $file ) {
                my $diag_dir = $self->tmpdir;
                my $src_path = "$diag_dir/fuzz_bad_source.brocken";
                open my $sfh, '>', $src_path or warn "Cannot write $src_path: $!";
                if ($sfh) { print $sfh $program->{source}; close $sfh; }
                my $exe_path = "$diag_dir/fuzz_bad_output.exe";
                copy( $file, $exe_path ) if -e $file;
                warn "CAPTURED bad exe: source=$src_path exe=$exe_path\n";
            }
            _unlink_file($file);
            my $reason = $exec_result->{error} =~ /fuzz_timeout/ ? "Exec: timeout" : "Exec: $exec_result->{error}";
            return { %$result, status => 'exec_fail', reason => $reason };
        }
        unless ( defined $exec_result->{exit_code} ) {
            _unlink_file($file);
            return { %$result, status => 'exec_fail', reason => 'System could not spawn process' };
        }
        _unlink_file($file);
        if ( $program->{capture_stdout} ) { $result->{stdout} = $exec_result->{stdout} }
        if ( $program->{capture_stderr} ) { $result->{stderr} = $exec_result->{stderr} }
        my $exit_code       = $exec_result->{exit_code};
        my $masked_expected = $program->{expected} & 0xFF;
        if ( $exit_code != $masked_expected ) {
            return {
                %$result,
                status => 'fail',
                reason => "Expected " . $program->{expected} . " (masked $masked_expected), got $exit_code",
                got    => $exit_code
            };
        }
        if ($want_stdout) {
            my $got = $exec_result->{stdout}      // '';
            my $exp = $program->{expected_stdout} // '';
            if ( $got ne $exp ) {
                return {
                    %$result,
                    status     => 'fail',
                    reason     => "Stdout mismatch: expected " . _dquot($exp) . ", got " . _dquot($got),
                    got_stdout => $got,
                    exp_stdout => $exp
                };
            }
        }
        if ($want_stderr) {
            my $got = $exec_result->{stderr}      // '';
            my $exp = $program->{expected_stderr} // '';
            if ( $got ne $exp ) {
                return {
                    %$result,
                    status     => 'fail',
                    reason     => "Stderr mismatch: expected " . _dquot($exp) . ", got " . _dquot($got),
                    got_stderr => $got,
                    exp_stderr => $exp
                };
            }
        }
        return $result;
    }

    # Phase F2: Multi-function program support Generate a random sub declaration with typed params, local vars, body
    # statements, and a return statement.
    # Returns a metadata hashref suitable for _gen_call_assign / _simulate_call, or undef if generation failed (e.g. no
    # valid body statements).
    # The pool includes recursive names (factorial, sum_to) which are dispatched to _gen_recursive_sub_by_name instead
    # of the regular body generator.
    method _gen_sub_decl($used_names) {
        my @POOL  = qw[helper adder getval compute transform fold double triple factorial sum_to];
        my @avail = grep { !$used_names->{$_} } @POOL;
        return undef if @avail == 0;
        my $name = $avail[ $self->_rand_int($#avail) ];
        $used_names->{$name} = 1;
        if ( $name eq 'factorial' || $name eq 'sum_to' ) {
            return $self->_gen_recursive_sub_by_name($name);
        }
        my $n_params = $self->_rand_int(3);    # 0-2 params
        my @params;
        my @param_names;
        for my $pi ( 1 .. $n_params ) {
            my ( $bits, $signed ) = $self->_gen_sub_body_type();
            my $pname = 'p' . $pi;
            push @params, { name => $pname, bits => $bits, signed => $signed };
            push @param_names, $pname;
        }
        my ( $ret_bits, $ret_signed ) = $self->_gen_sub_body_type();
        my $ret_keyword = $self->_type_keyword( $ret_bits, $ret_signed );

        # Body scope: params + local vars
        my $body_vars      = {};
        my $body_var_types = {};
        for my $p (@params) {
            $body_var_types->{ $p->{name} } = { bits => $p->{bits}, signed => $p->{signed} };
        }
        my $n_locals = $self->_rand_int(3) + 1;    # 1-3 locals, always at least 1
        my @local_names;
        my @local_decls;
        for my $li ( 1 .. $n_locals ) {
            my $lname = 'l' . $li;
            push @local_names, $lname;
            my ( $bits, $signed ) = $self->_gen_sub_body_type();
            $body_var_types->{$lname} = { bits => $bits, signed => $signed };
            my $init_val = $self->_rand_typed_val( $bits, $signed );
            $body_vars->{$lname} = $init_val;
            my $keyword = $self->_type_keyword( $bits, $signed );
            my $fmt     = $self->_fmt_val( $init_val, $bits, $signed );
            push @local_decls, "my $keyword \$$lname = $fmt;";
        }
        my @all_body_var_names = ( @param_names, @local_names );
        my $n_body             = $self->_rand_int(4) + 1;          # 1-4 body statements
        my @body_items;
        for my $bi ( 1 .. $n_body ) {
            my $item = $self->_gen_body_assign( $body_vars, $body_var_types, \@all_body_var_names );
            push @body_items, $item if $item->{code};
        }
        return undef if @body_items == 0;
        my $ret_var    = $all_body_var_names[ $self->_rand_int($#all_body_var_names) ];
        my $param_code = join ', ',     map { $self->_type_keyword( $_->{bits}, $_->{signed} ) . ' $' . $_->{name} } @params;
        my $body_code  = join "\n    ", @local_decls, map { $_->{code} } @body_items;
        my $code       = "sub $name($param_code) :returns($ret_keyword) {\n    $body_code\n    return \$$ret_var;\n}";
        return {
            name           => $name,
            params         => \@params,
            param_names    => \@param_names,
            return_type    => { bits => $ret_bits, signed => $ret_signed },
            return_var     => $ret_var,
            body_items     => \@body_items,
            body_vars      => $body_vars,
            body_var_types => $body_var_types,
            code           => $code
        };
    }

    # Generate a recursive sub by name (factorial or sum_to).
    # The name is already chosen and marked used by the caller.
    # Returns metadata with recursive_sim coderef for simulation.
    # Recursive subs are called with small literal values to avoid deep stacks.
    method _gen_recursive_sub_by_name($name) {
        my $code;
        my $sim;
        if ( $name eq 'factorial' ) {
            $code = "sub factorial(i64 \$n) :returns(i64) {\n    if (\$n <= 1) { return 1; }\n    return \$n * factorial(\$n - 1);\n}";
            $sim  = sub {
                my $n = shift;
                return 1 if $n <= 1;
                my $r = 1;
                for my $i ( 2 .. $n ) { $r *= $i }
                return $r;
            };
        }
        else {
            $code = "sub sum_to(i64 \$n) :returns(i64) {\n    if (\$n <= 0) { return 0; }\n    return \$n + sum_to(\$n - 1);\n}";
            $sim  = sub {
                my $n = shift;
                return 0 if $n <= 0;
                return $n * ( $n + 1 ) / 2;
            };
        }
        return {
            name           => $name,
            params         => [ { name => 'n', bits => 64, signed => 1 } ],
            param_names    => ['n'],
            return_type    => { bits => 64, signed => 1 },
            body_items     => [],
            body_vars      => {},
            body_var_types => {},
            code           => $code,
            recursive_sim  => $sim
        };
    }

    # Generate a function-call assignment: $dst = funcname($arg1, ...).
    # Picks a random previously-defined sub, matches args to param types (preferring compatible existing vars, falling
    # back to literals), and simulates the call for expected-value tracking.
    # Recursive subs always use small literal arguments (0-10) to avoid deep stack recursion in the compiled binary.
    method _gen_call_assign( $vars, $var_types, $var_names, $subs_meta ) {
        return { code => undef } if scalar( $subs_meta->@* ) < 1;
        my $dst = $var_names->[ $self->_rand_int( $#{$var_names} ) ];
        my $sub = $subs_meta->[ $self->_rand_int( $#{$subs_meta} ) ];
        my @args;
        my @arg_codes;
        for my $p ( $sub->{params}->@* ) {
            if ( $sub->{recursive_sim} ) {
                my $val = $self->_rand_int(10) + 1;
                push @args,      $val;
                push @arg_codes, $self->_fmt_val( $val, $p->{bits}, $p->{signed} );
            }
            else {
                my @compat = grep { $var_types->{$_}{bits} == $p->{bits} && $var_types->{$_}{signed} eq $p->{signed} } $var_names->@*;
                if (@compat) {
                    my $arg = $compat[ $self->_rand_int($#compat) ];
                    push @args,      $vars->{$arg};
                    push @arg_codes, '$' . $arg;
                }
                else {
                    my $val = $self->_rand_typed_val( $p->{bits}, $p->{signed} );
                    push @args,      $val;
                    push @arg_codes, $self->_fmt_val( $val, $p->{bits}, $p->{signed} );
                }
            }
        }
        my $result;
        eval { $result = $self->_simulate_call( $sub, \@args ); };
        if ( defined $result && !$@ ) {
            $self->_store_var( $vars, $var_types, $dst, $result, 0 );
        }
        my $code = "\$$dst = " . $sub->{name} . '(' . join( ', ', @arg_codes ) . ');';
        return { code => $code };
    }

    # Simulate a call to a sub defined by _gen_sub_decl or _gen_recursive_sub.
    # For regular subs, snapshots body_vars, binds params, applies body_items, reads return_var, then restores snapshot.
    # For recursive subs, delegates to the recursive_sim coderef.
    method _simulate_call( $sub_meta, $args_av ) {
        if ( $sub_meta->{recursive_sim} ) {
            my $rec = $sub_meta->{recursive_sim}( $args_av->[0] );
            my $rt  = $sub_meta->{return_type};
            return $rt ? $self->_clamp_to_type( $rec, $rt->{bits}, $rt->{signed} ) : $rec;
        }
        my $body_vars = $sub_meta->{body_vars};
        my %snapshot  = %$body_vars;
        for my $i ( 0 .. $#{ $sub_meta->{params} } ) {
            my $p = $sub_meta->{params}[$i];
            $body_vars->{ $p->{name} } = $self->_clamp_to_type( $args_av->[$i], $p->{bits}, $p->{signed} );
        }

        # A divide by zero inside a callee aborts that call with a zero return value and sets err_code; it does not end
        # the caller. Stop applying this body at the first fault, restore the fatal-division flag for the caller, and
        # return zero. Top-level divides still stop generation and force exit zero.
        my $saved_div_zero  = $div_zero_hit;
        my $callee_div_zero = 0;
        for my $item ( $sub_meta->{body_items}->@* ) {
            $item->{apply}->();
            if ($div_zero_hit) {
                $callee_div_zero = 1;
                last;
            }
        }
        $div_zero_hit = $saved_div_zero;
        my $result = $callee_div_zero ? 0 : $body_vars->{ $sub_meta->{return_var} };
        for my $key ( sort keys %snapshot ) {
            $body_vars->{$key} = $snapshot{$key};
        }
        my $rt = $sub_meta->{return_type};
        return $rt ? $self->_clamp_to_type( $result, $rt->{bits}, $rt->{signed} ) : $result;
    }

    # Return a random integer type (no float) suitable for sub body variables.
    # This keeps sub body operations simple (int-only binop/unop from _gen_body_assign).
    method _gen_sub_body_type() {
        my @types   = ( [ 1, 1 ], [ 8, 1 ], [ 8, 0 ], [ 16, 1 ], [ 16, 0 ], [ 32, 1 ], [ 32, 0 ], [ 64, 1 ], [ 64, 0 ], [ 128, 1 ] );
        my @weights = ( 1, 2, 1, 2, 1, 3, 2, 4, 2, 1 );
        my $total   = 0;
        $total += $_ for @weights;
        my $r = $self->_rand_int( $total - 1 );
        for my $i ( 0 .. $#types ) {
            $r -= $weights[$i];
            return $types[$i]->@* if $r < 0;
        }
        return ( 64, 1 );
    }

    # Run a fuzz case by its compact hex case_id.
    # Equivalent to decode_case_id($id) -> new(seed=N)->run_case(...).
    sub run_case_id ($case_id) {
        my ( $seed, $case_num, $max_ops, $max_vars, $profile ) = decode_case_id($case_id);
        my $fuzz = Brocken::Fuzz->new( seed => $seed, profile => $profile );
        return $fuzz->run_case( $case_num, $max_ops, $max_vars );
    }

    # Minimize a case id. Regeneration repeats the exact same seeded draw sequence as run_case_id(), but stops before
    # testing so minimize() can own the baseline test and every candidate test. The returned hash has the same shape as
    # minimize(), with case_id filled in from the caller.
    sub minimize_case_id ( $case_id, %opts ) {
        my ( $seed, $case_num, $max_ops, $max_vars, $profile ) = decode_case_id($case_id);
        my $fuzz = Brocken::Fuzz->new( seed => $seed, profile => $profile );
        srand($seed);
        $rand_calls = 0;
        my $program;
        for my $i ( 1 .. $case_num ) {
            $program = $fuzz->generate_program( $max_ops, $max_vars );
        }
        die "case id '$case_id' did not produce a program\n" unless $program;
        $program->{case_num} = $case_num;
        $program->{case_id}  = $case_id;
        return $fuzz->minimize( $program, %opts );
    }
};
#
1;

=head1 NAME

Brocken::Fuzz - deterministic Brocken program generator and failure minimizer

=head1 FUZZ MINIMIZATION

=head2 Synopsis

    use Brocken::Fuzz;

    # Minimize a program you already have.
    my $fuzz   = Brocken::Fuzz->new( seed => 1 );
    my $result = $fuzz->minimize( {
        source   => $source,
        expected => 3,
    } );

    # Regenerate and minimize a reported case id.
    my $from_id = Brocken::Fuzz::minimize_case_id($case_id, max_tests => 300);

    say $result->{source};
    say $result->{signature};

=head2 C<minimize( $program, %opts )>

Runs C<test_program> on C<$program>, then repeatedly rewrites only its C<source> while preserving the failure. Every
other key in C<$program> (including C<expected>, stdout/stderr expectations, and command-line arguments) is passed
through unchanged.

C<%opts> accepts C<max_tests> (default 500) and C<max_rounds> (default 20). An explicit C<signature> may be supplied to
override the computed baseline signature.

If the baseline passes, no reduction is attempted: the returned hash has C<tests =E<gt> 0>, C<rounds =E<gt> 0>, and
C<result> equal to C<baseline>. If the baseline fails, each candidate is compiled and run. A candidate is kept only
when it still fails, has the same failure signature, and keeps the same sequence of observable statements (C<exit>,
C<return>, C<say>, C<print>, C<die>, C<warn>, C<throw>).

The returned hash contains C<source>, C<case_id> (when supplied), C<signature>, C<tests>, C<rounds>, C<baseline>, and
C<result>.

=head2 C<minimize_case_id( $case_id, %opts )>

Decodes the case ID, regenerates the exact program with the recorded seed/profile, and calls C<minimize>. C<%opts> is
passed through. The returned hash is the same shape as C<minimize>, with C<case_id> filled in.

=head2 Failure signatures

A signature is C<status|normalized reason>, followed by exact C<expected>, C<exp_stdout>, C<exp_stderr>, C<got>,
C<got_stdout>, and C<got_stderr> fields when present, followed by C<anchor=E<lt>observable statementsE<gt>> when a
source is supplied. The normalized reason erases constants, quoted strings, generated variable names, and source
locations, but never erases the status. This prevents a reducer from drifting from a wrong exit code into a compile
failure, or into an unrelated program that merely happens to return the same observed value.

The internal helper C<_failure_signature( $result, $source = undef )> implements this rule. Passing C<$source> adds the
source anchor.

=head2 Reduction passes

C<_minimize_source( $source, $accept, %opts )> is a generic, host-independent delta debugger. Each round runs three
passes, restarting a pass whenever it succeeds:

=over 4

=item 1. Chunk deletion

Remove one statement, or one whole brace-delimited body, at a time.

=item 2. Assignment simplification

Replace one assignment right-hand side with C<0>.

=item 3. Literal simplification

Replace one numeric literal with C<0> and then C<1>, or one string literal with the empty string.

=back

Rounds repeat while any pass makes progress. A seen-set, C<max_tests>, and C<max_rounds> keep the search deterministic
and bounded. The result is a valid reproducer, not necessarily a global minimum.

=head2 Command line

    perl bin/fuzz_runner.pl --minimize 0102030405060708090a
    perl bin/fuzz_runner.pl -m 0102030405060708090a --max-tests 200 --max-rounds 10

C<--minimize> and C<--id> are mutually exclusive. C<--minimize> prints the baseline failure, signature, test count,
round count, and minimized source. It exits 0 for a passing case and 1 for a failing case.

See L<docs/fuzzing.md> for the case-ID format, triage workflow, examples, and full caveats.

=cut
