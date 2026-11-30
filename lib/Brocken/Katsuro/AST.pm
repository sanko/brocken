use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::AST::Node v0.0.1 {
    field $file    : param : reader = '';
    field $line    : param : reader = 0;
    field $col     : param : reader = 0;
    field $package : param : reader = undef;    # namespace a `package NAME` declaration put this node in
    field $why     : param : reader = undef;    # attached Pod6 declarator block (`.WHY`), when opted in
    method set_package($name) { $package = $name; }
    method set_why($block)    { $why     = $block }
    method wherefore()        {$why}            # Pod6's `.WHEREFORE` spelling for the same declarator doc
};
class Brocken::Katsuro::AST::Program v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $statements       : param : reader = [];       # Array of Statement Nodes
    field $pod              : param : reader = undef;    # Brocken::Katsuro::Pod::Document, when Pod6 is enabled
    field $uses_match_state : param : reader = 0;        # any capture regex or match variable needs the hidden match-record slot
    field $features         : param : reader = {};       # enabled `use feature '...'` names, mirrored into the lowerer
    method pod_for($symbol) { $pod ? $pod->for_symbol($symbol) : undef }
    method pod_data($name)  { $pod ? $pod->data($name)         : undef }
};

# Statements
class Brocken::Katsuro::AST::Stmt::VarDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $sigil      : param : reader;                  # '$', '@', '%'
    field $name       : param : reader;                  # e.g. "cursor"
    field $type       : param : reader = 'Any';
    field $attrs      : param : reader = [];             # [{name,arg}, ...] e.g. :weak
    field $init       : param : reader = undef;          # Initial expression Node
    field $init_op    : param : reader = '=';            # '=', '//=', or '||=' (observable for `state`)
    field $storage    : param : reader = 'my';           # 'my', 'state', 'our', or 'local'
    field $state_slot : param : reader = undef;          # stable index into the persistent-state table
    field $postfix    : param : reader = undef;          # { cond => AST, unless => bool } for a postfix statement modifier
    method set_postfix( $unless, $cond ) { $postfix    = { cond => $cond, unless => $unless }; }
    method set_state_slot($slot)         { $state_slot = $slot; }
};
class Brocken::Katsuro::AST::Stmt::ArrayDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name      : param : reader;                   # "arr" (without sigil)
    field $elem_type : param : reader;                   # "i64"
    field $size_expr : param : reader;                   # AST expression for size
    field $init      : param : reader = undef;           # optional array literal
    field $postfix   : param : reader = undef;           # { cond => AST, unless => bool }
    method set_postfix( $unless, $cond ) { $postfix = { cond => $cond, unless => $unless }; }
};
class Brocken::Katsuro::AST::Stmt::Assign v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $target : param : reader;                      # AST::Node
    field $expr   : param : reader;                      # AST::Node
    field $op     : param : reader = '=';                # '=', '//=', '||='
};
class Brocken::Katsuro::AST::Stmt::Block v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $statements : param : reader = [];
};
class Brocken::Katsuro::AST::Stmt::Lock v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $mode : param : reader = 'mutex';              # 'mutex', 'read', or 'write'
    field $expr : param : reader;                        # AST expression yielding a typed mutex or rwlock handle
    field $body : param : reader;                        # AST::Stmt::Block protected by the lock
};
class Brocken::Katsuro::AST::Stmt::Once v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                        # AST expression yielding a typed once handle
    field $body : param : reader;                        # AST::Stmt::Block run by the thread that claims initialization
};
class Brocken::Katsuro::AST::Stmt::Permit v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                        # AST expression yielding a typed semaphore handle
    field $body : param : reader;                        # AST::Stmt::Block protected by the acquired permit
};
class Brocken::Katsuro::AST::Stmt::If v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $cond  : param : reader;
    field $then  : param : reader;                       # AST::Stmt::Block
    field $elsif : param : reader = [];                  # Array of [cond, Block]
    field $else  : param : reader = undef;               # AST::Stmt::Block
};
class Brocken::Katsuro::AST::Stmt::While v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $cond : param : reader;
    field $body : param : reader;                        # AST::Stmt::Block
};
class Brocken::Katsuro::AST::Stmt::For v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $targets : param : reader = [];                # [{sigil, name, type}, ...] one per element bound each pass
    field $expr    : param : reader = undef;             # iterable list expression; undef is the empty list
    field $body    : param : reader;                     # AST::Stmt::Block
};
class Brocken::Katsuro::AST::Stmt::Break v0.0.1    : isa(Brocken::Katsuro::AST::Node) {};
class Brocken::Katsuro::AST::Stmt::Continue v0.0.1 : isa(Brocken::Katsuro::AST::Node) {};
class Brocken::Katsuro::AST::Stmt::Return v0.0.1   : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader = undef;
};

