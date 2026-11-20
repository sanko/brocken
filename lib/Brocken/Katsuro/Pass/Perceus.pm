use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
use Scalar::Util qw[refaddr];

# Katsuro's lowering already emits the raw material a Perceus pass needs: refcount operations are explicit IR
# instructions, lexical variables are loads/stores through their alloca, and owned call results are classified before
# any body is lowered. This pass consumes that IR rather than duplicating the front-end ownership analysis.
#
# Three transformations are performed, all deliberately local and conservative:
#
#   1. Borrow annotations. A parameter whose slot is never overwritten and never incref'd is recorded as borrowed. The
#      existing Caller-Borrows lowering convention remains the authority; this fact is metadata for later stages and
#      diagnostics, not a new calling convention.
#   2. RC elision. A return-affine `incref`/`decref` pair on the same lexical slot, with no intervening use, store, or
#      control-flow edge, is redundant: return lowering takes the caller's reference before scope cleanup reads
#      `%__heap_base`. Other net-zero pairs are left alone because their intermediate RC is observable to the trial
#      deletion suspect buffer (notably weak locals and `unweaken`).
#   3. Terminal affine moves. When a returned slot's incref/decref pair is elided, the return is annotated as a move:
#      the reference the local already owned is handed to the caller instead of taking a fresh one that is immediately
#      released by scope cleanup.
#
# Only user functions are rewritten. The module's retained prefix is the snapshotted core runtime, whose IR objects
# are shared by every compile in the process and must not be mutated here.

class Brocken::Katsuro::Pass::Perceus v0.0.1 {
    method run($module) {
        my %annotations;
        my $functions = $module->functions;
        my $start     = $module->retained // 0;
        for my $idx ( $start .. $#$functions ) {
            my $func = $functions->[$idx];
            next unless $func && $func->blocks->@*;
            $annotations{ $func->name } = $self->analyze_function($func);
        }
        return \%annotations;
    }

    method analyze_function($func) {
        my %info = (
            borrowed_params => {},
            terminal_moves  => {},
            elided_rc_pairs => 0,
        );

        my ( $slot_names, $param_slots ) = $self->_collect_slots($func);
        $info{borrowed_params} = $self->_infer_borrowed_params( $func, $param_slots );

        my %remove;
        $info{elided_rc_pairs} = $self->_elide_rc_pairs( $func, \%remove, $slot_names, $info{terminal_moves} );

        if (%remove) {
            for my $block ( $func->blocks->@* ) {
                my @kept = grep { !$remove{ refaddr($_) } } $block->instructions->@*;
                $block->instructions->@* = @kept;
            }
        }
        return \%info;
    }

