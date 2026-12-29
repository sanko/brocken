use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
use Scalar::Util qw[weaken];

# A defining instruction is owned by the block that holds it. When another instruction names it as an SSA operand, that
# edge is a use, not ownership: keeping it strong would make ordinary loops (a phi whose incoming value is the add that
# consumes the phi) into a reference cycle that Perl's refcounting cannot collect. Literal values such as constants and
# rodata references have no defining instruction, so the using instruction remains their owner and those stay strong.
sub Brocken::Lindsay::IR::_weaken_ir_use {
    my ( $values, $i ) = @_;
    my $value = $values->[$i];
    weaken( $values->[$i] ) if ref $value && $value->isa('Brocken::Lindsay::IR::Instruction');
    return;
}

# A call to a module-owned function is a use: the module already owns the function, and a strong edge would let mutually
# recursive functions keep each other alive. Synthetic extern declarations are not in any module, though, so the call
# that names one is its only owner and that edge must stay strong.
sub Brocken::Lindsay::IR::_weaken_function_use {
    my ($slot) = @_;
    my $function = $$slot;
    return unless ref $function && $function->isa('Brocken::Lindsay::IR::Function');
    weaken($$slot) if $function->module_owned;
    return;
}

# Types
class Brocken::Lindsay::IR::Type v0.0.1 {
    field $kind           : reader : param;            # 'int', 'float', 'ptr', 'void', 'dynamic', 'struct'
    field $bits           : reader : param = 0;        # 8, 16, 32, 64, ... (struct: total bits)
    field $signed         : reader : param = 1;        # 1=signed, 0=unsigned (only for 'int' kind)
    field $struct_name    : reader : param = undef;    # struct type name
    field $field_types    : reader : param = [];       # struct: [Type, ...]
    field $field_names    : reader : param = [];       # struct: [name, ...]
    field $_field_offsets : reader : param = [];       # computed byte offsets