# Expressions
class Brocken::Katsuro::AST::Expr::BinOp v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op  : param : reader;                         # '+', '-', '==', etc.
    field $lhs : param : reader;                         # AST::Node
    field $rhs : param : reader;                         # AST::Node
};
class Brocken::Katsuro::AST::Expr::Regex v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $pattern        : param : reader;              # display form of the compile-time literal pattern, anchors removed
    field $program        : param : reader = '';         # printable byte program interpreted by the runtime matcher
    field $start          : param : reader = 0;          # program offset at which matching begins
    field $needs_matcher  : param : reader = 0;          # true when the pattern needs the runtime matcher
    field $flags          : param : reader = '';         # canonical subset of 'imsx'
    field $capture_count  : param : reader = 0;          # number of numbered capture groups in the pattern
    field $anchored_start : param : reader = 0;          # leading ^ matched at offset 0
    field $anchored_end   : param : reader = 0;          # trailing $ matched at the end of the subject
};
class Brocken::Katsuro::AST::Expr::CompiledRegex v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $regex : param : reader;                       # wrapped Expr::Regex carrying the compile-time program
};
class Brocken::Katsuro::AST::Expr::Match v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op    : param : reader;                       # '=~' or '!~'
    field $expr  : param : reader;                       # stringified left operand
    field $regex : param : reader;                       # Expr::Regex, Expr::CompiledRegex, or a scalar Var holding a descriptor
};
class Brocken::Katsuro::AST::Expr::Substitution v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op          : param : reader;                 # '=~', set when bound to a target
    field $target      : param : reader;                 # scalar lvalue being rewritten
    field $regex       : param : reader;                 # Expr::Regex literal program, or a scalar Var naming a compiled descriptor
    field $replacement : param : reader;                 # decoded literal replacement bytes
};
class Brocken::Katsuro::AST::Expr::LoweredValue v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $value : param : reader;                       # an already-lowered IR operand, used by substitution write-back
};
class Brocken::Katsuro::AST::Expr::UnOp v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op   : param : reader;                        # '-', '!', 'not'
    field $expr : param : reader;                        # AST::Node
};
class Brocken::Katsuro::AST::Expr::IncDec v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op      : param : reader;                     # '++' or '--'
    field $prefix  : param : reader;                     # 1 for `++$x`, 0 for `$x++`
    field $operand : param : reader;                     # an lvalue AST::Node
};
class Brocken::Katsuro::AST::Expr::Const v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $value : param : reader;
    field $type  : param : reader;                       # 'Int', 'Float', 'String', 'Bool', or a native type name
    field $name  : param : reader = undef;               # source spelling when this constant came from a `const` declaration
};
class Brocken::Katsuro::AST::Expr::Var v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $sigil : param : reader;
    field $name  : param : reader;
};
class Brocken::Katsuro::AST::Expr::PodTable v0.0.1 : isa(Brocken::Katsuro::AST::Node) {

    # `$=pod` under the explicit Pod6 gate: an opaque pointer to the lazily emitted read-only block table.
};

