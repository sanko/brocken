package Brocken::Jenny::Channel v0.0.1 {

    # Shared lowering for the channel instructions. Each becomes one call into the runtime's CCB implementation; the
    # native lowerers differ only in which registers their ABI uses for arguments and the return value. Keeping the
    # sequence here means X86_64, ARM64 and RISCV64 cannot drift apart in argument order or callee spelling.
    # `chan_create_shared` uses the same call shape as `chan_create` but selects a runtime helper that marks the CCB
    # as cross-isolate safe.
    #
    # The three operations that allocate in the receiver's heap (create, recv, try_recv) also take the caller's hidden
    # `%__heap_base`. Runtime helpers declare that as an explicit first `ptr $hb` parameter, which is how core.brocken
    # reaches the arena without the `Brocken::heap_base()` intrinsic (that one needs a symbol only the entry prologue has).

    use v5.42;
    no warnings qw[portable];
    use Brocken::Jenny::MIR;

    sub _mov ( $dst, $src, $comment ) {
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'mov',
            operands => [ $dst, $src ],
            comment  => $comment
        );
    }

    sub _with_heap ( $args, $with_heap ) {
        return $args unless $with_heap;
        return [
            Brocken::Jenny::MIR::MachineOperand->new(
                kind => 'virt_reg', value => '%__heap_base', type => Brocken::Lindsay::IR::Type::ptr()
            ),
            @$args
        ];
    }

    sub emit_wasm_call ( $lowerer, $mbb, $fn, $args, $dst, $with_heap = 0 ) {
        if ($with_heap) {
            $mbb->add_instruction(
                $lowerer->_wasm_push_vreg( '%__heap_base', "$fn heap", Brocken::Lindsay::IR::Type::ptr() )
            );
        }
        for my $arg ( @$args ) {
            $mbb->add_instruction( $lowerer->_wasm_push( $arg, "$fn arg" ) );
        }
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_func',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $fn ) ],
                comment  => $fn
            )
        );
        if ( defined $dst ) {
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'local_set',
                    operands => [$dst],
                    comment  => "$fn result"
                )
            );
        }
        return;
    }

    sub emit_call ( $mbb, $platform, $fn, $args, $dst, $with_heap = 0 ) {
        my @call_args = _with_heap( $args, $with_heap )->@*;
        my @regs = $platform->abi->argument_locations( [ ( 'int' ) x scalar @call_args ] )->@*;
        for my $i ( 0 .. $#call_args ) {
            $mbb->add_instruction(
                _mov(
                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $regs[$i] ),
                    $call_args[$i],
                    "$fn arg $i"
                )
            );
        }
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_func',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $fn ) ],
                comment  => $fn
            )
        );
        if ( defined $dst ) {
            $mbb->add_instruction(
                _mov(
                    $dst,
                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $platform->abi->return_register ),
                    "$fn result"
                )
            );
        }
        return;
    }
}
#
1;
