use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
use Brocken::Lindsay::IR;
class Brocken::Lindsay::IR::Builder v0.0.1 {
    field $insert_block : reader = undef;
    field $current_file : reader : writer = '';
    field $id_counter = 0;
    #
    method position_at_end($block) { $insert_block = $block }
    method _next_id()              { '%' . $id_counter++ }
    method id_counter()            {$id_counter}
    method set_id_counter($n)      { $id_counter = $n }

    # `$result_type` overrides the result width, which a narrowing `and` needs: the mask keeps the operand's own type
    # but the instruction must carry the type it narrows *to*, or the ABI classifies the result by the source width
    # (a u128 masked down to 64 bits still read as an i128 at the call site, so it went to the stack while the callee
    # expected it in a register).
    method build_binop( $opcode, $lhs, $rhs, $name = undef, $line = 0, $col = 0, $result_type = undef ) {
        my $inst = Brocken::Lindsay::IR::Instruction->new(
            name     => $name        // $self->_next_id(),
            type     => $result_type // $lhs->type,
            opcode   => $opcode,
            operands => [ $lhs, $rhs ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_add( $lhs, $rhs, $name = undef, $line = 0, $col = 0, $result_type = undef ) {
        $self->build_binop( 'add', $lhs, $rhs, $name, $line, $col, $result_type );
    }

    method build_sub( $lhs, $rhs, $name = undef, $line = 0, $col = 0, $result_type = undef ) {
        $self->build_binop( 'sub', $lhs, $rhs, $name, $line, $col, $result_type );
    }
    method build_mul( $lhs, $rhs, $name  = undef, $line = 0, $col = 0 ) { $self->build_binop( 'mul',  $lhs, $rhs, $name, $line, $col ) }
    method build_div( $lhs, $rhs, $name  = undef, $line = 0, $col = 0 ) { $self->build_binop( 'div',  $lhs, $rhs, $name, $line, $col ) }
    method build_rem( $lhs, $rhs, $name  = undef, $line = 0, $col = 0 ) { $self->build_binop( 'rem',  $lhs, $rhs, $name, $line, $col ) }
    method build_shl( $lhs, $rhs, $name  = undef, $line = 0, $col = 0 ) { $self->build_binop( 'shl',  $lhs, $rhs, $name, $line, $col ) }
    method build_lshr( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'lshr', $lhs, $rhs, $name, $line, $col ) }
    method build_ashr( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'ashr', $lhs, $rhs, $name, $line, $col ) }

    method build_and( $lhs, $rhs, $name = undef, $line = 0, $col = 0, $result_type = undef ) {
        $self->build_binop( 'and', $lhs, $rhs, $name, $line, $col, $result_type );
    }
    method build_or( $lhs, $rhs, $name  = undef, $line = 0, $col = 0 ) { $self->build_binop( 'or',  $lhs, $rhs, $name, $line, $col ) }
    method build_xor( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'xor', $lhs, $rhs, $name, $line, $col ) }
    method build_min( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'min', $lhs, $rhs, $name, $line, $col ) }
    method build_max( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'max', $lhs, $rhs, $name, $line, $col ) }

    method build_unop( $opcode, $operand, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction->new(
            name     => $name // $self->_next_id(),
            type     => $operand->type,
            opcode   => $opcode,
            operands => [$operand],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }
    method build_neg( $operand, $name  = undef, $line = 0, $col = 0 ) { $self->build_unop( 'neg',  $operand, $name, $line, $col ) }
    method build_abs( $operand, $name  = undef, $line = 0, $col = 0 ) { $self->build_unop( 'abs',  $operand, $name, $line, $col ) }
    method build_sqrt( $operand, $name = undef, $line = 0, $col = 0 ) { $self->build_unop( 'sqrt', $operand, $name, $line, $col ) }

    method build_zext( $val, $target_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Zext->new(
            name        => $name // $self->_next_id(),
            type        => $target_type,
            opcode      => 'zext',
            target_type => $target_type,
            operands    => [$val],
            parent      => $insert_block,
            file        => $current_file,
            line        => $line,
            col         => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_sext( $val, $target_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Sext->new(
            name        => $name // $self->_next_id(),
            type        => $target_type,
            opcode      => 'sext',
            target_type => $target_type,
            operands    => [$val],
            parent      => $insert_block,
            file        => $current_file,
            line        => $line,
            col         => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_sitofp( $val, $target_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::SIToFP->new(
            name        => $name // $self->_next_id(),
            type        => $target_type,
            opcode      => 'sitofp',
            target_type => $target_type,
            operands    => [$val],
            parent      => $insert_block,
            file        => $current_file,
            line        => $line,
            col         => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fptosi( $val, $target_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FPToSI->new(
            name        => $name // $self->_next_id(),
            type        => $target_type,
            opcode      => 'fptosi',
            target_type => $target_type,
            operands    => [$val],
            parent      => $insert_block,
            file        => $current_file,
            line        => $line,
            col         => $col
        );
        return $insert_block->append_inst($inst);
    }
    method build_udiv( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'udiv', $lhs, $rhs, $name, $line, $col ) }
    method build_urem( $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) { $self->build_binop( 'urem', $lhs, $rhs, $name, $line, $col ) }

    method build_frame_addr( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FrameAddr->new(
            name   => $name // $self->_next_id(),
            type   => Brocken::Lindsay::IR::Type::ptr(),
            opcode => 'frame_addr',
            parent => $insert_block,
            file   => $current_file,
            line   => $line,
            col    => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_func_addr( $target, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FuncAddr->new(
            name   => $name // $self->_next_id(),
            type   => Brocken::Lindsay::IR::Type::ptr(),
            opcode => 'func_addr',
            target => $target,
            parent => $insert_block,
            file   => $current_file,
            line   => $line,
            col    => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_phi( $type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Phi->new(
            name   => $name // $self->_next_id(),
            type   => $type,
            opcode => 'phi',
            parent => $insert_block,
            file   => $current_file,
            line   => $line,
            col    => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_select( $cond, $true_val, $false_val, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Select->new(
            name     => $name // $self->_next_id(),
            type     => $true_val->type,
            opcode   => 'select',
            operands => [ $cond, $true_val, $false_val ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_gep( $base_type, $ptr, $indices, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::GetElementPtr->new(
            name      => $name // $self->_next_id(),
            type      => Brocken::Lindsay::IR::Type::ptr(),
            opcode    => 'getelementptr',
            base_type => $base_type,
            operands  => [ $ptr, $indices->@* ],
            parent    => $insert_block,
            file      => $current_file,
            line      => $line,
            col       => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_struct_gep( $struct_type, $ptr, $field_idx, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::GetElementPtr->new(
            name             => $name // $self->_next_id(),
            type             => Brocken::Lindsay::IR::Type::ptr(),
            opcode           => 'getelementptr',
            base_type        => $struct_type,
            struct_field_idx => $field_idx,
            operands         => [
                $ptr,
                Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ),
                Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => $field_idx )
            ],
            parent => $insert_block,
            file   => $current_file,
            line   => $line,
            col    => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_icmp( $predicate, $lhs, $rhs, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ICmp->new(
            name      => $name // $self->_next_id(),
            type      => Brocken::Lindsay::IR::Type::i1(),
            opcode    => 'icmp',
            predicate => $predicate,
            operands  => [ $lhs, $rhs ],
            parent    => $insert_block,
            file      => $current_file,
            line      => $line,
            col       => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_br( $dest_block, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Br->new(
            name       => undef,
            type       => Brocken::Lindsay::IR::Type::void(),
            opcode     => 'br',
            dest_block => $dest_block,
            parent     => $insert_block,
            file       => $current_file,
            line       => $line,
            col        => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_cond_br( $cond_val, $true_block, $false_block, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CondBr->new(
            name        => undef,
            type        => Brocken::Lindsay::IR::Type::void(),
            opcode      => 'br',
            operands    => [$cond_val],
            true_block  => $true_block,
            false_block => $false_block,
            parent      => $insert_block,
            file        => $current_file,
            line        => $line,
            col         => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_ret( $val = undef, $line = 0, $col = 0 ) {
        my $type = defined $val ? $val->type : Brocken::Lindsay::IR::Type::void();
        my $inst = Brocken::Lindsay::IR::Instruction::Ret->new(
            name     => undef,
            type     => $type,
            opcode   => 'ret',
            operands => defined $val ? [$val] : [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_call( $callee, $args, $name = undef, $line = 0, $col = 0 ) {
        my $type = $callee->return_type;
        my $inst = Brocken::Lindsay::IR::Instruction::Call->new(
            name     => $type->kind eq 'void' ? undef : ( $name // $self->_next_id() ),
            type     => $type,
            opcode   => 'call',
            callee   => $callee,
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # An indirect call through a runtime function pointer. There is no `Function` object, so the return type is passed
    # explicitly rather than read off the callee.
    method build_call_indirect( $callee, $args, $ret_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CallIndirect->new(
            name     => $ret_type->kind eq 'void' ? undef : ( $name // $self->_next_id() ),
            type     => $ret_type,
            opcode   => 'call_indirect',
            callee   => $callee,
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_alloca( $type, $name = undef, $count = undef, $line = 0, $col = 0, $debug_name = undef, $debug_type_name = undef ) {
        $count = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $count ) if defined $count && !ref $count;
        my $inst = Brocken::Lindsay::IR::Instruction::Alloca->new(
            name            => $name // $self->_next_id(),
            type            => Brocken::Lindsay::IR::Type::ptr(),
            opcode          => 'alloca',
            allocated_type  => $type,
            count           => $count,
            debug_name      => $debug_name,
            debug_type_name => $debug_type_name,
            parent          => $insert_block,
            file            => $current_file,
            line            => $line,
            col             => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_load( $type, $ptr, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Load->new(
            name     => $name // $self->_next_id(),
            type     => $type,
            opcode   => 'load',
            operands => [$ptr],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_store( $val, $ptr, $line = 0, $col = 0, $type = undef ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Store->new(
            name     => undef,
            type     => $type // Brocken::Lindsay::IR::Type::void(),
            opcode   => 'store',
            operands => [ $val, $ptr ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_syscall( $args, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Syscall->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'syscall',
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_box( $val, $name = undef, $line = 0, $col = 0, $heap_base = undef ) {
        my @operands = ($val);
        push @operands, $heap_base if $heap_base;
        my $inst = Brocken::Lindsay::IR::Instruction::Box->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::dynamic(),
            opcode   => 'box',
            operands => \@operands,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_unbox( $dynamic_val, $dest_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::Unbox->new(
            name     => $name // $self->_next_id(),
            type     => $dest_type,
            opcode   => 'unbox',
            operands => [$dynamic_val],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_i128( $lo, $hi, $dest_type, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::BuildI128->new(
            name     => $name // $self->_next_id(),
            type     => $dest_type,
            opcode   => 'build_i128',
            operands => [ $lo, $hi ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_i128_word( $wide, $word, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::I128Word->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'i128_word',
            operands => [$wide],
            word     => $word,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_incref( $val, $line = 0, $col = 0, $heap_base = undef ) {
        my @operands = defined $heap_base ? ( $val, $heap_base ) : ($val);
        my $inst     = Brocken::Lindsay::IR::Instruction::Incref->new(
            name     => undef,
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'incref',
            operands => \@operands,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_decref( $val, $line = 0, $col = 0, $heap_base = undef ) {
        my @operands = defined $heap_base ? ( $val, $heap_base ) : ($val);
        my $inst     = Brocken::Lindsay::IR::Instruction::Decref->new(
            name     => undef,
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'decref',
            operands => \@operands,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_create( $callee, $args, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'fiber_create',
            callee   => $callee,
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_transfer( $fiber, $val, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberTransfer->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::dynamic(),
            opcode   => 'fiber_transfer',
            operands => [ $fiber, $val ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_yield( $val, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberYield->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::dynamic(),
            opcode   => 'fiber_yield',
            operands => [$val],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_return( $val, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberReturn->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::dynamic(),
            opcode   => 'fiber_return',
            operands => [$val],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_done( $fiber, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberDone->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'fiber_done',
            operands => [$fiber],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_id( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberId->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'fiber_id',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_fiber_pin( $fiber, $tid, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::FiberPin->new(
            name     => undef,
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'fiber_pin',
            operands => [ $fiber, $tid ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_isolate_create( $callee, $args, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::IsolateCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'isolate_create',
            callee   => $callee,
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_isolate_join( $isolate, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::IsolateJoin->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'isolate_join',
            operands => [$isolate],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_create( $callee, $args, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'thread_create',
            callee   => $callee,
            operands => $args,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_join( $thread, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadJoin->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'thread_join',
            operands => [$thread],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_join_result( $thread, $value_slot, $exception_slot, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadJoinResult->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'thread_join_result',
            operands => [ $thread, $value_slot, $exception_slot ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_detach( $thread, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadDetach->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'thread_detach',
            operands => [$thread],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_id( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadId->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'thread_id',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_yield( $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadYield->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'thread_yield',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # The source lowerer clamps the duration to non-negative milliseconds and derives the POSIX timespec split once, so
    # every native backend consumes the same three canonical operands. Windows uses only the first one.
    method build_thread_sleep( $ms, $seconds, $nanos, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadSleep->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'thread_sleep',
            operands => [ $ms, $seconds, $nanos ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_thread_is_alive( $thread, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ThreadIsAlive->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'thread_is_alive',
            operands => [$thread],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Mutex handles are process-owned storage, so create allocates and zeroes a platform-sized block before the native
    # backend initializes it. Acquire/release carry only the handle; the matching pair is emitted by `lock` as well as
    # by the explicit intrinsics.
    method build_mutex_create( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::MutexCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'mutex_create',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_mutex_acquire( $mutex, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::MutexAcquire->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'mutex_acquire',
            operands => [$mutex],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_mutex_release( $mutex, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::MutexRelease->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'mutex_release',
            operands => [$mutex],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Condvar storage is also process-owned. Create allocates and zeroes a platform-sized block before the native
    # backend initializes it; wait carries both its condvar and the exact mutex handle held by the enclosing lock.
    method build_condvar_create( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CondvarCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'condvar_create',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_condvar_wait( $condvar, $mutex, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CondvarWait->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'condvar_wait',
            operands => [ $condvar, $mutex ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_condvar_signal( $condvar, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CondvarSignal->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'condvar_signal',
            operands => [$condvar],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_condvar_broadcast( $condvar, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::CondvarBroadcast->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'condvar_broadcast',
            operands => [$condvar],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # RwLock storage is process-owned like mutex and condvar storage. Create allocates and zeroes a platform-sized
    # block before the native backend initializes it; the four lock/unlock builders carry only the handle.
    method build_rwlock_create( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::RwLockCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'rwlock_create',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_rwlock_read_lock( $rwlock, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::RwLockReadLock->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'rwlock_read_lock',
            operands => [$rwlock],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_rwlock_read_unlock( $rwlock, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::RwLockReadUnlock->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'rwlock_read_unlock',
            operands => [$rwlock],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_rwlock_write_lock( $rwlock, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::RwLockWriteLock->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'rwlock_write_lock',
            operands => [$rwlock],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_rwlock_write_unlock( $rwlock, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::RwLockWriteUnlock->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'rwlock_write_unlock',
            operands => [$rwlock],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Barrier storage is process-owned like the other synchronization handles. Create carries the participant count as
    # a narrow integer operand so the native backend can pass it to the platform initializer; wait carries only the
    # handle and yields no value.
    method build_barrier_create( $count, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::BarrierCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'barrier_create',
            operands => [$count],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_barrier_wait( $barrier, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::BarrierWait->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'barrier_wait',
            operands => [$barrier],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Once objects are process-owned mutex/condvar/state blocks. Enter returns a claim token that the scoped form stores
    # in a hidden local so finish can publish success or reset the object after an early exit.
    method build_once_create( $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::OnceCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'once_create',
            operands => [],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_once_enter( $once, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::OnceEnter->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'once_enter',
            operands => [$once],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_once_finish( $once, $status, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::OnceFinish->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'once_finish',
            operands => [ $once, $status ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Semaphores are process-owned mutex/condvar/count blocks. Create carries a non-negative initial permit count.
    method build_semaphore_create( $count, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::SemaphoreCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'semaphore_create',
            operands => [$count],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_semaphore_wait( $semaphore, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::SemaphoreWait->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'semaphore_wait',
            operands => [$semaphore],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_semaphore_post( $semaphore, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::SemaphorePost->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'semaphore_post',
            operands => [$semaphore],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # The first operand is the process-owned shared state block published by thread_shared_state_init. Native backends
    # derive the process mutex from it; keeping it as an operand keeps the publishing call live through DCE.
    method build_atomic_load_i64( $state, $ptr, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicLoadI64->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'atomic_load_i64',
            operands => [ $state, $ptr ],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_store_i64( $state, $ptr, $value, $order, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicStoreI64->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'atomic_store_i64',
            operands => [ $state, $ptr, $value ],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_exchange_i64( $state, $ptr, $value, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicExchangeI64->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'atomic_exchange_i64',
            operands => [ $state, $ptr, $value ],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_cmpxchg_i64( $state, $ptr, $expected, $desired, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicCmpxchgI64->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'atomic_cmpxchg_i64',
            operands => [ $state, $ptr, $expected, $desired ],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_fetch_add_i64( $state, $ptr, $value, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicFetchAddI64->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'atomic_fetch_add_i64',
            operands => [ $state, $ptr, $value ],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_fence( $state, $order, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicFence->new(
            name     => $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'atomic_fence',
            operands => [$state],
            order    => $order,
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    # Typed `Atomic<T>` counterparts of the six builders above. The element type is the IR result type (or the store
    # value's type), while the cell remains a plain pointer operand and the first operand remains the shared state block.
    method build_atomic_load( $state, $ptr, $value_type, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicLoad->new(
            name         => $name // $self->_next_id(),
            type         => $value_type,
            opcode       => 'atomic_load',
            operands     => [ $state, $ptr ],
            order        => $order,
            element_type => $value_type,
            parent       => $insert_block,
            file         => $current_file,
            line         => $line,
            col          => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_store( $state, $ptr, $value, $value_type, $order, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicStore->new(
            name         => $self->_next_id(),
            type         => Brocken::Lindsay::IR::Type::void(),
            opcode       => 'atomic_store',
            operands     => [ $state, $ptr, $value ],
            order        => $order,
            element_type => $value_type,
            parent       => $insert_block,
            file         => $current_file,
            line         => $line,
            col          => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_exchange( $state, $ptr, $value, $value_type, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicExchange->new(
            name         => $name // $self->_next_id(),
            type         => $value_type,
            opcode       => 'atomic_exchange',
            operands     => [ $state, $ptr, $value ],
            order        => $order,
            element_type => $value_type,
            parent       => $insert_block,
            file         => $current_file,
            line         => $line,
            col          => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_cmpxchg( $state, $ptr, $expected, $desired, $value_type, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicCmpxchg->new(
            name         => $name // $self->_next_id(),
            type         => $value_type,
            opcode       => 'atomic_cmpxchg',
            operands     => [ $state, $ptr, $expected, $desired ],
            order        => $order,
            element_type => $value_type,
            parent       => $insert_block,
            file         => $current_file,
            line         => $line,
            col          => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_atomic_fetch_add( $state, $ptr, $value, $value_type, $order, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::AtomicFetchAdd->new(
            name         => $name // $self->_next_id(),
            type         => $value_type,
            opcode       => 'atomic_fetch_add',
            operands     => [ $state, $ptr, $value ],
            order        => $order,
            element_type => $value_type,
            parent       => $insert_block,
            file         => $current_file,
            line         => $line,
            col          => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_create( $capacity, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'chan_create',
            operands => [$capacity],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_create_shared( $capacity, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanCreate->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::ptr(),
            opcode   => 'chan_create_shared',
            operands => [$capacity],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_send( $chan, $val, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanSend->new(
            name     => undef,
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'chan_send',
            operands => [ $chan, $val ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_recv( $chan, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanRecv->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'chan_recv',
            operands => [$chan],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_close( $chan, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanClose->new(
            name     => undef,
            type     => Brocken::Lindsay::IR::Type::void(),
            opcode   => 'chan_close',
            operands => [$chan],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_try_send( $chan, $val, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanTrySend->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i1(),
            opcode   => 'chan_try_send',
            operands => [ $chan, $val ],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }

    method build_chan_try_recv( $chan, $name = undef, $line = 0, $col = 0 ) {
        my $inst = Brocken::Lindsay::IR::Instruction::ChanTryRecv->new(
            name     => $name // $self->_next_id(),
            type     => Brocken::Lindsay::IR::Type::i64(),
            opcode   => 'chan_try_recv',
            operands => [$chan],
            parent   => $insert_block,
            file     => $current_file,
            line     => $line,
            col      => $col
        );
        return $insert_block->append_inst($inst);
    }
} 1;