# Subroutine / Class Declarations
class Brocken::Katsuro::AST::Stmt::SubDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name        : param : reader;            # subroutine name
    field $params      : param : reader = [];       # Array of {type, sigil, name, default, named, ref}
    field $return_type : param : reader = undef;    # undef -> infer from body
    field $body        : param : reader;            # AST::Stmt::Block
    field $prototype   : param : reader = 0;        # `sub f();` -- signature only; a definition must follow
    field $closure_env : param : reader = 0;        # hidden closure: bind captured names from a `%__env` parameter
    field $captures    : param : reader = undef;    # [{ name, sigil, type }, ...] the hidden closure closes over
    field $class       : param : reader = undef;    # the class whose method hoisted this closure (for `$self` resolution)
    field $variadic    : param : reader = 0;        # no parameter list: any number of arguments bind to `@_`
    field $attrs       : param : reader = [];       # Sub attributes: [{name, arg, library, line, col}], e.g. :affix(libc())
};
class Brocken::Katsuro::AST::Stmt::ClassDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name     : param : reader;
    field $version  : param : reader = undef;       # from `class NAME VERSION`
    field $attrs    : param : reader = [];          # Class attributes: [{name, arg}], e.g. :isa(Base)
    field $adjoins  : param : reader = [];          # Array of AST::Stmt::Adjoin, flattened by the lowerer
    field $fields   : param : reader = [];          # Array of AST::Stmt::FieldDecl
    field $methods  : param : reader = [];          # Array of AST::Stmt::MethodDecl
    field $adjusts  : param : reader = [];          # Array of AST::Stmt::Adjust (run in declaration order)
    field $destroys : param : reader = [];          # Array of AST::Stmt::Adjust wrapping DESTROY blocks
    method set_fields($list)  { $fields  = $list; }
    method set_methods($list) { $methods = $list; }
};

# A role is a compile-time fragment: its fields, methods, and requirements are copied into every class that adjoins
# it. It is never registered as a class, never gets a class id, and never emits a Role::method symbol.
class Brocken::Katsuro::AST::Stmt::RoleDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name     : param : reader;
    field $version  : param : reader = undef;
    field $attrs    : param : reader = [];
    field $adjoins  : param : reader = [];      # roles may adjoin other roles
    field $fields   : param : reader = [];      # Array of AST::Stmt::FieldDecl
    field $methods  : param : reader = [];      # Array of AST::Stmt::MethodDecl
    field $requires : param : reader = [];      # Array of AST::Stmt::RequiresDecl
};

# `requires name;` asserts that the consuming class supplies a method of that name. A signature may be written after
# the name (`requires compare(Any $other) :returns(i64);`) to check arity, parameter types, and return type too.
class Brocken::Katsuro::AST::Stmt::RequiresDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name          : param : reader;
    field $params        : param : reader = [];
    field $return_type   : param : reader = undef;
    field $has_signature : param : reader = 0;
};
class Brocken::Katsuro::AST::Stmt::Adjoin v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name : param : reader;
};

# `package NAME;` prefixes the declarations that follow until the end of the enclosing scope; `package NAME { ... }`
# scopes the prefix to the block. The parser resolves the current package and stamps it onto every statement, so the
# lowerer reads `package` off the node rather than replaying the declarations.
class Brocken::Katsuro::AST::Stmt::PackageDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name    : param : reader;            # e.g. "Brocken::Runtime"
    field $body    : param : reader = undef;    # AST::Stmt::Block for the block form, undef for `name;`
    field $version : param : reader = undef;    # strict version literal (v1.2.3 or 1.2.3), or undef
};
class Brocken::Katsuro::AST::Stmt::FieldDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $type       : param : reader;            # scalar type, or the array/hash element/value type
    field $name       : param : reader;            # without sigil
    field $attrs      : param : reader = [];       # [{ name => 'reader', arg => undef }, ...]
    field $default    : param : reader = undef;    # default value expression
    field $default_op : param : reader = undef;    # '=', '//=', or '||='

    # Array/hash fields. `kind` is 'scalar', 'array', or 'hash'. An array field written `[T; N] $name` is
    # `inline` (N elements of `elem_type` reserved in the object); one written `T @name` is a single pointer slot
    # to element data. A `%name` field is a pointer slot holding hash data. `size_expr` is only set for the inline
    # form.
    field $sigil     : param : reader = '$';
    field $kind      : param : reader = 'scalar';
    field $elem_type : param : reader = undef;
    field $size_expr : param : reader = undef;
    field $inline    : param : reader = 0;
};
class Brocken::Katsuro::AST::Stmt::MethodDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name        : param : reader;
    field $params      : param : reader = [];       # Array of {type, sigil, name, default, named, ref}; does NOT include $self
    field $return_type : param : reader = undef;    # undef -> infer from body
    field $body        : param : reader;            # AST::Stmt::Block
    field $variadic    : param : reader = 0;        # no parameter list: any number of arguments bind to `@_`
};
class Brocken::Katsuro::AST::Stmt::Adjust v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $body : param : reader;                   # AST::Stmt::Block
};