    # Map a lexical alloca to its source name, and map each parameter's initial spill slot to the parameter itself.
    # The latter is what lets `borrowed_params` be inferred from IR instead of from the AST that produced it.
    method _collect_slots($func) {
        my (%slot_names, %param_direct);
        for my $param ( $func->params->@* ) {
            $param_direct{ $self->_direct_key($param) } = $param->name // '<unnamed>';
        }
        my %param_slots;
        for my $block ( $func->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                if ( $inst->isa('Brocken::Lindsay::IR::Instruction::Alloca') ) {
                    $slot_names{ 'slot:' . refaddr($inst) } = $inst->name // '<anon>';
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Store') ) {
                    my ( $value, $ptr ) = $inst->operands->@*;
                    my $storage = $self->_storage_key($ptr);
                    next unless defined $storage;
                    my $vkey = $self->_direct_key($value);
                    $param_slots{$storage} = $param_direct{$vkey} if defined $vkey && exists $param_direct{$vkey};
                }
            }
        }
        return ( \%slot_names, \%param_slots );
    }

    # A parameter that is only spilled once and never takes a new reference or a new value keeps the caller's borrow.
    # Overwrites and increfs are enough to disprove that; anything else is left unannotated, so a miss costs only the
    # metadata, never correctness.
    method _infer_borrowed_params($func, $param_slots) {
        my %param_values;
        for my $param ( $func->params->@* ) {
            my $key = $self->_direct_key($param);
            $param_values{$key} = $param->name if defined $key;
        }
        my %overwritten;
        my %increfed;

        for my $block ( $func->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                if ( $inst->isa('Brocken::Lindsay::IR::Instruction::Store') ) {
                    my ( $value, $ptr ) = $inst->operands->@*;
                    my $storage = $self->_storage_key($ptr);
                    next unless defined $storage && exists $param_slots->{$storage};
                    my $vkey = $self->_direct_key($value);
                    if ( defined $vkey && exists $param_values{$vkey} && $param_values{$vkey} eq $param_slots->{$storage} ) {
                        next;
                    }
                    $overwritten{ $param_slots->{$storage} } = 1;
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Incref') ) {
                    my $value = $inst->operands->[0];
                    my $dkey = $self->_direct_key($value);
                    my $pname = defined $dkey && exists $param_values{$dkey} ? $param_values{$dkey} : undef;
                    $pname //= $param_slots->{ $self->_value_key($value) // '' };
                    $increfed{$pname} = 1 if defined $pname;
                }
            }
        }

        my %borrowed;
        for my $name ( values %$param_slots ) {
            next if $overwritten{$name} || $increfed{$name};
            $borrowed{$name} = 1;
        }
        return \%borrowed;
    }

    # Cancel redundant return-affine incref/decref pairs. The canonical key follows a load back to its alloca, which is
    # necessary because return lowering and scope cleanup emit separate loads of the same lexical slot.
    method _elide_rc_pairs($func, $remove, $slot_names, $terminal) {
        my $count = 0;
        for my $block ( $func->blocks->@* ) {
            my $insts = $block->instructions;
            my %claimed;
            for my $i ( 0 .. $#$insts ) {
                my $inc = $insts->[$i];
                next unless $inc->isa('Brocken::Lindsay::IR::Instruction::Incref');
                next if $claimed{$i} || $remove->{ refaddr($inc) };
                my $key = $self->_value_key( $inc->operands->[0] );
                next unless defined $key;
                for my $j ( $i + 1 .. $#$insts ) {
                    my $dec = $insts->[$j];
                    next unless $dec->isa('Brocken::Lindsay::IR::Instruction::Decref');
                    next if $claimed{$j} || $remove->{ refaddr($dec) };
                    next unless ( $self->_value_key( $dec->operands->[0] ) // '' ) eq $key;
                    next unless $self->_clean_range( $insts, $i, $j, $key, $remove );

                    # Only return-affine pairs are cancelled. A net-zero pair elsewhere can still be observable through
                    # the trial-deletion suspect buffer: weak variables and `unweaken` rely on the intermediate live
                    # value between the two operations. Return lowering is the case that is provably redundant: the
                    # increment exists only to hand the local's reference to the caller before cleanup runs.
                    my $returned = 0;
                    for my $k ( $j + 1 .. $#$insts ) {
                        my $ret = $insts->[$k];
                        next unless $ret->isa('Brocken::Lindsay::IR::Instruction::Ret');
                        my $ret_val = $ret->operands->[0];
                        $returned = 1 if defined $ret_val && ( $self->_value_key($ret_val) // '' ) eq $key;
                        last;
                    }
                    next unless $returned;

                    $claimed{$i} = $claimed{$j} = 1;
                    $remove->{ refaddr($inc) } = $inc;
                    $remove->{ refaddr($dec) } = $dec;
                    ++$count;
                    $terminal->{ $slot_names->{$key} // $self->_key_label($key) } = 1;
                    last;
                }
            }
        }
        return $count;
    }

    # Nothing between the two RC operations may consume the value, overwrite its slot, or cross a control-flow edge.
    # Loads from the same alloca are fine: a fresh SSA name reading the same slot is how scope cleanup spells its decref.
    method _clean_range($insts, $from, $to, $key, $remove) {
        for my $idx ( $from + 1 .. $to - 1 ) {
            my $inst = $insts->[$idx];
            next if $remove->{ refaddr($inst) };
            return 0 if $inst->isa('Brocken::Lindsay::IR::Instruction::Ret')
                     || $inst->isa('Brocken::Lindsay::IR::Instruction::Br')
                     || $inst->isa('Brocken::Lindsay::IR::Instruction::CondBr');

            if ( $inst->isa('Brocken::Lindsay::IR::Instruction::Store') ) {
                my $ptr = $inst->operands->[1];
                return 0 if defined $ptr && ( $self->_storage_key($ptr) // '' ) eq $key;
            }
            for my $op ( $inst->operands->@* ) {
                next unless defined $op;
                my $op_key = $self->_value_key($op);
                return 0 if defined $op_key && $op_key eq $key;
            }
        }
        return 1;
    }

    # Direct identity of an SSA value. Constants are not RC-tracked; their textual key is enough to avoid accidentally
    # pairing two different constants with the same pointer identity.
    method _direct_key($v) {
        return undef unless ref $v;
        return 'value:' . refaddr($v) if $v->isa('Brocken::Lindsay::IR::Value');
        return undef;
    }

    # The alloca a load reads, if any. This is the canonical name of a lexical slot.
    method _storage_key($v) {
        return undef unless ref $v;
        return 'slot:' . refaddr($v)
            if $v->isa('Brocken::Lindsay::IR::Instruction::Alloca')
            || $v->isa('Brocken::Lindsay::IR::CellRef');
        return undef;
    }

    method _storage_key_of_value($v) {
        return undef unless ref $v && $v->isa('Brocken::Lindsay::IR::Instruction::Load');
        return $self->_storage_key( $v->operands->[0] );
    }

    # Follow a value back to its lexical slot when possible, falling back to its SSA identity.
    method _value_key($v) {
        my $slot = $self->_storage_key_of_value($v);
        return $slot if defined $slot;
        return $self->_direct_key($v);
    }

    method _key_label($key) {
        return $key // '<none>';
    }
}
#
1;