    # Singletons for common types to save memory and allow `==` comparison
    sub i1   { state $t //= __PACKAGE__->new( kind => 'int', bits => 1,   signed => 1 ); $t }
    sub i8   { state $t //= __PACKAGE__->new( kind => 'int', bits => 8,   signed => 1 ); $t }
    sub i16  { state $t //= __PACKAGE__->new( kind => 'int', bits => 16,  signed => 1 ); $t }
    sub i32  { state $t //= __PACKAGE__->new( kind => 'int', bits => 32,  signed => 1 ); $t }
    sub i64  { state $t //= __PACKAGE__->new( kind => 'int', bits => 64,  signed => 1 ); $t }
    sub i128 { state $t //= __PACKAGE__->new( kind => 'int', bits => 128, signed => 1 ); $t }
    sub u8   { state $t //= __PACKAGE__->new( kind => 'int', bits => 8,   signed => 0 ); $t }
    sub u16  { state $t //= __PACKAGE__->new( kind => 'int', bits => 16,  signed => 0 ); $t }
    sub u32  { state $t //= __PACKAGE__->new( kind => 'int', bits => 32,  signed => 0 ); $t }
    sub u64  { state $t //= __PACKAGE__->new( kind => 'int', bits => 64,  signed => 0 ); $t }
    sub u128 { state $t //= __PACKAGE__->new( kind => 'int', bits => 128, signed => 0 ); $t }

    # The signed integer type of a given width. Needed wherever a value has to be sign-extended to a width and then
    # reinterpreted at that width, because
    # that cannot be written as a Sext with an unsigned destination: the backends size an extension from its source
    # operand and sign-extend all the way out to 32 or 64 bits, with no way to stop at the destination width.
    # Sign-extend to the signed type here, then zero-extend to the unsigned one.
    sub signed_for($bits) {
        return i8()   if $bits == 8;
        return i16()  if $bits == 16;
        return i32()  if $bits == 32;
        return i64()  if $bits == 64;
        return i128() if $bits == 128;
        return __PACKAGE__->new( kind => 'int', bits => $bits, signed => 1 );
    }
    sub f32              { state $t //= __PACKAGE__->new( kind => 'float', bits => 32 ); $t }
    sub f64              { state $t //= __PACKAGE__->new( kind => 'float', bits => 64 ); $t }
    sub ptr              { state $t //= __PACKAGE__->new( kind => 'ptr', bits => 64 ); $t }
    sub void             { state $t //= __PACKAGE__->new( kind => 'void' ); $t }
    sub dynamic          { state $t //= __PACKAGE__->new( kind => 'dynamic', bits => 128 ); $t }
    method is_signed()   { $kind eq 'int' ? $signed  : 1 }
    method is_unsigned() { $kind eq 'int' ? !$signed : 0 }

    method struct_size() {
        return 0 unless $kind eq 'struct';
        return $bits / 8;
    }

    method byte_size() {
        return 0                  if $kind eq 'void';
        return 8                  if $kind eq 'ptr' || $kind eq 'dynamic';
        return $bits / 8          if $kind eq 'int' || $kind eq 'float';
        return $self->struct_size if $kind eq 'struct';
        return 8;
    }

    method field_offset($idx) {
        return $_field_offsets->[$idx] // 0;
    }

    method as_string() {
        return "%$struct_name"               if $kind eq 'struct';
        return $signed ? "i$bits" : "u$bits" if $kind eq 'int';
        return "f$bits"                      if $kind eq 'float';
        return $kind;
    }
};

class Brocken::Lindsay::IR::Value v0.0.1{
    field $type : reader : param;
    field $name : reader : param = undef;

    # Every value needs a way to print itself in IR dumps
    method as_string() { $name // '%<anon>' }
};

class Brocken::Lindsay::IR::Constant v0.0.1: isa(Brocken::Lindsay::IR::Value) {
    field $value : reader : param;
    method as_string() {$value}
};

class Brocken::Lindsay::IR::RodataRef v0.0.1: isa(Brocken::Lindsay::IR::Value) {
    field $label : reader : param;
    field $bytes : reader : param;
    method as_string() {$label}
};

# A captured variable's storage. Instead of a stack alloca, a variable some nested closure closes over lives in a
# heap cell whose payload sits at offset 0, so the closure keeps it alive after the declaring scope has returned.
# `name` is the SSA value that holds the cell pointer, so `_lower_opnd` resolves it to that register exactly like an
# alloca, and `allocated_type` is the payload type the cell holds, so `build_load`/`build_store` read and write the
# payload with no extra indirection.
class Brocken::Lindsay::IR::CellRef v0.0.1 : isa(Brocken::Lindsay::IR::Value) {
    field $allocated_type : reader : param = undef;
};

class Brocken::Lindsay::IR::Instruction v0.0.1: isa(Brocken::Lindsay::IR::Value) {
    field $opcode   : reader : param;
    field $operands : reader : param = [];
    field $parent   : reader : param = undef;    # The Basic Block
    field $file     : reader : param = '';
    field $line     : reader : param = 0;
    field $col      : reader : param = 0;

    # `parent` points back at the block that owns this instruction, so it is weak. SSA operands are uses of other
    # instructions rather than ownership of them, so instruction-valued operands are weak too; literal operands stay
    # strong because this instruction is their only owner. Both rules keep the graph acyclic by construction.
    ADJUST {
        weaken($parent) if defined $parent;
        Brocken::Lindsay::IR::_weaken_ir_use( $operands, $_ ) for 0 .. $#$operands;
    }
    method _set_parent($p) { $parent = $p; weaken($parent) if defined $parent; return; }

    method render() {
        my $res = $self->type->kind eq 'void' ? '' : ( $self->name // '%<anon>' ) . ' = ';

        # Binary operations in LLVM usually take the form: <op> <type> <op1>, <op2>
        if ( scalar $operands->@* == 2 && $operands->[0]->type->as_string eq $operands->[1]->type->as_string ) {
            return sprintf "  %s%s %s %s, %s", $res, $opcode, $operands->[0]->type->as_string, $operands->[0]->as_string, $operands->[1]->as_string;
        }
        my $ops = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $operands->@*;
        return "  $res$opcode $ops";
    }
};

class Brocken::Lindsay::IR::Instruction::ICmp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $predicate : reader : param;    # 'eq', 'ne', 'sgt' (signed greater than), 'slt', etc.

    method render() {
        my ( $lhs, $rhs ) = $self->operands->@*;
        return sprintf '  %s = icmp %s %s %s, %s', ( $self->name // '%<anon>' ), $predicate, $lhs->type->as_string, $lhs->as_string, $rhs->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Br v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $dest_block : reader : param;

    ADJUST { weaken($dest_block) if defined $dest_block }

    method render() {
        return '  br label %' . $dest_block->name;
    }
};

class Brocken::Lindsay::IR::Instruction::CondBr v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $true_block  : reader : param;
    field $false_block : reader : param;

    ADJUST {
        weaken($true_block)  if defined $true_block;
        weaken($false_block) if defined $false_block;
    }

    method render() {
        my $cond = $self->operands->[0];
        return sprintf '  br %s %s, label %%%s, label %%%s', $cond->type->as_string, $cond->as_string, $true_block->name, $false_block->name;
    }
};

class Brocken::Lindsay::IR::Instruction::Ret v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        return '  ret void' if $self->type->kind eq 'void';
        my $val = $self->operands->[0];
        return '  ret ' . $val->type->as_string . ' ' . $val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Call v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $callee : reader : param;    # Brocken::Lindsay::IR::Function

    # A module-owned callee is only used here; a strong edge would let mutually recursive functions keep each other
    # alive. An extern declaration has no module, so this call remains its owner.
    ADJUST { Brocken::Lindsay::IR::_weaken_function_use(\$callee) }

    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        my $res  = $self->type->kind eq 'void' ? '' : ( $self->name // '%<anon>' ) . ' = ';
        return sprintf '  %scall %s @%s(%s)', $res, $self->type->as_string, $callee->name, $args;
    }
};

# An indirect call through a runtime function pointer -- the code pointer a closure value carries. `callee` is the IR
# value holding the function address; `operands` are the arguments. There is no `Function` object, so the caller owns
# arity and parameter typing (the closure pre-pass records them).
class Brocken::Lindsay::IR::Instruction::CallIndirect v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $callee : reader : param;    # Brocken::Lindsay::IR::Value holding the function address

    # An instruction-valued address is defined by some other block, which owns it; literal addresses stay strong.
    ADJUST {
        weaken($callee) if defined $callee && ref $callee && $callee->isa('Brocken::Lindsay::IR::Instruction');
    }

    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        my $res  = $self->type->kind eq 'void' ? '' : ( $self->name // '%<anon>' ) . ' = ';
        return sprintf '  %scall_indirect %s %s(%s)', $res, $self->type->as_string, $callee->as_string, $args;
    }
};

class Brocken::Lindsay::IR::Instruction::Syscall v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        my $res  = $self->name // '%<anon>';
        return sprintf '  %s = syscall(%s)', $res, $args;
    }
};

class Brocken::Lindsay::IR::Instruction::Box v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = box %s %s to dynamic', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Unbox v0.0.1 : isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = unbox %s %s to %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string, $self->type->as_string;
    }
};

# Join two 64-bit halves into one 128-bit SSA value. A target's wide values are always represented as a `%name_lo` /
# `%name_hi` pair, so each lowerer only has to get the two incoming words into those registers; this is not a numeric
# operation and must not go through the ordinary widen/extend paths, which only know how to grow one scalar at a time.
class Brocken::Lindsay::IR::Instruction::BuildI128 v0.0.1 : isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $lo, $hi ) = $self->operands->@*;
        return sprintf '  %s = build_i128 %s %s, %s %s', ( $self->name // '%<anon>' ), $lo->type->as_string, $lo->as_string,
            $hi->type->as_string, $hi->as_string;
    }
};

# The mirror of BuildI128: expose one word of a wide SSA value as an ordinary i64 so it can be passed to a scalar runtime
# helper. Word 0 is the low half, word 1 the high half. Like BuildI128 this is register plumbing, not arithmetic.
class Brocken::Lindsay::IR::Instruction::I128Word v0.0.1 : isa(Brocken::Lindsay::IR::Instruction) {
    field $word : reader : param;

    method render() {
        my ($wide) = $self->operands->@*;
        return sprintf '  %s = i128_word %d, %s', ( $self->name // '%<anon>' ), $word, $wide->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Zext v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $target_type : reader : param;

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = zext %s %s to %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string, $target_type->as_string;
    }
}

class Brocken::Lindsay::IR::Instruction::Sext v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $target_type : reader : param;

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = sext %s %s to %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string, $target_type->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::SIToFP v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $target_type : reader : param;

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = sitofp %s %s to %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string, $target_type->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::FPToSI v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $target_type : reader : param;

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = fptosi %s %s to %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string, $target_type->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Incref v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val  = $self->operands->[0];
        my $heap = $self->operands->[1];
        my $s    = sprintf '  incref %s %s', $val->type->as_string, $val->as_string;
        $s .= sprintf ' [heap_base=%s]', $heap->as_string if $heap;
        return $s;
    }
};

class Brocken::Lindsay::IR::Instruction::Decref v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val  = $self->operands->[0];
        my $heap = $self->operands->[1];
        my $s    = sprintf '  decref %s %s', $val->type->as_string, $val->as_string;
        $s .= sprintf ' [heap_base=%s]', $heap->as_string if $heap;
        return $s;
    }
};

class Brocken::Lindsay::IR::Instruction::FiberCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $callee : reader : param;    # Brocken::Lindsay::IR::Function

    ADJUST { Brocken::Lindsay::IR::_weaken_function_use(\$callee) }

    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        return sprintf '  %s = fiber_create @%s(%s)', ( $self->name // '%<anon>' ), $callee->name, $args;
    }
};

class Brocken::Lindsay::IR::Instruction::IsolateCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $callee : reader : param;    # Brocken::Lindsay::IR::Function

    ADJUST { Brocken::Lindsay::IR::_weaken_function_use(\$callee) }

    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        return sprintf '  %s = isolate_create @%s(%s)', ( $self->name // '%<anon>' ), $callee->name, $args;
    }
};

class Brocken::Lindsay::IR::Instruction::IsolateJoin v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $isolate = $self->operands->[0];
        return sprintf '  isolate_join %s %s', $isolate->type->as_string, $isolate->as_string;
    }
};

# Shared-memory threads reuse the isolate backend shape, so these subclass the isolate operations. Existing `isa`
# checks keep emitting the native thread trampoline while the render spellings stay distinct in IR snapshots and tests.
class Brocken::Lindsay::IR::Instruction::ThreadCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::IsolateCreate) {
    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        return sprintf '  %s = thread_create @%s(%s)', ( $self->name // '%<anon>' ), $self->callee->name, $args;
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadJoin v0.0.1: isa(Brocken::Lindsay::IR::Instruction::IsolateJoin) {
    method render() {
        my $thread = $self->operands->[0];
        return sprintf '  %s = thread_join %s %s', ( $self->name // '%<anon>' ), $thread->type->as_string, $thread->as_string;
    }
};

# The checked form of join writes the worker's raw result word and optional exception box into caller-provided slots
# instead of returning the raw thread status word. It stays a ThreadJoin subclass so native backends keep the shared
# record path while Wasm rejects it with the same shared-memory diagnostic.
class Brocken::Lindsay::IR::Instruction::ThreadJoinResult v0.0.1: isa(Brocken::Lindsay::IR::Instruction::ThreadJoin) {
    method render() {
        my ( $thread, $value_slot, $exception_slot ) = $self->operands->@*;
        return sprintf '  thread_join_result %s %s, %s, %s', $thread->type->as_string, $thread->as_string,
            $value_slot->as_string, $exception_slot->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadDetach v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        my $thread = $self->operands->[0];
        return sprintf '  thread_detach %s %s', $thread->type->as_string, $thread->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadId v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        return sprintf '  %s = thread_id', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadYield v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        return '  thread_yield';
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadSleep v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        my $args = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
        return sprintf '  thread_sleep %s', $args;
    }
};

class Brocken::Lindsay::IR::Instruction::ThreadIsAlive v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method render() {
        my $thread = $self->operands->[0];
        return sprintf '  %s = thread_is_alive %s %s', ( $self->name // '%<anon>' ), $thread->type->as_string, $thread->as_string;
    }
};

# Process-owned mutex handles. A distinct instruction family keeps hand-built IR rejectable on Wasm in the same place
# as the other shared-memory operations, while native backends lower all three to the platform sync primitives.
class Brocken::Lindsay::IR::Instruction::MutexOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::MutexCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::MutexOp) {
    method render() {
        return sprintf '  %s = mutex_create', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::MutexAcquire v0.0.1: isa(Brocken::Lindsay::IR::Instruction::MutexOp) {
    method render() {
        return sprintf '  mutex_acquire %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::MutexRelease v0.0.1: isa(Brocken::Lindsay::IR::Instruction::MutexOp) {
    method render() {
        return sprintf '  mutex_release %s', $self->_render_operands;
    }
};

# Process-owned condition variables. The distinct instruction family lets Wasm reject the whole condvar domain before
# opcode dispatch, while native backends lower create/wait/signal/broadcast to the platform's condition-variable calls.
# Wait carries both the condvar and the exact mutex handle held by the enclosing `lock`.
class Brocken::Lindsay::IR::Instruction::CondvarOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::CondvarCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::CondvarOp) {
    method render() {
        return sprintf '  %s = condvar_create', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::CondvarWait v0.0.1: isa(Brocken::Lindsay::IR::Instruction::CondvarOp) {
    method render() {
        return sprintf '  condvar_wait %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::CondvarSignal v0.0.1: isa(Brocken::Lindsay::IR::Instruction::CondvarOp) {
    method render() {
        return sprintf '  condvar_signal %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::CondvarBroadcast v0.0.1: isa(Brocken::Lindsay::IR::Instruction::CondvarOp) {
    method render() {
        return sprintf '  condvar_broadcast %s', $self->_render_operands;
    }
};

# Process-owned reader-writer locks. A separate instruction family keeps Wasm rejection total and lets native backends
# choose the shared or exclusive primitive from the opcode without carrying source types into code generation.
class Brocken::Lindsay::IR::Instruction::RwLockOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::RwLockCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::RwLockOp) {
    method render() {
        return sprintf '  %s = rwlock_create', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::RwLockReadLock v0.0.1: isa(Brocken::Lindsay::IR::Instruction::RwLockOp) {
    method render() {
        return sprintf '  rwlock_read_lock %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::RwLockReadUnlock v0.0.1: isa(Brocken::Lindsay::IR::Instruction::RwLockOp) {
    method render() {
        return sprintf '  rwlock_read_unlock %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::RwLockWriteLock v0.0.1: isa(Brocken::Lindsay::IR::Instruction::RwLockOp) {
    method render() {
        return sprintf '  rwlock_write_lock %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::RwLockWriteUnlock v0.0.1: isa(Brocken::Lindsay::IR::Instruction::RwLockOp) {
    method render() {
        return sprintf '  rwlock_write_unlock %s', $self->_render_operands;
    }
};

# Process-owned barriers. A separate instruction family keeps Wasm rejection total and lets native backends choose
# the platform primitive from the opcode while carrying the participant count on create.
class Brocken::Lindsay::IR::Instruction::BarrierOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::BarrierCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::BarrierOp) {
    method render() {
        return sprintf '  %s = barrier_create %s', ( $self->name // '%<anon>' ), $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::BarrierWait v0.0.1: isa(Brocken::Lindsay::IR::Instruction::BarrierOp) {
    method render() {
        return sprintf '  barrier_wait %s', $self->_render_operands;
    }
};

# Typed once objects. A distinct instruction family keeps Wasm rejection total and lets native backends lower the
# claim/publish protocol to mutex/condvar calls without importing a platform-specific once primitive.
class Brocken::Lindsay::IR::Instruction::OnceOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::OnceCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::OnceOp) {
    method render() {
        return sprintf '  %s = once_create', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::OnceEnter v0.0.1: isa(Brocken::Lindsay::IR::Instruction::OnceOp) {
    method render() {
        return sprintf '  %s = once_enter %s', ( $self->name // '%<anon>' ), $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::OnceFinish v0.0.1: isa(Brocken::Lindsay::IR::Instruction::OnceOp) {
    method render() {
        return sprintf '  once_finish %s', $self->_render_operands;
    }
};

# Typed semaphores. Create carries the initial permit count; wait and post carry only the process-owned handle.
class Brocken::Lindsay::IR::Instruction::SemaphoreOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }
};

class Brocken::Lindsay::IR::Instruction::SemaphoreCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction::SemaphoreOp) {
    method render() {
        return sprintf '  %s = semaphore_create %s', ( $self->name // '%<anon>' ), $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::SemaphoreWait v0.0.1: isa(Brocken::Lindsay::IR::Instruction::SemaphoreOp) {
    method render() {
        return sprintf '  semaphore_wait %s', $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::SemaphorePost v0.0.1: isa(Brocken::Lindsay::IR::Instruction::SemaphoreOp) {
    method render() {
        return sprintf '  semaphore_post %s', $self->_render_operands;
    }
};

# Shared-memory atomic scalar operations. The order is part of the IR value rather than encoded in the opcode so a
# backend can lower relaxed/acquire/release/acq_rel/seq_cst independently while snapshots stay readable.
class Brocken::Lindsay::IR::Instruction::AtomicOp v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $order : reader : param;
    field $element_type : reader : param = undef;

    method _render_operands() {
        return join ', ', map { $_->type->as_string . ' ' . $_->as_string } $self->operands->@*;
    }

    # Store/fence instructions are `void`, so their element type comes from the value operand (or i64 for a fence).
    # This is also what the native emitter uses to pick load/store width and signedness.
    method value_type() {
        return $self->element_type if defined $self->element_type;
        my $type = $self->type;
        return $type if $type && $type->kind ne 'void';
        my $value = $self->operands->[2];
        return $value->type if $value && $value->type;
        return Brocken::Lindsay::IR::Type::i64();
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicLoadI64 v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_load_i64 %s, %s',
            ( $self->name // '%<anon>' ), $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicStoreI64 v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  atomic_store_i64 %s, %s', $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicExchangeI64 v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_exchange_i64 %s, %s',
            ( $self->name // '%<anon>' ), $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicCmpxchgI64 v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_cmpxchg_i64 %s, %s',
            ( $self->name // '%<anon>' ), $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicFetchAddI64 v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_fetch_add_i64 %s, %s',
            ( $self->name // '%<anon>' ), $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicFence v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  atomic_fence %s', $self->order;
    }
};

# Typed `Atomic<T>` counterparts. They share the lock-serialized native emitter with the six legacy i64 classes; the
# element type is carried on the instruction result (or store value) so each backend can choose the right memory width.
class Brocken::Lindsay::IR::Instruction::AtomicLoad v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_load.%s %s, %s',
            ( $self->name // '%<anon>' ), $self->value_type->as_string, $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicStore v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  atomic_store.%s %s, %s',
            $self->value_type->as_string, $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicExchange v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_exchange.%s %s, %s',
            ( $self->name // '%<anon>' ), $self->value_type->as_string, $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicCmpxchg v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_cmpxchg.%s %s, %s',
            ( $self->name // '%<anon>' ), $self->value_type->as_string, $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::AtomicFetchAdd v0.0.1: isa(Brocken::Lindsay::IR::Instruction::AtomicOp) {
    method render() {
        return sprintf '  %s = atomic_fetch_add.%s %s, %s',
            ( $self->name // '%<anon>' ), $self->value_type->as_string, $self->order, $self->_render_operands;
    }
};

class Brocken::Lindsay::IR::Instruction::FiberTransfer v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $fiber, $val ) = $self->operands->@*;
        return sprintf '  %s = fiber_transfer %s %s, %s %s', ( $self->name // '%<anon>' ), $fiber->type->as_string, $fiber->as_string,
            $val->type->as_string, $val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::FiberYield v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = fiber_yield %s %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string;
    }
};

# Return from a fiber body. The operand is the boxed result handed to the parent; after the switch the instruction
# yields the next value the parent transfers in, which lets a generated wrapper loop on `fiber_yield undef`.
class Brocken::Lindsay::IR::Instruction::FiberReturn v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $val = $self->operands->[0];
        return sprintf '  %s = fiber_return %s %s', ( $self->name // '%<anon>' ), $val->type->as_string, $val->as_string;
    }
};

# Read the completion bit of a fiber. Used by the generated implementation of Brocken::fiber_await.
class Brocken::Lindsay::IR::Instruction::FiberDone v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $fiber = $self->operands->[0];
        return sprintf '  %s = fiber_done %s %s', ( $self->name // '%<anon>' ), $fiber->type->as_string, $fiber->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::FiberId v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        return sprintf '  %s = fiber_id', ( $self->name // '%<anon>' );
    }
};

class Brocken::Lindsay::IR::Instruction::FiberPin v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $fiber, $tid ) = $self->operands->@*;
        return sprintf '  fiber_pin %s %s, %s %s', $fiber->type->as_string, $fiber->as_string, $tid->type->as_string, $tid->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ChanCreate v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $capacity = $self->operands->[0];
        return sprintf '  %s = %s %s %s', ( $self->name // '%<anon>' ), ( $self->opcode // 'chan_create' ),
            $capacity->type->as_string, $capacity->as_string;
    }
}
;
class Brocken::Lindsay::IR::Instruction::ChanSend v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $chan, $val ) = $self->operands->@*;
        return sprintf '  chan_send %s %s, %s %s', $chan->type->as_string, $chan->as_string, $val->type->as_string, $val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ChanRecv v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $chan = $self->operands->[0];
        return sprintf '  %s = chan_recv %s %s', ( $self->name // '%<anon>' ), $chan->type->as_string, $chan->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ChanClose v0.0.1 : isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $chan = $self->operands->[0];
        return sprintf '  chan_close %s %s', $chan->type->as_string, $chan->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ChanTrySend v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $chan, $val ) = $self->operands->@*;
        return sprintf '  %s = chan_try_send %s %s, %s %s', ( $self->name // '%<anon>' ), $chan->type->as_string, $chan->as_string,
            $val->type->as_string, $val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::ChanTryRecv v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $chan = $self->operands->[0];
        return sprintf '  %s = chan_try_recv %s %s', ( $self->name // '%<anon>' ), $chan->type->as_string, $chan->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::FrameAddr v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        return sprintf '  %s = frame_addr %s', ( $self->name // '%<anon>' ), $self->type->as_string;
    }
};
class Brocken::Lindsay::IR::Instruction::FuncAddr v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $target : reader : param;    # function symbol name

    method render() {
        return sprintf '  %s = func_addr @%s', ( $self->name // '%<anon>' ), $target;
    }
};
class Brocken::Lindsay::IR::Instruction::Phi v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $incoming : reader : param = [];    # Array of [Value, Block]

    ADJUST {
        if ($incoming) {
            for my $i ( 0 .. $#{$incoming} ) {
                Brocken::Lindsay::IR::_weaken_ir_use( $incoming->[$i], 0 );
                weaken($incoming->[$i][1]) if defined $incoming->[$i][1];
            }
        }
    }

    method render() {
        my $incoming_str = join ', ', map { sprintf '[ %s, %%%s ]', $_->[0]->as_string, $_->[1]->name } $incoming->@*;
        return sprintf '  %s = phi %s %s', ( $self->name // '%<anon>' ), $self->type->as_string, $incoming_str;
    }

    method add_incoming( $val, $block ) {
        my $pair = [ $val, $block ];
        Brocken::Lindsay::IR::_weaken_ir_use( $pair, 0 );
        weaken($pair->[1]) if defined $pair->[1];
        push $incoming->@*, $pair;
    }
};

class Brocken::Lindsay::IR::Instruction::Select v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $cond, $true_val, $false_val ) = $self->operands->@*;
        return sprintf '  %s = select %s %s, %s %s, %s %s', ( $self->name // '%<anon>' ), $cond->type->as_string, $cond->as_string,
            $true_val->type->as_string, $true_val->as_string, $false_val->type->as_string, $false_val->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::GetElementPtr v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $base_type : reader : param;
    field $struct_field_idx : reader : param = undef;

    method render() {
        my ( $ptr, @indices ) = $self->operands->@*;
        my $idx_str;
        if ( defined $struct_field_idx && $base_type->kind eq 'struct' ) {
            $idx_str = 'i64 0, i32 ' . $struct_field_idx;
        }
        else {
            $idx_str = join ', ', map { $_->type->as_string . ' ' . $_->as_string } @indices;
        }
        return sprintf '  %s = getelementptr %s, %s %s, %s', ( $self->name // '%<anon>' ), $base_type->as_string, $ptr->type->as_string,
            $ptr->as_string, $idx_str;
    }
};

class Brocken::Lindsay::IR::Instruction::Alloca v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {
    field $allocated_type  : reader : param;
    field $count           : reader : param = undef;
    field $debug_name      : reader : param = undef;
    field $debug_type_name : reader : param = undef;

    method render() {
        my $str = sprintf '  %s = alloca %s', ( $self->name // '%<anon>' ), $allocated_type->as_string;
        $str .= ', i64 ' . $count->as_string if $count;
        if ($debug_name) {
            $str .= ', !dbg name="' . $debug_name . '"' . ( defined $debug_type_name ? ' type="' . $debug_type_name . '"' : '' );
        }
        return $str;
    }
};


class Brocken::Lindsay::IR::Instruction::Load v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my $ptr = $self->operands->[0];
        return sprintf '  %s = load %s, %s %s', ( $self->name // '%<anon>' ), $self->type->as_string, $ptr->type->as_string, $ptr->as_string;
    }
};

class Brocken::Lindsay::IR::Instruction::Store v0.0.1: isa(Brocken::Lindsay::IR::Instruction) {

    method render() {
        my ( $val, $ptr ) = $self->operands->@*;
        return sprintf '  store %s %s, %s %s', $val->type->as_string, $val->as_string, $ptr->type->as_string, $ptr->as_string;
    }
};

class Brocken::Lindsay::IR::Block v0.0.1 {
    field $name         : reader : param;
    field $parent       : reader : param = undef;    # The function
    field $instructions : reader = [];

    # `parent` points back at the function that owns this block, but the function already keeps the block alive
    # through its block list. Weaken it for the same reason as an instruction's parent: a strong back-reference would
    # leak the whole IR graph when the module is dropped.
    ADJUST { weaken($parent) if defined $parent }
    method _set_parent($p) { $parent = $p; weaken($parent) if defined $parent; return; }

    method append_inst($inst) {
        push $instructions->@*, $inst;
        return $inst;
    }

    method insert_before( $target, $new_inst ) {
        my $idx = 0;
        for my $inst ( $instructions->@* ) {
            last if $inst == $target;
            $idx++;
        }
        splice $instructions->@*, $idx, 0, $new_inst;
        return $new_inst;
    }

    method remove_inst($inst) {
        $instructions->@* = grep { $_ != $inst } $instructions->@*;
    }

    method replace_inst( $old, $new ) {
        for my $i ( 0 .. $#{$instructions} ) {
            if ( $instructions->[$i] == $old ) {
                $instructions->[$i] = $new;
                return $new;
            }
        }
        return undef;
    }

    method terminator() {
        return undef unless $instructions->@*;
        my $last = $instructions->[-1];
        return $last
            if $last->isa('Brocken::Lindsay::IR::Instruction::Ret') ||
            $last->isa('Brocken::Lindsay::IR::Instruction::Br') ||
            $last->isa('Brocken::Lindsay::IR::Instruction::CondBr');
        return undef;
    }

    method as_string() {
        my $out = "$name:\n";
        $out .= $_->render . "\n" for $instructions->@*;
        return $out;
    }
};

class Brocken::Lindsay::IR::Function v0.0.1{
    field $name        : reader : param;
    field $return_type : reader : param;
    field $params      : reader : param = [];    # Array of Brocken::Lindsay::IR::Value

    # A variadic CRT entry such as `sprintf`. The System V AMD64 ABI requires the caller to load `al` with the number
    # of vector registers it used before a call to a variadic function; a callee that reads its register save area
    # (glibc's printf) otherwise sees no floating-point arguments at all. Only the declared, fixed parameters are in
    # `params`, so the flag is what tells the x86-64 lowering to set `al`.
    field $variadic : reader : param = 0;
    field $blocks   : reader = [];

    # Static unwinding facts attached by Katsuro and consumed by the native codegen/linker. Each region records the
    # IR block names that make up a protected body plus its landing block and the lexical actions it reaches. Keeping
    # the names rather than byte offsets here lets codegen resolve labels after register allocation and encoding.
    field $unwind_regions : reader : param = [];

    # Set by Katsuro when the source program uses a table-driven native dispatcher. The stack-guard cold path needs this
    # to tell a compiler-generated program (which has the runtime's raise helper) from a hand-built IR function that must
    # stay runtime-free and keep the SJLJ longjmp path.
    field $native_eh : reader : param = 0;

    # An Affix-style foreign binding. `is_foreign` makes a call site enforce CAP_FFI and unbox pointer arguments;
    # `foreign_library` travels through Jenny into the linker so a symbol can be routed to the right shared library.
    field $is_foreign      : reader : param = 0;
    field $foreign_library : reader : param = undef;

    # Set by Module::add_function. Call instructions use this to tell an owned function (weak use edge) from a synthetic
    # extern declaration that nothing else owns (strong edge).
    field $module_owned : reader = 0;
    method mark_module_owned() { $module_owned = 1 }

    method set_return_type($t) { $return_type = $t }
    method set_blocks($b)      { $blocks      = $b }
    method set_unwind_regions($r) { $unwind_regions = $r }
    method set_native_eh($v)      { $native_eh = $v ? 1 : 0 }
    method add_unwind_region($r)  { push $unwind_regions->@*, $r }
    method add_block($block) {
        $block->_set_parent($self);
        push $blocks->@*, $block;
        return $block;
    }

    method append_block($name) {
        my $bb = Brocken::Lindsay::IR::Block->new( name => $name, parent => $self );
        push $blocks->@*, $bb;
        return $bb;
    }

    method prepend_block($name) {
        my $bb = Brocken::Lindsay::IR::Block->new( name => $name, parent => $self );
        unshift $blocks->@*, $bb;
        return $bb;
    }

    method as_string() {
        if ( scalar( $blocks->@* ) == 0 ) {
            my $p_str = join ', ', map { $_->type->as_string } $params->@*;
            return sprintf qq[declare %s @%s(%s)\n], $return_type->as_string, $name, $p_str;
        }
        my $p_str = join ', ', map { $_->type->as_string . ' ' . $_->as_string } $params->@*;
        my $out   = sprintf qq[define %s @%s(%s) {\n], $return_type->as_string, $name, $p_str;
        $out .= $_->as_string for $blocks->@*;
        $out .= qq[}\n];
        return $out;
    }
};

class Brocken::Lindsay::IR::Module v0.0.1 {
    field $name : reader : param = 'main';
    field $functions : reader = [];

    # A leading prefix of functions can be shared with other modules (the lowered core is one per process). Passes such
    # as Perceus use this boundary to leave snapshot runtime IR untouched. It is no longer a teardown contract: the
    # graph is acyclic, so ordinary refcounting decides the lifetime of every function.
    field $_retained = 0;
    method retained()        { return $_retained }
    method retain_first($n)  { $_retained = $n }

    # Middle-end ownership facts inferred by Katsuro's Perceus pass. They are metadata only: the pass has already
    # rewritten the RC instructions by the time this is set, so later stages just see fewer incref/decref calls.
    field $_perceus_annotations = {};
    method perceus_annotations()          { return $_perceus_annotations }
    method set_perceus_annotations($v)    { $_perceus_annotations = $v; return }

    field $_class_info = {};
    method class_info         { return $_class_info }
    method set_class_info($v) { $_class_info = $v }
    field $_rodata = {};
    method rodata         { return $_rodata }
    method set_rodata($v) { $_rodata = $v }
    field $_package_versions = {};
    method package_versions         { return $_package_versions }
    method set_package_versions($v) { $_package_versions = $v }

    method add_function($func) {
        $func->mark_module_owned;
        push $functions->@*, $func;
        return $func;
    }
    method _set_functions($fns) { $functions = $fns; return; }

    # The graph is acyclic by construction: modules own functions, functions own blocks, and blocks own instructions,
    # while every edge back into that tree (parents, branch targets, SSA uses, call targets and phi incoming blocks) is
    # weak. Calls to unowned extern declarations stay strong because those declarations are not in the ownership tree.
    # Perl therefore reclaims a finished module through ordinary refcounting; callers do not need to tear it down.

    method as_string() {
        my $out = "; ModuleID = '$name'\n\n";
        $out .= $_->as_string . "\n" for $functions->@*;
        return $out;
    }
};
#
1;