# Expression helpers
class Brocken::Katsuro::AST::Expr::Paren v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;
};
class Brocken::Katsuro::AST::Expr::Ident v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name : param : reader;                   # bare identifier (function name)
};
class Brocken::Katsuro::AST::Expr::FieldAccess v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $obj   : param : reader;                  # expression evaluating to an object pointer
    field $field : param : reader;                  # field name (without sigil)
};
class Brocken::Katsuro::AST::Expr::ArrayIndex v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $array : param : reader;                  # expression (usually Var)
    field $index : param : reader;                  # index expression (usually Const)
};
class Brocken::Katsuro::AST::Expr::ArraySlice v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $array   : param : reader;                # the `@a` variable; the array is resolved by its name
    field $indices : param : reader;                # Array of index expressions, or a single Expr::Range
};
class Brocken::Katsuro::AST::Expr::HashIndex v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $hash : param : reader;                   # expression yielding the hash pointer (usually a % Var)
    field $key  : param : reader;                   # key expression (stringified at the call site)
};
class Brocken::Katsuro::AST::Expr::HashSlice v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $hash : param : reader;                   # the `@h` variable; the hash is resolved by its name
    field $keys : param : reader;                   # Array of key expressions (a comma list, or one local array)
};
class Brocken::Katsuro::AST::Expr::Exists v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                   # the hash element to test (an Expr::HashIndex)
};
class Brocken::Katsuro::AST::Expr::Defined v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                   # the value to test for `undef` (null)
};
class Brocken::Katsuro::AST::Expr::Delete v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                   # the hash element to remove (an Expr::HashIndex)
};
class Brocken::Katsuro::AST::Expr::HashKeys v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op   : param : reader;                   # 'keys' or 'values'
    field $expr : param : reader;                   # the hash variable (an Expr::Var with sigil '%')
};
class Brocken::Katsuro::AST::Expr::Each v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                   # the hash variable (an Expr::Var with sigil '%')
};
class Brocken::Katsuro::AST::Expr::Undef v0.0.1 : isa(Brocken::Katsuro::AST::Node) {

    # the bare `undef` value -- a null box (Type Tag 0)
};
class Brocken::Katsuro::AST::Expr::UndefOp v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                   # the variable/array/hash to reset to undef
};
class Brocken::Katsuro::AST::Expr::ArrayOp v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op    : param : reader;                  # 'push' | 'pop' | 'shift' | 'unshift' | 'splice'
    field $array : param : reader;                  # the array operand (an Expr::Var with sigil '@')
    field $args  : param : reader = [];             # push/unshift values, or splice's offset/length/values
};
class Brocken::Katsuro::AST::Expr::MethodCall v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $obj    : param : reader;                 # expression evaluating to an object pointer
    field $method : param : reader;                 # method name
    field $args   : param : reader = [];            # Array of AST::Node
};
class Brocken::Katsuro::AST::Expr::ClassConst v0.0.1 : isa(Brocken::Katsuro::AST::Node) {

    # resolves to the current class name as a string constant
};

# Emitted specifically for Brocken::* pseudo-namespace memory operations
class Brocken::Katsuro::AST::Expr::IntrinsicCall v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $name : param : reader;                   # e.g. "load_i64"
    field $args : param : reader = [];              # Array of AST::Node
};
class Brocken::Katsuro::AST::Expr::Ternary v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $cond : param : reader;
    field $then : param : reader;
    field $else : param : reader;
};
class Brocken::Katsuro::AST::Expr::Want v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $context : param : reader;                # type name, 'list', 'scalar', or 'void'
};
class Brocken::Katsuro::AST::Expr::Call v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $func_name : param : reader;
    field $args : param : reader = [];

    # Optional bareword handle on `say`/`print` (`STDOUT` or `STDERR`) or `<STDIN>`/`<>`. Ordinary calls leave it undef.
    field $handle : param : reader = undef;

    # Optional handle expression on `say`/`print` (`print $fh "text"`) or `<$fh>`. Kept separate from the bareword
    # string so the standard-handle surface and its existing diagnostics stay unchanged.
    field $handle_expr : param : reader = undef;

    # Set by the parser for I/O builtins so the lowerer does not hijack a user sub with the same name.
    field $builtin_io : param : reader = 0;
};

# `sub (params) :returns(T) { body }` -- an anonymous subroutine expression. The closure pre-pass fills in
# `hidden_name` (the synthesized top-level function that carries the body) and `captures` (the free variables it
# closes over, each `{ name, sigil, type }`), then the node lowers to the closure value itself.
class Brocken::Katsuro::AST::Expr::AnonSub v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $params      : param : reader = [];
    field $return_type : param : reader = undef;
    field $body        : param : reader;
    field $hidden_name : param : reader = undef;    # set by the closure pre-pass
    field $captures    : param : reader = undef;    # [{ name, sigil, type }, ...] set by the closure pre-pass
    method set_closure( $name, $caps ) { $hidden_name = $name; $captures = $caps; }
};

# `$c(...)` -- a call whose callee is a runtime value (a closure) rather than a statically named sub.
class Brocken::Katsuro::AST::Expr::IndirectCall v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $callee : param : reader;
    field $args : param : reader = [];
};

# `\$x`, `\@a`, `\%h` -- take a reference to a local's storage. The operand carries the sigil, so the lowerer knows
# whether the pointer addresses a scalar slot, an array's element 0, or a hash table. Lowering fills in `$meta`
# (pointee type / element kind) which travels with the node when an assignment records it as the value of a
# variable; a later `PostDeref` on that variable reads it back to interpret the pointer.
class Brocken::Katsuro::AST::Expr::Ref v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $operand : param : reader;
    field $meta;
    method set_meta($m) { $meta = $m }
    method meta()       { return $meta }
};

# Postfix dereference: `$r->$*`, `$r->@*`, `$r->%*`, `$r->@[...]`, `$r->@{...}`. `form` is one of '$*', '@*', '%*',
# '@[]', '@{}'; `subscripts` holds the index/key expressions for the two slice forms.
class Brocken::Katsuro::AST::Expr::PostDeref v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $operand    : param : reader;
    field $form       : param : reader;
    field $subscripts : param : reader = [];
};

# `map { BODY } LIST` / `grep { BODY } LIST` / `sort { BODY } LIST` -- the block is a synthesized anonymous sub whose
# parameter(s) are `$_` (map/grep) or `$a`/`$b` (sort), and LIST is the growable array it walks. The closure pre-pass
# hoists the block like any other anonymous sub, and the lowerer calls the matching `array_map`/`array_grep`/`array_sort`
# runtime helper with the resulting closure value.
class Brocken::Katsuro::AST::Expr::ListOp v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $op    : param : reader;    # 'map' | 'grep' | 'sort'
    field $block : param : reader;    # the Expr::AnonSub binding $_ (map/grep) or $a/$b (sort)
    field $list  : param : reader;    # the source array expression
};

# List expressions and list assignment
class Brocken::Katsuro::AST::Expr::List v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $elements : param : reader;    # Array of AST::Node
};
class Brocken::Katsuro::AST::Expr::Hash v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $pairs : param : reader;       # Array of { key => AST::Node, value => AST::Node }
};
class Brocken::Katsuro::AST::Expr::Range v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $from : param : reader;        # AST::Node lower bound (inclusive)
    field $to   : param : reader;        # AST::Node upper bound (inclusive)
};
class Brocken::Katsuro::AST::Stmt::ListVarDecl v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $targets : param : reader;            # Array of { sigil, name, type } (type optional, inferred)
    field $expr    : param : reader;            # AST::Node (RHS expression)
    field $postfix : param : reader = undef;    # { cond => AST, unless => bool }
    method set_postfix( $unless, $cond ) { $postfix = { cond => $cond, unless => $unless }; }
};
class Brocken::Katsuro::AST::Stmt::TryCatch v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $try_body     : param : reader;            # AST::Stmt::Block
    field $catch_var    : param : reader = undef;    # string (variable name) or undef
    field $catch_body   : param : reader = undef;    # AST::Stmt::Block or undef
    field $finally_body : param : reader = undef;    # AST::Stmt::Block or undef
};
class Brocken::Katsuro::AST::Stmt::Exit v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $code : param : reader = undef;            # AST::Node exit status expression, or undef for 0
};
class Brocken::Katsuro::AST::Stmt::Throw v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $expr : param : reader;                    # AST::Node expression to throw
};
class Brocken::Katsuro::AST::Stmt::Warn v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $args : param : reader = [];               # Array of AST::Node messages (empty for the bare form)
};
class Brocken::Katsuro::AST::Stmt::Die v0.0.1 : isa(Brocken::Katsuro::AST::Node) {
    field $args : param : reader = [];               # Array of AST::Node messages (empty for the bare form)
} 1;
