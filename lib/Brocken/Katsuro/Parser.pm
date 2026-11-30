use v5.42;
use feature qw[class];
no warnings qw[experimental::class experimental::builtin];
#
class Brocken::Katsuro::Parser v0.0.1 {
    use Brocken::Katsuro::AST;
    use Brocken::Katsuro::Pod;
    use Brocken::Katsuro::Special;
    use Carp ();
    field $tokens   : param;
    field $filename : param = '';
    field $pos      : param = 0;
    field $pod6           : param = 0;  # opt-in flag; set from source/API/CLI by the caller
    field $pod6_meta      : param = 0;  # gate for validating Pod6 meta annotations
    field $pod_blocks     = [];         # raw POD tokens collected for the document tree
    field $pending_pod    = [];         # blocks waiting for the next declaration
    field $features        = {};
    field $pragmas         = {};       # compatibility pragmas (`use strict`, `use VERSION`, and friends)
    field $current_package = undef;    # namespace from a `package NAME` declaration; stamped onto following nodes
    field $class_type_names;           # cache: { ClassName => 1 } for every `class NAME` in the token stream
    field $_sub_names;                 # cache: { subname => 1 } for every `sub NAME` in the token stream
    field $state_counter = 0;           # stable slot index for each `state` declaration in this parse
    field $constants     = {};          # source spelling (`$NAME`) -> folded Expr::Const for each `const` declaration
    field $io_builtins;                  # cached builtin-name set, with user `sub` declarations removed
    field $uses_match_state = 0;         # a capture regex or match variable needs the hidden match-record slot
    field $generated_decls  = [];        # hidden worker subs created by safe concurrency scope sugar
    field $safe_scope_counter = 0;       # stable unique suffix for generated concurrency names
    field $rendezvous_handle;            # barrier variable name while parsing a `parallel` worker body
    field $guarded_names = [];           # payload names currently visible inside a `guard` block
    field $guard_payload_names = {};     # every payload name introduced by a `guard` in this parse
    field $cancellation_names = [];      # cancellation token names currently in scope
    field $handoff_body_depth = 0;       # inside a handoff worker body, where all shared capability bits are cleared
    field $known_names = {};             # lexical names already declared in source order, for shadow checks

    # Precedence constants
    use constant {
        PREC_LOWEST  => 0,
        PREC_ASSIGN  => 10,
        PREC_TERNARY => 12,
        PREC_OR      => 15,
        PREC_AND     => 17,
        PREC_BITOR   => 18,
        PREC_BITXOR  => 19,
        PREC_BITAND  => 20,
        PREC_COMPARE => 25,
        PREC_SHIFT   => 30,
        PREC_SUM     => 35,
        PREC_PRODUCT => 45,
        PREC_UNARY   => 55,
        PREC_POSTFIX => 56,
        PREC_CALL    => 60,
        PREC_DEREF   => 65
    };
    my %TYPE_KEYWORDS = map { $_ => 1 } qw[Int String Any Bool chan ptr thread shared mutex condvar rwlock barrier once semaphore int bool i1 i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64];
    my %FEATURE_TYPES = (
        i128    => 'brocken_native_types',
        u128    => 'brocken_native_types',
        thread  => 'brocken_shared_threads',
        shared  => 'brocken_shared_threads',
        mutex   => 'brocken_shared_threads',
        condvar => 'brocken_shared_threads',
        rwlock  => 'brocken_shared_threads',
        barrier => 'brocken_shared_threads',
        once    => 'brocken_shared_threads',
        semaphore => 'brocken_shared_threads'
    );
    my %ATOMIC_ELEMENT_TYPES = map { $_ => 1 } qw[i64 u64 bool ptr];

    # `guard` binds an immediate scalar to a hidden mutex. Managed values and lock pointers stay behind the raw
    # typed-handle APIs, so the safe form cannot accidentally make a boxed aggregate cross a thread boundary.
    my %GUARD_TYPES = map { $_ => 1 } qw[int bool i1 i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64];

    # Perl pragmas that historical source expects to see, but which have no effect on Brocken's strict lexical model.
    # They are recorded in $pragmas so a future feature gate can inspect them without re-parsing the header.
    my %NOOP_PRAGMAS = map { $_ => 1 } qw[strict warnings];

    # Assignment operators. `=` and the short-circuit forms keep their own lowering; the arithmetic/bitwise/string
    # compound forms (`$x += 1`) parse as `$x = $x OP 1`, so they reuse the ordinary `=` lowering and its reference
    # counting. The target sub-expressions are re-evaluated once (a `%map{key}` key is computed twice).
    my %ASSIGN_OPS      = map { $_ => 1 } qw[= += -= *= /= %= &= |= ^= <<= >>= .= //= ||=];
    my %COMPOUND_ASSIGN = map { $_ => 1 } qw[+= -= *= /= %= &= |= ^= <<= >>= .=];
    method peek()       { $tokens->[$pos] }
    method peek_at($n)  { $tokens->[ $pos + $n ] }
    method prev()       { $tokens->[ $pos - 1 ] }
    method advance()    { $tokens->[ $pos++ ] }

    method _pos_token( $token = undef ) {
        $token //= $self->prev();
        return ( file => $filename, line => ( $token->{line} // 0 ), col => ( $token->{col} // 0 ) );
    }

    method check( $type, $value = undef ) {
        my $t = $self->peek();
        return 0 unless $t;
        return 0 unless $t->{type} eq $type;
        return 1 if !defined $value;
        return $t->{value} eq $value;
    }

    method _loc( $t = undef ) {
        $t //= $self->peek();
        return $t ? "$filename line $t->{line}, col $t->{col}" : 'end of input';
    }

    # `use brocken::pod6 :meta;` arrives as OP(':') + IDENT('meta'). Look ahead without consuming so the ordinary
    # `use brocken::pod6;` path and its error messages stay unchanged.
    method _has_pod6_meta_suffix() {
        my $colon = $tokens->[$pos];
        my $meta  = $tokens->[ $pos + 1 ];
        return $colon && $colon->{type} eq 'OP' && $colon->{value} eq ':'
            && $meta && $meta->{type} eq 'IDENT' && $meta->{value} eq 'meta';
    }

    method _consume_pod6_meta_suffix() {
        $self->advance();
        $self->advance();
    }

    # `WHY(&name)` is the Pod6 spelling for "the declarator doc attached to name". `&` is otherwise only an infix
    # bitwise operator, so this is parsed as one narrow call form instead of making `&` a prefix operator. Literal
    # names become a string constant that the Lowerer folds through the Pod document. Other argument forms fall back
    # to an ordinary call so they can use the runtime table when the program requested one.
    method _parse_pod_why_call($token) {
        # The call parenthesis has already been consumed by the Pratt loop before `led` runs.
        if ( $self->check( 'OP', '&' ) || $self->check('STRING') || $self->check('IDENT') ) {
            $self->advance() if $self->check( 'OP', '&' );
            my $name_tok = $self->check('STRING') ? $self->advance()
                : $self->check('IDENT')          ? $self->advance()
                :                                  undef;
            Carp::croak( "WHY() expects &name, name, or 'name' at " . $self->_loc($name_tok) ) unless $name_tok;
            $self->consume(')');
            my $literal = Brocken::Katsuro::AST::Expr::Const->new(
                $self->_pos_token($name_tok),
                value => $name_tok->{value},
                type  => 'String',
            );
            return Brocken::Katsuro::AST::Expr::Call->new(
                $self->_pos_token($token),
                func_name => 'WHY',
                args      => [$literal],
            );
        }
        # Keep the old empty-call diagnostic exactly as it was before dynamic arguments were allowed.
        Carp::croak( "WHY() expects &name, name, or 'name' at " . $self->_loc() ) if $self->check(')');
        my $args = $self->parse_call_args_after_paren();
        return Brocken::Katsuro::AST::Expr::Call->new(
            $self->_pos_token($token),
            func_name => 'WHY',
            args      => $args,
        );
    }

    method consume( $type, $value = undef, $msg = undef ) {
        my $t = $self->peek();
        if ( !$msg ) {
            my $got = $t ? $t->{type} . " '" . $t->{value} . "'" : 'EOF';
            $msg = "Expected $type" . ( defined $value ? " '$value'" : '' ) . ", got $got at " . $self->_loc($t);
        }
        if ( !$t || $t->{type} ne $type || ( defined $value && $t->{value} ne $value ) ) {
            Carp::croak( $msg . ' at ' . $self->_loc($t) );
        }
        return $self->advance();
    }

    method is_type($token) {
        return 0 unless $token;

        # A native/keyword type. A feature-gated one (`i128`) is only a type when its feature is on.
        if ( $token->{type} eq 'KEYWORD' && exists $TYPE_KEYWORDS{ $token->{value} } ) {
            my $needs_feature = $FEATURE_TYPES{ $token->{value} };
            return $needs_feature ? ( $features->{$needs_feature} || 0 ) : 1;
        }

        # A class name is also a type: a bare instance pointer (`ptr`-shaped). The set is collected up front so a
        # field or parameter may name a class declared later in the file.
        return 1 if $token->{type} eq 'IDENT' && $self->_class_type_names->{ $token->{value} };
        return 0;
    }

    # `Atomic<T>` is the one parameterized source type in v1. It stays behind the shared-thread feature and accepts
    # only immediate scalar/pointer payloads; the lowerer carries the element spelling as source-type metadata while
    # the cell itself lowers to an ordinary pointer. Keeping this narrow avoids introducing a general generic type
    # system just to describe lock-serialized shared slots.
    method _is_atomic_type_at($offset = 0) {
        my $head = $self->peek_at($offset) // return 0;
        return 0 unless $head->{type} eq 'IDENT' && $head->{value} eq 'Atomic';
        my $lt = $self->peek_at( $offset + 1 );
        return 0 unless $lt && $lt->{type} eq 'OP' && $lt->{value} eq '<';
        Carp::croak( "Atomic<T> requires use feature 'brocken_shared_threads' at " . $self->_loc($head) )
            unless $features->{'brocken_shared_threads'};

        my $param = $self->peek_at( $offset + 2 );
        Carp::croak( "Atomic<T> accepts only i64, u64, bool, or ptr at " . $self->_loc($param) )
            unless $param && $param->{type} eq 'KEYWORD' && $ATOMIC_ELEMENT_TYPES{ $param->{value} };

        my $gt = $self->peek_at( $offset + 3 );
        Carp::croak( "Expected '>' after Atomic<T> at " . $self->_loc($gt) )
            unless $gt && $gt->{type} eq 'OP' && $gt->{value} eq '>';
        return 1;
    }

    method _has_type() {
        return 1 if $self->_is_atomic_type_at();
        return $self->is_type( $self->peek() ) ? 1 : 0;
    }

    method _consume_type($msg = undef) {
        if ( $self->_is_atomic_type_at() ) {
            $self->advance();                       # Atomic
            $self->consume( 'OP', '<' );
            my $param = $self->advance()->{value};
            $self->consume( 'OP', '>' );
            return "Atomic<$param>";
        }
        return $self->advance()->{value} if $self->is_type( $self->peek() );
        my $tok = $self->peek();
        $msg //= 'Expected type';
        Carp::croak( $msg . ' at ' . $self->_loc($tok) );
    }

    # Every `class NAME` in the token stream, whether or not the declaration has been reached yet. A string or a
    # comment can never masquerade as the `class` keyword, so a flat scan of the (already lexed) tokens is enough.
    method _class_type_names() {
        $class_type_names //= do {
            my %names;
            my $i = 0;
            while ( $i < $tokens->@* ) {
                my $t = $tokens->[$i];
                if ( $t && $t->{type} eq 'KEYWORD' && $t->{value} eq 'class' ) {
                    my $n = $tokens->[ $i + 1 ];
                    $names{ $n->{value} } = 1 if $n && $n->{type} eq 'IDENT';
                }
                $i++;
            }
            \%names;
        };
        return $class_type_names;
    }

    # Every `sub NAME` in the token stream, collected the same way as the class names. A flat scan rather than a
    # declaration-order registry is what lets a paren-less call name a sub declared later in the file: `say render2
    # 'Alex'` resolves even before `sub render2` is reached, so no prototype is needed for the forward reference.
    # Type keywords are valid sub names too: Perl-ish type constructors are ordinary subs, so `sub i64() { ... }`
    # must be recognized by the same scan as `sub render2 { ... }`.
    method _sub_names() {
        $_sub_names //= do {
            my %names;
            my $i = 0;
            while ( $i < $tokens->@* ) {
                my $t = $tokens->[$i];
                if ( $t && $t->{type} eq 'KEYWORD' && $t->{value} eq 'sub' ) {
                    my $n = $tokens->[ $i + 1 ];
                    if ($n) {
                        $names{ $n->{value} } = 1
                            if $n->{type} eq 'IDENT'
                            || ( $n->{type} eq 'KEYWORD' && $TYPE_KEYWORDS{ $n->{value} } );
                    }
                }
                $i++;
            }
            \%names;
        };
        return $_sub_names;
    }

    # Builtin I/O names are recognised in expression position. A user `sub open` (or `readline`, ...) wins over the
    # builtin, so this flat scan mirrors `_sub_names` and keeps existing programs with those sub names compiling
    # unchanged. The `<$fh>` operator always builds the readline builtin directly; it is syntax, not a sub call.
    method _io_builtin_names() {
        $io_builtins //= do {
            my %names = map { $_ => 1 } qw[open close readline eof];
            my $i = 0;
            while ( $i < $tokens->@* ) {
                my $t = $tokens->[$i];
                if ( $t && $t->{type} eq 'KEYWORD' && $t->{value} eq 'sub' ) {
                    my $n = $tokens->[ $i + 1 ];
                    delete $names{ $n->{value} } if $n && $n->{type} eq 'IDENT';
                }
                $i++;
            }
            \%names;
        };
        return $io_builtins;
    }

    # Keywords that can begin an argument expression. `if`/`unless` are deliberately absent: after a bareword they are
    # the statement's postfix modifier (`render if $cond`), not an argument.
    my %TERM_KEYWORDS = map { $_ => 1 }
        qw[true false True False __CLASS__ __PACKAGE__ __LINE__ __FILE__ want length exists defined delete undef keys values push pop shift unshift splice];

    # Whether this token can begin an argument of a paren-less call. A `(` is the parenthesised call form, handled by
    # `led`, so it is not an argument start.
    method _starts_argument($t) {
        return 0 unless $t;
        return 1 if $t->{type} =~ /^(?:NUM|FLOAT|STRING|QW|VAR|IDENT)$/;
        return 1 if $t->{type} eq 'KEYWORD' && $TERM_KEYWORDS{ $t->{value} };
        return 0;
    }

    # Whether a known sub name at this position is a paren-less call rather than a bareword. A following `(` is the
    # parenthesised call, `->` a method/field access, `{` a subscript, and `=>` a hash key, so those keep the name a
    # bareword. A following `[` is handled earlier as Perl's bracketed arrayref argument form. Everywhere else -- a
    # term (which becomes the arguments), or a list terminator such as `,`/`;`/`)`/`]` (a zero-argument call) -- the
    # name is called.
    method _is_parenless_call($next) {
        return 0 unless $next;
        return 0 if $next->{type} eq '(';
        return 0 if $next->{type} eq '{' || $next->{type} eq '}';
        return 0 if $next->{type} eq '[';
        # `]` ends the enclosing bracketed argument list, so a known sub before it is a zero-argument call: `Mutex[i64]`
        # is `Mutex([i64()])`, exactly as Perl parses it.
        return 0 if $next->{type} eq 'OP' && ( $next->{value} eq '->' || $next->{value} eq '=>' );
        return 1;
    }

    # The arguments of a paren-less ("list operator") call: a comma-separated list that runs to the end of the
    # statement or the enclosing delimiter. A name followed immediately by a comma is a zero-argument call -- the comma
    # separates the enclosing list -- which is how `say render, render2 'Alex'` gives `render` no arguments.
    method parse_parenless_args() {
        my @args;
        if ( $self->_starts_argument( $self->peek() ) ) {
            while (1) {
                push @args, $self->parse_expression(0);
                last unless $self->check(',');
                $self->advance();
            }
        }
        return \@args;
    }

    method parse_parenless_call( $name, $token ) {
        return Brocken::Katsuro::AST::Expr::Call->new( $self->_pos_token($token), func_name => $name, args => $self->parse_parenless_args );
    }

    # Perl parses `sub Mutex($type)` followed by `Mutex[i64]` as `Mutex([i64()])`: the brackets are an anonymous
    # array reference passed as the one argument, not a subscript on the bareword. Keeping that as a general call form
    # (rather than type syntax) is what lets capitalized subs act as Affix-style type constructors in Brocken.
    method parse_bracket_call( $name, $token ) {
        $self->consume('[');
        my @elements;
        until ( $self->check(']') || $self->check('EOF') ) {
            if (@elements) {
                last if $self->check(']');
                $self->consume(',');
            }
            push @elements, $self->parse_expression(0);
        }
        $self->consume(']');

        my $list = Brocken::Katsuro::AST::Expr::List->new(
            $self->_pos_token($token), elements => \@elements
        );
        my $array_ref = Brocken::Katsuro::AST::Expr::Ref->new(
            $self->_pos_token($token), operand => $list
        );
        return Brocken::Katsuro::AST::Expr::Call->new(
            $self->_pos_token($token), func_name => $name, args => [$array_ref]
        );
    }

    # === Top level ===
    method parse_program() {
        $uses_match_state = 0;
        $generated_decls  = [];
        $safe_scope_counter = 0;
        $rendezvous_handle  = undef;
        $guarded_names      = [];
        $guard_payload_names = {};
        $handoff_body_depth  = 0;
        $known_names        = {};
        my @stmts;
        while ( !$self->check('EOF') ) {
            if ( $self->check('POD') || $self->check('DATA') ) {
                $self->_collect_pod_token( $self->advance() );
                next;
            }
            my $stmt = $self->parse_decl_or_stmt();
            push @stmts, $stmt if defined $stmt;
        }
        my $document = @$pod_blocks
            ? Brocken::Katsuro::Pod->build_document( $pod_blocks, meta_gate => $pod6_meta )
            : undef;
        push @stmts, @$generated_decls;
        return Brocken::Katsuro::AST::Program->new( $self->_pos_token( $tokens->[0] // $stmts[0] ), statements => \@stmts,
            pod => $document, uses_match_state => $uses_match_state, features => { %$features } );
    }

    method parse_decl_or_stmt() {
        if ( $self->check('POD') || $self->check('DATA') ) {
            $self->_collect_pod_token( $self->advance() );
            return undef;
        }
        return $self->_attach_pod( $self->parse_class_decl() )   if $self->check( 'KEYWORD', 'class' );
        return $self->_attach_pod( $self->parse_role_decl() )    if $self->check( 'KEYWORD', 'role' );
        return $self->_attach_pod( $self->parse_sub_decl() )     if $self->check( 'KEYWORD', 'sub' );
        return $self->_attach_pod( $self->parse_package_decl() ) if $self->check( 'KEYWORD', 'package' );
        return $self->parse_statement();
    }

    # Pod6 blocks are collected instead of becoming executable statements. Declarator blocks (`=for method foo`) wait
    # for the next declaration; any Node that can carry `why` receives the nearest one. This is pure metadata: lowering
    # never walks it.
    method _collect_pod_token($token) {
        if ( $token->{type} eq 'POD' ) {
            # Keep one Block instance shared by the pending declarator attachment and the document tree, so a qualified
            # symbol recorded by `_attach_pod` is the same one the document index sees.
            my $block = Brocken::Katsuro::Pod->block_from_token($token);
            push @$pod_blocks, $block;
            push @$pending_pod, $block;
        }
        return;
    }

    method _stmt_symbol($stmt) {
        my $name = $stmt->can('name') ? $stmt->name : '';
        return undef unless defined $name && $name ne '';
        my $package = $stmt->can('package') ? $stmt->package : undef;
        return $name if $package && $name =~ /::/;
        return $package ? "$package::$name" : $name;
    }

    method _attach_pod($stmt, $owner = undef) {
        return $stmt unless defined $stmt && @$pending_pod && $stmt->can('set_why');
        my $block  = $pending_pod->[-1];
        my $symbol = Brocken::Katsuro::Pod->symbol_for_block($block) // $self->_stmt_symbol($stmt);
        if ( defined $symbol && $symbol !~ /::/ ) {
            my $qualifier = $owner // $current_package;
            $symbol = $qualifier . '::' . $symbol if defined $qualifier && $qualifier ne '';
        }
        $block->set_symbol($symbol) if defined $symbol;
        $stmt->set_why($block);
        @$pending_pod = ();
        return $stmt;
    }

    # `package NAME;` sets the namespace for later declarations in the same scope; `package NAME { ... }` scopes it to
    # the block. Either way the parser stamps its `$current_package` onto every node it builds, so the lowerer never has
    # to replay a package declaration.
    method parse_package_decl() {
        my $pkg_token  = $self->advance();
        my $name_token = $self->consume( 'IDENT', undef, "Expected package name after 'package'" );
        my $name       = $name_token->{value};
        my $version;
        if ( $self->check('VERSION') || $self->check('FLOAT') || $self->check('NUM') ) {
            $version = $self->advance()->{value};
        }
        if ( $self->check('{') ) {
            my $saved = $current_package;
            $current_package = $name;
            my $body = $self->parse_package_block();
            $current_package = $saved;
            return Brocken::Katsuro::AST::Stmt::PackageDecl->new( $self->_pos_token($pkg_token), name => $name, version => $version, body => $body );
        }
        $self->_semicolon("Expected ';' or '{' after 'package $name'");
        $current_package = $name;
        return Brocken::Katsuro::AST::Stmt::PackageDecl->new( $self->_pos_token($pkg_token), name => $name, version => $version );
    }

    # A package block is a declaration scope, like the program itself: it holds sub/class/package declarations as well
    # as loose statements, so it is parsed with parse_decl_or_stmt rather than the statement-only parse_block.
    method parse_package_block() {
        my $brace_token = $self->consume('{');
        my @stmts;
        until ( $self->check('}') || $self->check('EOF') ) {
            my $stmt = $self->parse_decl_or_stmt();
            push @stmts, $stmt if defined $stmt;
        }
        $self->consume('}');
        return Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($brace_token), statements => \@stmts );
    }

    # === Statements ===
    # Every statement is stamped with the package in effect where it was written, so the lowerer can resolve an
    # unqualified name through the enclosing `package NAME` without replaying the declarations.
    method parse_statement() {
        my $stmt = $self->_parse_statement();
        $stmt->set_package($current_package) if defined $stmt;
        return $stmt;
    }

    method _parse_statement() {
        return $self->_parse_use() if $self->check( 'KEYWORD', 'use' );
        return $self->_parse_no()  if $self->check( 'KEYWORD', 'no' );
        return $self->parse_var_decl()     if $self->check( 'KEYWORD', 'my' );
        return $self->parse_var_decl('state') if $self->check( 'KEYWORD', 'state' );
        return $self->parse_var_decl('our') if $self->check( 'KEYWORD', 'our' );
        return $self->parse_var_decl('local') if $self->check( 'KEYWORD', 'local' );
        return $self->parse_const_decl()   if $self->check( 'KEYWORD', 'const' );
        return $self->parse_if()           if $self->check( 'KEYWORD', 'if' );
        return $self->parse_unless()       if $self->check( 'KEYWORD', 'unless' );
        return $self->parse_while()        if $self->check( 'KEYWORD', 'while' );
        return $self->parse_until()        if $self->check( 'KEYWORD', 'until' );
        return $self->parse_for()          if $self->check( 'KEYWORD', 'for' ) || $self->check( 'KEYWORD', 'foreach' );
        return $self->parse_return()       if $self->check( 'KEYWORD', 'return' );
        return $self->parse_throw()        if $self->check( 'KEYWORD', 'throw' );
        return $self->parse_exit()         if $self->check( 'KEYWORD', 'exit' );
        return $self->parse_warn()         if $self->check( 'KEYWORD', 'warn' );
        return $self->parse_die()          if $self->check( 'KEYWORD', 'die' );
        return $self->parse_trycatch()     if $self->check( 'KEYWORD', 'try' );
        return $self->parse_lock()         if $self->check( 'KEYWORD', 'lock' )
            || $self->check( 'KEYWORD', 'read_lock' ) || $self->check( 'KEYWORD', 'write_lock' );
        return $self->parse_once()         if $self->check( 'KEYWORD', 'once' );
        return $self->parse_permit()       if $self->check( 'KEYWORD', 'permit' );
        return $self->parse_guard()        if $self->check( 'KEYWORD', 'guard' );
        return $self->parse_handoff()      if $self->check( 'KEYWORD', 'handoff' );
        return $self->parse_channel_scope() if $self->check( 'KEYWORD', 'channel' );
        return $self->parse_parallel()     if $self->check( 'KEYWORD', 'parallel' );
        return $self->parse_rendezvous()   if $self->check( 'KEYWORD', 'rendezvous' );
        return $self->parse_cancellation_scope() if $self->check( 'KEYWORD', 'cancellation' );
        return $self->parse_cancel()       if $self->check( 'KEYWORD', 'cancel' );
        return $self->parse_loop_control() if $self->check( 'KEYWORD', 'last' ) || $self->check( 'KEYWORD', 'next' );

        if ( $self->check( 'KEYWORD', 'say' ) || $self->check( 'KEYWORD', 'print' ) ) {
            return $self->parse_builtin_print();
        }
        if ( $self->check(';') ) {
            $self->advance();
            return undef;
        }
        return $self->parse_block() if $self->check('{');
        my $expr = $self->parse_expression(0);
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
            Carp::croak( "Unexpected bare identifier '" . $expr->name . "' at " . $self->_loc() . ' -- did you forget parentheses?' );
        }
        my $assign_tok = $self->peek();
        if ( $assign_tok && $assign_tok->{type} eq 'OP' && $ASSIGN_OPS{ $assign_tok->{value} } ) {
            $self->_assert_not_const_write( $expr, $assign_tok->{value}, $assign_tok );
            my $op_tok = $self->advance();
            my $rhs    = $self->parse_expression(0);
            my $assign
                = Brocken::Katsuro::AST::Stmt::Assign->new( $self->_pos_token($op_tok), target => $expr, expr => $rhs, op => $op_tok->{value} );
            return $self->_end_statement( $assign, "Expected ';' after assignment" );
        }
        return $self->_end_statement( $expr, q[Expected ';' after expression] );
    }

    # Perl compatibility headers. Historical source starts with `use 5.004;`, `use strict;`, or `use warnings;`, none
    # of which affect Brocken's lexical model. They are consumed and recorded instead of being rejected, so an old
    # header does not block compilation. `use feature '...'` keeps its existing feature-gating behaviour.
    method _parse_use() {
        my $use_tok = $self->advance();
        my $next    = $self->peek();

        if ( $next && ( $next->{type} eq 'VERSION' || $next->{type} eq 'NUM' || $next->{type} eq 'FLOAT' ) ) {
            my $version = $self->advance();
            $pragmas->{version} = $version->{value};
            $self->_semicolon("Expected ';' after use VERSION");
            return undef;
        }

        if ( $next && $next->{type} eq 'IDENT' && $next->{value} eq 'feature' ) {
            $self->advance();
            my $name_tok = $self->consume( 'STRING', undef, "Expected feature name string after 'use feature'" );
            $self->_semicolon("Expected ';' after use feature");
            $features->{ $name_tok->{value} } = 1;
            $pod6 = 1 if $name_tok->{value} eq 'pod6';
            return undef;
        }

        if ( $next && $next->{type} eq 'IDENT' && $next->{value} eq 'brocken::pod6' ) {
            $self->advance();
            $pragmas->{'brocken::pod6'} = 1;
            $pod6 = 1;
            if ( $self->_has_pod6_meta_suffix() ) {
                $self->_consume_pod6_meta_suffix();
                $pod6_meta = 1;
                $pragmas->{'brocken::pod6:meta'} = 1;
            }
            $self->_semicolon("Expected ';' after use brocken::pod6");
            return undef;
        }

        if ( $next && $next->{type} eq 'IDENT' && $NOOP_PRAGMAS{ $next->{value} } ) {
            my $pragma = $self->advance()->{value};
            $pragmas->{$pragma} = 1;
            $self->_semicolon("Expected ';' after use $pragma");
            return undef;
        }

        my $got = $next ? "$next->{type} '$next->{value}'" : 'EOF';
        Carp::croak(
            "Unsupported use form: expected VERSION, 'feature', 'strict', or 'warnings', got $got at " . $self->_loc($next)
        );
    }

    # The matching `no` forms are also no-ops, except `no feature '...'` which can turn a previously enabled Brocken
    # feature back off. This mirrors Perl's pragma scope without introducing dynamic lexical hints.
    method _parse_no() {
        my $no_tok = $self->advance();
        my $next   = $self->peek();

        if ( $next && $next->{type} eq 'IDENT' && $next->{value} eq 'feature' ) {
            $self->advance();
            my $name_tok = $self->consume( 'STRING', undef, "Expected feature name string after 'no feature'" );
            $self->_semicolon("Expected ';' after no feature");
            delete $features->{ $name_tok->{value} };
            $pod6 = 0 if $name_tok->{value} eq 'pod6';
            return undef;
        }

        if ( $next && $next->{type} eq 'IDENT' && $next->{value} eq 'brocken::pod6' ) {
            $self->advance();
            $pragmas->{'brocken::pod6'} = 0;
            $pod6 = 0;
            $pod6_meta = 0;
            if ( $self->_has_pod6_meta_suffix() ) {
                $self->_consume_pod6_meta_suffix();
                delete $pragmas->{'brocken::pod6:meta'};
            }
            $self->_semicolon("Expected ';' after no brocken::pod6");
            return undef;
        }

        if ( $next && $next->{type} eq 'IDENT' && $NOOP_PRAGMAS{ $next->{value} } ) {
            my $pragma = $self->advance()->{value};
            $pragmas->{$pragma} = 0;
            $self->_semicolon("Expected ';' after no $pragma");
            return undef;
        }

        my $got = $next ? "$next->{type} '$next->{value}'" : 'EOF';
        Carp::croak(
            "Unsupported no form: expected 'feature', 'strict', or 'warnings', got $got at " . $self->_loc($next)
        );
    }

    # Consume the `;` that ends a simple statement. Perl makes it optional on the last statement of a block, so its
    # absence is accepted when the next token closes the block (`}`) or ends the input (EOF). Anywhere else the `;` is
    # still required: without it the parser cannot tell where one statement ends and the next begins, so
    # `my $x = 1 return $x` stays an error, exactly as in Perl. A statement in the middle of a block therefore still
    # needs its semicolon -- only the last one, the one in front of `}` or EOF, may drop it.
    method _semicolon($what) {
        return if $self->check('}') || $self->check('EOF');
        $self->consume( ';', undef, $what );
        return;
    }

    # Finish a simple statement. Normally that is just consuming the `;`; but when a postfix `if`/`unless` modifier
    # follows (`return 0 if $cond;`, `next unless $skip;`) the statement becomes the body of a one-statement `if`.
    # `unless COND { BODY }` runs the body when COND is false, which is an `if` whose then-branch is empty and whose
    # else-branch is the statement. Only simple statements take a modifier -- a compound statement needs no `;`, so an
    # `if` after one is a new statement, not a modifier.
    #
    # Declarations are the exception to the wrapper shape. Wrapping a `my`/`state` declaration in a nested `if` block
    # would make its storage sound as though it only existed on the taken path, while Perl binds the name in the
    # enclosing scope and only makes the *initializer* conditional. The modifier is kept on the declaration node
    # instead, and the lowerer branches around the initializer while allocating the slot unconditionally.
    method _end_statement( $stmt, $what ) {
        if ( $self->check( 'KEYWORD', 'if' ) || $self->check( 'KEYWORD', 'unless' ) ) {
            my $modifier = $self->advance();
            $stmt->set_package($current_package);
            my $cond = $self->parse_expression(0);
            $self->_semicolon("Expected ';' after postfix $modifier->{value}");
            if (
                $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::ArrayDecl') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl')
            ) {
                $stmt->set_postfix( $modifier->{value} eq 'unless', $cond );
                return $stmt;
            }
            my $body = Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($modifier), statements => [$stmt] );
            if ( $modifier->{value} eq 'unless' ) {
                my $empty = Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($modifier), statements => [] );
                return Brocken::Katsuro::AST::Stmt::If->new( $self->_pos_token($modifier), cond => $cond, then => $empty, elsif => [],
                    else => $body );
            }
            return Brocken::Katsuro::AST::Stmt::If->new( $self->_pos_token($modifier), cond => $cond, then => $body, elsif => [], else => undef );
        }
        $self->_semicolon($what);
        return $stmt;
    }

    method parse_var_decl($keyword = 'my') {
        $self->advance();
        if ( $self->check('[') || $self->check('(') ) {
            Carp::croak("'$keyword' arrays and list declarations are not supported; use a scalar '$keyword \$x'")
                if $keyword eq 'state' || $keyword eq 'our' || $keyword eq 'local';
            return $self->check('[') ? $self->parse_array_decl() : $self->parse_list_var_decl();
        }
        my $type = 'Any';
        if ( $self->_has_type() ) {
            $type = $self->_consume_type();
        }
        if ( $keyword eq 'local' ) {
            my $next = $self->peek();
            my $spelling = $next->{type} eq 'SPECIAL' || $next->{type} eq 'VAR' ? $next->{value} : '';
            if ( length $spelling && Brocken::Katsuro::Special::special_status($spelling) ) {
                Carp::croak( "localizing special variable '$spelling' is not supported at " . $self->_loc($next) );
            }
        }
        my $var_token = $self->consume( 'VAR', undef, "Expected variable name after '$keyword'" );
        my $sigil     = substr( $var_token->{value}, 0, 1 );
        my $name      = substr( $var_token->{value}, 1 );
        Carp::croak("'$keyword' currently supports scalar variables only at " . $self->_loc())
            if ( $keyword eq 'state' || $keyword eq 'our' || $keyword eq 'local' ) && $sigil ne '$';
        Carp::croak( "Variable '$sigil$name' shadows a guarded state payload at " . $self->_loc($var_token) )
            if $guard_payload_names->{$name};
        $known_names->{$name} = 1;
        my $attrs   = $self->parse_attrs();
        my $init    = undef;
        my $init_op = '=';
        if ( $self->check( 'OP', '=' ) || $self->check( 'OP', '//=' ) || $self->check( 'OP', '||=' ) ) {
            $init_op = $self->advance()->{value};
            $init    = $self->parse_expression(0);
        }
        my $stmt = Brocken::Katsuro::AST::Stmt::VarDecl->new(
            $self->_pos_token($var_token),
            sigil      => $sigil,
            name       => $name,
            type       => $type,
            attrs      => $attrs,
            init       => $init,
            init_op    => $init_op,
            storage    => $keyword,
            state_slot => ( $keyword eq 'state' || $keyword eq 'our' ) ? $state_counter++ : undef
        );
        return $self->_end_statement( $stmt, "Expected ';' after variable declaration" );
    }

    # `const TYPE $NAME = EXPR;` is a compile-time alias, not storage. The initializer must fold to an
    # `Expr::Const`, after which every reference to `$NAME` parses directly as that constant and `lower_const` emits
    # the literal (a content-derived rodata label for strings). There is deliberately no runtime declaration node.
    method parse_const_decl() {
        $self->advance();
        my $type_tok = $self->peek();
        Carp::croak( 'A const declaration requires an explicit type at ' . $self->_loc($type_tok) )
            unless $self->_has_type();
        my $type = $self->_consume_type();
        my $var  = $self->consume( 'VAR', undef, "Expected scalar variable name after 'const $type'" );
        my $spelling = $var->{value};
        Carp::croak("'const' currently supports scalar variables only at " . $self->_loc($var))
            unless $spelling =~ /^\$/;
        $self->consume( 'OP', '=', "Expected '=' in const declaration" );
        my $init = $self->parse_expression(0);
        Carp::croak( 'Statement modifiers are not supported on const declarations at ' . $self->_loc() )
            if $self->check( 'KEYWORD', 'if' ) || $self->check( 'KEYWORD', 'unless' );
        $self->_semicolon("Expected ';' after const declaration");

        my $folded = $self->_fold_const_expr($init)
            or Carp::croak( "The initializer for const $spelling must be a compile-time constant at " . $self->_loc($var) );
        my $constant = $self->_coerce_const_type( $folded, $type, $spelling, $var );
        $constants->{$spelling} = $self->_const_clone( $constant, name => $spelling );
        return undef;
    }

    # The canonical node stored for a constant keeps the source spelling so an attempted write can be rejected even
    # though reads have become literals. Clone it per use so each reference carries its own source position.
    method _const_node_at( $const, $token, %overrides ) {
        return Brocken::Katsuro::AST::Expr::Const->new(
            $self->_pos_token($token),
            value => exists $overrides{value} ? $overrides{value} : $const->value,
            type  => exists $overrides{type}  ? $overrides{type}  : $const->type,
            name  => exists $overrides{name}  ? $overrides{name}  : $const->name,
        );
    }

    method _const_clone( $const, %overrides ) {
        return Brocken::Katsuro::AST::Expr::Const->new(
            file  => $const->file,
            line  => $const->line,
            col   => $const->col,
            value => exists $overrides{value} ? $overrides{value} : $const->value,
            type  => exists $overrides{type}  ? $overrides{type}  : $const->type,
            name  => exists $overrides{name}  ? $overrides{name}  : $const->name,
        );
    }

    method _lookup_constant($spelling) {
        return $constants->{$spelling} if exists $constants->{$spelling};
        if ( defined $current_package && length $current_package && $spelling =~ /^\$([^:].*)$/ ) {
            my $qualified = '$' . $current_package . '::' . $1;
            return $constants->{$qualified} if exists $constants->{$qualified};
        }
        return undef;
    }

    method _const_loc($node) {
        my $file = $node->file || $filename;
        return "$file line " . ( $node->line // 0 ) . ', col ' . ( $node->col // 0 );
    }

    method _const_is_numeric($const) {
        return $const->type =~ /^(?:Int|Float|Bool|bool|i1|i8|i16|i32|i64|i128|u8|u16|u32|u64|u128|f32|f64)$/ ? 1 : 0;
    }

    method _const_is_float($const) {
        return $const->type =~ /^(?:Float|f32|f64)$/ ? 1 : 0;
    }

    method _const_truthy($const) {
        return $const->value != 0 if $const->type ne 'String' && $self->_const_is_numeric($const);
        return length( $const->value ) && $const->value ne '0' if $const->type eq 'String';
        return $const->value ? 1 : 0;
    }

    method _const_string_value($const) {
        return '' . $const->value if $const->type eq 'String';
        return $self->_const_truthy($const) ? '1' : '0' if $const->type eq 'Bool' || $const->type eq 'bool';
        return '' . $const->value;
    }

    # Fold only expressions whose value is fixed by the source. Constants declared earlier in the unit participate, so
    # `const i64 $B = $A + 1;` is as fixed as a literal. Anything that would need runtime state returns undef and the
    # caller reports a targeted diagnostic.
    method _fold_const_expr($expr) {
        return undef unless $expr;
        my $prefix = 'Brocken::Katsuro::AST::Expr::';
        if ( $expr->isa( $prefix . 'Const' ) ) {
            return $self->_const_clone($expr);
        }
        if ( $expr->isa( $prefix . 'Paren' ) ) {
            return $self->_fold_const_expr( $expr->expr );
        }
        if ( $expr->isa( $prefix . 'Var' ) ) {
            return undef unless $expr->sigil eq '$';
            my $const = $self->_lookup_constant( '$' . $expr->name ) or return undef;
            return $self->_const_clone($const);
        }
        if ( $expr->isa( $prefix . 'UnOp' ) ) {
            my $operand = $self->_fold_const_expr( $expr->expr ) or return undef;
            my $op      = $expr->op;
            return $self->_const_clone( $operand, value => ( $self->_const_truthy($operand) ? 0 : 1 ), type => 'Bool' )
                if $op eq '!';
            return undef unless $self->_const_is_numeric($operand);
            return $self->_const_clone( $operand, value => -$operand->value ) if $op eq '-';
            return $self->_const_clone($operand) if $op eq '+';
            return undef;
        }
        return undef unless $expr->isa( $prefix . 'BinOp' );

        my $op = $expr->op;
        my $lhs = $self->_fold_const_expr( $expr->lhs ) or return undef;
        my $rhs = $self->_fold_const_expr( $expr->rhs ) or return undef;

        if ( $op eq '&&' || $op eq '||' || $op eq '//' ) {
            my $lhs_true = $self->_const_truthy($lhs);
            return $self->_const_clone( $op eq '&&' && !$lhs_true || $op eq '||' && $lhs_true ? $rhs : $lhs );
        }
        if ( $op eq '.' ) {
            return $self->_const_clone(
                $lhs,
                value => $self->_const_string_value($lhs) . $self->_const_string_value($rhs),
                type  => 'String'
            );
        }
        my %string_cmp = map { $_ => 1 } qw[eq ne lt gt le ge cmp];
        if ( $string_cmp{$op} ) {
            my $cmp = $self->_const_string_value($lhs) cmp $self->_const_string_value($rhs);
            my %value = ( eq => $cmp == 0, ne => $cmp != 0, lt => $cmp < 0, gt => $cmp > 0, le => $cmp <= 0, ge => $cmp >= 0 );
            return $self->_const_clone( $lhs, value => $op eq 'cmp' ? $cmp : ( $value{$op} ? 1 : 0 ), type => $op eq 'cmp' ? 'Int' : 'Bool' );
        }
        return undef unless $self->_const_is_numeric($lhs) && $self->_const_is_numeric($rhs);
        my $float = $self->_const_is_float($lhs) || $self->_const_is_float($rhs);
        my $result_type = $float ? 'Float' : 'Int';
        my ( $l, $r ) = ( $lhs->value, $rhs->value );
        if ( $op eq '/' || $op eq '%' ) {
            Carp::croak( 'Division by zero in const initializer at ' . $self->_const_loc($expr) ) if $r == 0;
            my $quotient = $l / $r;
            return $self->_const_clone( $lhs, value => $op eq '%' ? $l - int($quotient) * $r : $quotient, type => $result_type )
                if $float;
            my $truncated = int($quotient);
            return $self->_const_clone( $lhs, value => $op eq '%' ? $l - $truncated * $r : $truncated, type => $result_type );
        }
        my %value = (
            '+'  => sub { $l + $r },             '-'  => sub { $l - $r },
            '*'  => sub { $l * $r },             '&'  => sub { $l & $r },
            '|'  => sub { $l | $r },             '^'  => sub { $l ^ $r },
            '<<' => sub { $l << $r },            '>>' => sub { $l >> $r },
            '==' => sub { $l == $r },            '!=' => sub { $l != $r },
            '<'  => sub { $l < $r },             '>'  => sub { $l > $r },
            '<=' => sub { $l <= $r },            '>=' => sub { $l >= $r },
            '<=>' => sub { $l <=> $r },
        );
        return undef unless $value{$op};
        my $is_compare = $op =~ /^(?:==|!=|<|>|<=|>=)$/ ? 1 : 0;
        return $self->_const_clone(
            $lhs,
            value => $value{$op}->(),
            type  => $is_compare ? 'Bool' : ( $op eq '<=>' ? 'Int' : $result_type )
        );
    }

    method _coerce_const_type( $const, $type, $spelling, $token ) {
        if ( $type eq 'Any' || $type eq 'ptr' || $type eq 'chan' || $type eq 'thread' || $type eq 'shared'
            || $type eq 'mutex' || $type eq 'condvar' || $type eq 'rwlock' || $type eq 'barrier'
            || $type eq 'once' || $type eq 'semaphore'
            || $type =~ /^Atomic<(?:i64|u64|bool|ptr)>$/ ) {
            Carp::croak( "const $spelling cannot hold a raw $type value at " . $self->_loc($token) );
        }
        if ( $type eq 'String' ) {
            Carp::croak( "The initializer for const $spelling must be a string at " . $self->_loc($token) )
                unless $const->type eq 'String';
            return $self->_const_clone( $const, type => $type );
        }
        Carp::croak( "The initializer for const $spelling must be numeric at " . $self->_loc($token) )
            unless $self->_const_is_numeric($const);
        if ( $type eq 'Bool' || $type eq 'bool' || $type eq 'i1' ) {
            return $self->_const_clone( $const, value => ( $self->_const_truthy($const) ? 1 : 0 ), type => $type );
        }
        if ( $type eq 'Float' || $type eq 'f32' || $type eq 'f64' ) {
            return $self->_const_clone( $const, value => 0 + $const->value, type => $type );
        }
        if ( $type =~ /^(?:Int|int|i(?:8|16|32|64|128)|u(?:8|16|32|64|128))$/ ) {
            my $value = ref( $const->value ) ? $const->value : int( $const->value );
            return $self->_const_clone( $const, value => $value, type => $type );
        }
        Carp::croak( "Unsupported const type '$type' at " . $self->_loc($token) );
    }

    # Report a write through a folded constant before the lowerer can mistake it for an undeclared variable. The
    # source spelling rides on the constant node precisely so this diagnostic can name what the programmer wrote.
    method _assert_not_const_write( $expr, $what, $token = undef ) {
        return unless $expr && $expr->isa('Brocken::Katsuro::AST::Expr::Const') && defined $expr->name;
        Carp::croak(
            "Cannot modify compile-time constant '" . $expr->name . "' with $what at " . $self->_loc($token)
        );
    }

    # my ($a, $b) = expr
    method parse_list_var_decl() {
        $self->consume('(');
        my @targets;
        until ( $self->check(')') || $self->check('EOF') ) {
            if (@targets) {
                last if $self->check(')');
                $self->consume(',');
            }
            my $type = 'Any';
            if ( $self->_has_type() ) {
                $type = $self->_consume_type();
            }
            my $var_token = $self->consume( 'VAR', undef, "Expected variable name" );
            my $sigil     = substr( $var_token->{value}, 0, 1 );
            my $name      = substr( $var_token->{value}, 1 );
            push @targets, { sigil => $sigil, name => $name, type => $type };
        }
        $self->consume(')');
        my $expr = undef;
        if ( $self->check( 'OP', '=' ) ) {
            $self->advance();
            $expr = $self->parse_expression(0);
        }
        my $stmt = Brocken::Katsuro::AST::Stmt::ListVarDecl->new( $self->_pos_token(), targets => \@targets, expr => $expr );
        return $self->_end_statement( $stmt, "Expected ';' after list variable declaration" );
    }

    method parse_array_decl() {
        $self->consume('[');
        my $elem_type = 'Any';
        if ( $self->_has_type() ) {
            $elem_type = $self->_consume_type();
        }
        my $size_expr = undef;
        if ( $self->check(';') ) {
            $self->advance();
            $size_expr = $self->parse_expression(0);
        }
        $self->consume(']');
        my $var_token = $self->consume( 'VAR', undef, "Expected array variable name" );
        my $sigil     = substr( $var_token->{value}, 0, 1 );
        my $name      = substr( $var_token->{value}, 1 );
        my $init      = undef;
        if ( $self->check( 'OP', '=' ) ) {
            $self->advance();
            $init = $self->parse_expression(0);
        }
        my $stmt = Brocken::Katsuro::AST::Stmt::ArrayDecl->new(
            $self->_pos_token($var_token),
            name      => $name,
            elem_type => $elem_type,
            size_expr => $size_expr,
            init      => $init
        );
        return $self->_end_statement( $stmt, "Expected ';' after array declaration" );
    }

    # `unless` is `if` with a negated condition. Keeping one parser for both means `elsif`/`else` clauses keep their
    # normal meaning and the inversion is visible in the AST as an ordinary `!` expression for the lowerer.
    method parse_if($unless = 0) {
        my $if_token = $self->advance();
        $self->consume('(');
        my $cond = $self->parse_expression(0);
        $self->consume(')');
        $cond = Brocken::Katsuro::AST::Expr::UnOp->new( $self->_pos_token($if_token), op => '!', expr => $cond ) if $unless;
        my $then = $self->parse_block();
        my @elsif;
        my $else = undef;
        while ( $self->check( 'KEYWORD', 'elsif' ) ) {
            $self->advance();
            $self->consume('(');
            my $e_cond = $self->parse_expression(0);
            $self->consume(')');
            my $e_body = $self->parse_block();
            push @elsif, [ $e_cond, $e_body ];
        }
        if ( $self->check( 'KEYWORD', 'else' ) ) {
            $self->advance();
            $else = $self->parse_block();
        }
        return Brocken::Katsuro::AST::Stmt::If->new( $self->_pos_token($if_token), cond => $cond, then => $then, elsif => \@elsif, else => $else );
    }

    method parse_unless() {
        return $self->parse_if(1);
    }

    # `until` is likewise `while` with a negated condition. The lexer already reserves the word; this closes the gap
    # between the keyword table and the statement parser for another common Perl v5.4x control-flow form.
    method parse_while($until = 0) {
        my $while_token = $self->advance();
        $self->consume('(');
        my $cond = $self->parse_expression(0);
        $self->consume(')');
        $cond = Brocken::Katsuro::AST::Expr::UnOp->new( $self->_pos_token($while_token), op => '!', expr => $cond ) if $until;
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::While->new( $self->_pos_token($while_token), cond => $cond, body => $body );
    }

    method parse_until() {
        return $self->parse_while(1);
    }

    # Perl-style list iteration:
    #
    #   for my $x (LIST) { ... }         one element per pass
    #   for my ($k, $v) (LIST) { ... }   one *stride* of elements per pass, bound left to right
    #   for (LIST) { ... }               the implicit form: `$_` is the loop variable
    #
    # `LIST` is a parenthesized comma-separated expression list, evaluated once to a tag-7 list. A single element is
    # kept as the list-producing expression itself (so `(@a)` and `(builtin::indexed(@a))` pass through unchanged);
    # several make an `Expr::List`. Without `my` the loop binds the special `$_` (spec 2.3), so the body reads the
    # current element as an ordinary variable; the explicit `my` form is otherwise unchanged.
    method parse_for() {
        my $for_token = $self->advance();    # 'for' or 'foreach'
        my @targets;
        if ( $self->check( 'KEYWORD', 'my' ) ) {
            $self->advance();
            if ( $self->check('(') ) {
                $self->consume('(');
                until ( $self->check(')') || $self->check('EOF') ) {
                    if (@targets) {
                        last if $self->check(')');
                        $self->consume(',');
                    }
                    push @targets, $self->parse_for_target();
                }
                $self->consume(')');
            }
            else {
                push @targets, $self->parse_for_target();
            }
        }
        else {
            push @targets, { sigil => '$', name => '_', type => 'Any' };
        }
        $self->consume( '(', undef, "Expected '(' before the '$for_token->{value}' list" );
        my @elements;
        until ( $self->check(')') || $self->check('EOF') ) {
            if (@elements) {
                last if $self->check(')');
                $self->consume(',');
            }
            my $element = $self->parse_expression(0);

            # `0 .. N` in the loop list is the induction-loop form (spec 4.5). `..` carries no binding power, so
            # parse_expression stops in front of it; consume it here rather than give the operator precedence, which
            # would let it appear anywhere. A range is only meaningful as the whole list, so a comma-separated mix is
            # rejected below instead of becoming an Expr::Range the lowerer would meet outside a `for` header.
            if ( $self->check( 'OP', '..' ) ) {
                my $range_token = $self->advance();
                my $to          = $self->parse_expression(0);
                Carp::croak( "a range must be the whole '$for_token->{value}' list at " . $self->_loc($range_token) ) if @elements;
                $element = Brocken::Katsuro::AST::Expr::Range->new( $self->_pos_token($range_token), from => $element, to => $to );
            }
            push @elements, $element;
        }
        $self->consume(')');
        if ( @elements > 1 && grep { $_->isa('Brocken::Katsuro::AST::Expr::Range') } @elements ) {
            Carp::croak( "a range must be the whole '$for_token->{value}' list at " . $self->_loc($for_token) );
        }
        my $expr;
        if    ( @elements == 0 ) { $expr = undef; }
        elsif ( @elements == 1 ) { $expr = $elements[0]; }
        else {
            $expr = Brocken::Katsuro::AST::Expr::List->new( $self->_pos_token($for_token), elements => \@elements );
        }
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::For->new( $self->_pos_token($for_token), targets => \@targets, expr => $expr, body => $body );
    }

    # One `for`/`foreach` loop variable: an optional type then a variable. Shares the target shape `parse_list_var_decl`
    # produces so the lowerer can bind them with the same code.
    method parse_for_target() {
        my $type = 'Any';
        if ( $self->_has_type() ) {
            $type = $self->_consume_type();
        }
        my $var_token = $self->consume( 'VAR', undef, 'Expected a loop variable' );
        return { sigil => substr( $var_token->{value}, 0, 1 ), name => substr( $var_token->{value}, 1 ), type => $type };
    }

    method parse_return() {
        my $ret_token = $self->advance();
        my $expr      = undef;

        # A bare `return` may be followed by `;`, the end of the block, or a postfix `if`/`unless` modifier
        # (`return if $x`); in all of those there is no expression to parse.
        unless ( $self->check(';') ||
            $self->check('}')               ||
            $self->check('EOF')             ||
            $self->check( 'KEYWORD', 'if' ) ||
            $self->check( 'KEYWORD', 'unless' ) ) {

            # `return ()` is the explicit empty list -- the way a `void` sub spells "hand back nothing". Without this
            # the `()` would fall through to the parenthesised-expression path and fold to `Const Int 0`, making the sub
            # look like it returns an integer. Consume both tokens and leave no expression, exactly like a bare
            # `return`, so the function's declared or inferred return type governs what is handed back.
            if ( $self->check('(') && ( $tokens->[ $pos + 1 ] // {} )->{type} eq ')' ) {
                $self->advance();
                $self->advance();
            }
            else {
                $expr = $self->parse_expression(0);
                if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
                    $expr = Brocken::Katsuro::AST::Expr::List->new( $self->_pos_token($ret_token), elements => [ $expr->expr ] );
                }
            }
        }
        return $self->_end_statement( Brocken::Katsuro::AST::Stmt::Return->new( $self->_pos_token($ret_token), expr => $expr ),
            "Expected ';' after return" );
    }

    method parse_throw() {
        my $throw_token = $self->advance();
        my $expr        = $self->parse_expression(0);
        return $self->_end_statement( Brocken::Katsuro::AST::Stmt::Throw->new( $self->_pos_token($throw_token), expr => $expr ),
            "Expected ';' after throw" );
    }

    # `exit;`, `exit(EXPR);`, or `exit EXPR;` -- terminate the process with the given status (0 when omitted). The
    # status is optional so the bare form, the Perl-style parenthesized form, and the paren-less list-operator form all
    # parse. The paren-less form is guarded like `return`: a `;`, the end of the block, EOF, or a postfix `if`/`unless`
    # modifier means there is no status, so `exit if $bad;` stays a bare exit. A postfix modifier (`exit 1 if $bad;`) is
    # handled by `_end_statement`.
    method parse_exit() {
        my $exit_token = $self->advance();
        my $code       = undef;

        # A bare `exit` may be followed by `;`, the end of the block, or a postfix `if`/`unless` modifier
        # (`exit if $bad`); in all of those there is no status to parse.
        unless ( $self->check(';') ||
            $self->check('}')               ||
            $self->check('EOF')             ||
            $self->check( 'KEYWORD', 'if' ) ||
            $self->check( 'KEYWORD', 'unless' ) ) {

            # `exit()` is the explicit empty status -- the same as a bare `exit`. Without this the `()` would fall
            # through to the parenthesised-expression path and fold to `Const Int 0`.
            if ( $self->check('(') && ( $tokens->[ $pos + 1 ] // {} )->{type} eq ')' ) {
                $self->advance();
                $self->advance();
            }
            else {
                $code = $self->parse_expression(0);

                # `exit(EXPR)` is the Perl-style spelling of `exit EXPR`; a top-level parenthesised expression is
                # unwrapped so both spellings produce the same AST, and so `exit (A) ? B : C` parses as `exit A ? B : C`.
                if ( $code->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
                    $code = $code->expr;
                }
            }
        }
        return $self->_end_statement( Brocken::Katsuro::AST::Stmt::Exit->new( $self->_pos_token($exit_token), code => $code ),
            "Expected ';' after exit" );
    }

    # `warn`/`die` take an optional message list: `warn;`, `warn "x";`, `warn "a", "b";`, `warn("a", "b");`. A postfix
    # `if`/`unless` modifier (`die "no" unless $ok;`) is applied by `_end_statement`, so a bare `if`/`unless` also ends
    # the list. The comma is not an operator (precedence 0), so `parse_expression` stops at one.
    method _parse_diagnostic_args() {
        my @args;
        if ( $self->check('(') ) {
            $self->advance();
            unless ( $self->check(')') ) {
                push @args, $self->parse_expression(0);
                while ( $self->check(',') ) {
                    $self->advance();
                    last if $self->check(')');
                    push @args, $self->parse_expression(0);
                }
            }
            $self->consume(')');
            return @args;
        }
        return @args
            if $self->check(';')            ||
            $self->check('}')               ||
            $self->check('EOF')             ||
            $self->check( 'KEYWORD', 'if' ) ||
            $self->check( 'KEYWORD', 'unless' );
        push @args, $self->parse_expression(0);
        while ( $self->check(',') ) {
            $self->advance();
            push @args, $self->parse_expression(0);
        }
        return @args;
    }

    method parse_warn() {
        my $tok  = $self->advance();
        my @args = $self->_parse_diagnostic_args();
        return $self->_end_statement( Brocken::Katsuro::AST::Stmt::Warn->new( $self->_pos_token($tok), args => \@args ), "Expected ';' after warn" );
    }

    method parse_die() {
        my $tok  = $self->advance();
        my @args = $self->_parse_diagnostic_args();
        return $self->_end_statement( Brocken::Katsuro::AST::Stmt::Die->new( $self->_pos_token($tok), args => \@args ), "Expected ';' after die" );
    }

    method parse_trycatch() {
        my $try_token    = $self->advance();
        my $try_body     = $self->parse_block();
        my $catch_var    = undef;
        my $catch_body   = undef;
        my $finally_body = undef;
        if ( $self->check( 'KEYWORD', 'catch' ) ) {
            $self->advance();
            if ( $self->check('(') ) {
                $self->consume('(');
                my $var_tok = $self->consume( 'VAR', undef, "Expected variable name in catch" );
                $catch_var = $var_tok->{value};
                $self->consume(')');
            }
            $catch_body = $self->parse_block();
        }
        if ( $self->check( 'KEYWORD', 'finally' ) ) {
            $self->advance();
            $finally_body = $self->parse_block();
        }
        Carp::croak( "Expected 'catch' or 'finally' after try block at " . $self->_loc() ) unless defined $catch_body || defined $finally_body;
        return Brocken::Katsuro::AST::Stmt::TryCatch->new(
            $self->_pos_token($try_token),
            try_body     => $try_body,
            catch_var    => $catch_var,
            catch_body   => $catch_body,
            finally_body => $finally_body
        );
    }

    # `lock ($mu)`, `read_lock ($rw)`, and `write_lock ($rw)` are the scoped forms of the acquire/release pairs. They
    # are statements rather than compound expressions so cleanup on return/throw remains a property of the protected
    # block, not of a value. One AST node carries a mode so the existing walkers need no duplication.
    method parse_lock() {
        my $lock_token = $self->advance();
        my $keyword = $lock_token->{value};
        my $mode = $keyword eq 'read_lock' ? 'read' : $keyword eq 'write_lock' ? 'write' : 'mutex';
        Carp::croak( "$keyword requires use feature 'brocken_shared_threads' at " . $self->_loc($lock_token) )
            unless $features->{'brocken_shared_threads'};
        $self->consume('(');
        my $expr = $self->parse_expression(0);
        $self->consume(')');
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::Lock->new(
            $self->_pos_token($lock_token),
            mode => $mode,
            expr => $expr,
            body => $body
        );
    }

    # `once ($o) { ... }` runs its body only in the thread that claims initialization. The lowerer turns the claim token
    # into a hidden local, wraps the body in a hidden try/catch/finally, and publishes success or failure to every
    # waiter. `permit ($sem) { ... }` is the scoped form of wait/post, so a permit is returned on every exit path.
    method parse_once() {
        my $token = $self->advance();
        Carp::croak( "once requires use feature 'brocken_shared_threads' at " . $self->_loc($token) )
            unless $features->{'brocken_shared_threads'};
        $self->consume('(');
        my $expr = $self->parse_expression(0);
        $self->consume(')');
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::Once->new(
            $self->_pos_token($token),
            expr => $expr,
            body => $body
        );
    }

    method parse_permit() {
        my $token = $self->advance();
        Carp::croak( "permit requires use feature 'brocken_shared_threads' at " . $self->_loc($token) )
            unless $features->{'brocken_shared_threads'};
        $self->consume('(');
        my $expr = $self->parse_expression(0);
        $self->consume(')');
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::Permit->new(
            $self->_pos_token($token),
            expr => $expr,
            body => $body
        );
    }

    # `guard (i64 $state = 0) { ... }` is safe-tier state sugar. It creates a hidden mutex, acquires it with the
    # existing `lock` node, and declares the typed payload as the first statement in the protected block. The payload
    # name is therefore out of scope on exit, while the existing lock cleanup runs on return, loop exit, and throw.
    method parse_guard() {
        my $token = $self->advance();
        $self->consume('(');
        my $type_token = $self->peek();
        Carp::croak( "guard requires an explicit scalar type at " . $self->_loc($type_token) )
            unless $self->_has_type();
        my $type = $self->_consume_type();
        Carp::croak( "guard supports only immediate scalar types at " . $self->_loc($type_token) )
            unless $GUARD_TYPES{$type};

        my $var_token = $self->peek();
        my $var       = $self->consume( 'VAR', undef, 'Expected scalar variable name in guard' );
        my $sigil     = substr( $var->{value}, 0, 1 );
        my $name      = substr( $var->{value}, 1 );
        Carp::croak( "guard expects a scalar variable at " . $self->_loc($var) )
            unless $sigil eq '$';
        Carp::croak( "guard payload '\$$name' shadows an existing lexical at " . $self->_loc($var) )
            if $known_names->{$name} || grep( { $_ eq $name } $guarded_names->@* );
        $guard_payload_names->{$name} = 1;

        $self->consume( 'OP', '=', "Expected '=' initializer in guard" );
        my $init = $self->parse_expression(0);
        $self->consume(')');

        # The payload is a lexical binding of its own block. Track it at parse time because the lowerer keeps a flat
        # symbol table for plain lexical slots; without this guard a read after the block would still name the stale
        # alloca instead of being rejected.
        push $guarded_names->@*, $name;
        my $body = eval { $self->parse_block() };
        my $parse_error = $@;
        pop $guarded_names->@*;
        die $parse_error if $parse_error;

        return $self->_build_guard_block( $token, $var_token, $type, $name, $init, $body );
    }

    # Shared constructor for `guard` and the per-worker guards generated by `handoff`. Only the generated internals
    # opt into the shared-thread gate; raw spellings in user code still need their own `use feature`.
    method _build_guard_block($token, $var_token, $type, $name, $init, $body) {
        $features->{'brocken_shared_threads'} = 1;

        my $id     = $safe_scope_counter++;
        my $handle = '__bkn_guard_lock_' . $id;
        my $handle_expr = $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $handle
            )
        );
        my $lock_decl = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($token),
                sigil => '$', name => $handle, type => 'mutex',
                init  => $self->_stamp_generated(
                    Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($token), name => 'mutex_create', args => []
                    )
                )
            )
        );
        my $state_decl = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($var_token),
                sigil => '$', name => $name, type => $type, init => $init
            )
        );
        unshift $body->statements->@*, $state_decl;
        $body = $self->_stamp_generated($body);

        my $lock = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Lock->new(
                $self->_pos_token($token), mode => 'mutex', expr => $handle_expr, body => $body
            )
        );
        return $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => [ $lock_decl, $lock ]
            )
        );
    }

    # `handoff (N, TYPE $name = EXPR) { ... }` is safe-tier cross-worker state transfer. The initializer is evaluated
    # once in the parent under a hidden guard, copied through an ordinary deep-copy channel into N share-nothing
    # isolate workers, and bound to `$name` as a lexical owned by each worker. Isolates deliberately drop every
    # shared capability bit, so the mutex stays with the parent that performs the copies; the worker body receives
    # only its private value. N is a positive literal and defaults to one. Joins and the channel close live in a hidden
    # finally, so a worker cannot outlive the scope and no raw handle is exposed to the user.
    method parse_handoff() {
        my $token = $self->advance();
        Carp::croak( "handoff cannot observe a cancellation scope because isolates are share-nothing at "
            . $self->_loc($token) )
            if @$cancellation_names;
        $self->consume('(');

        my $count_token = $self->peek();
        my $count = 1;
        if ( $count_token->{type} eq 'NUM'
            && ( $self->peek_at(1) // {} )->{type} eq ',' ) {
            $count_token = $self->advance();
            $self->consume(',');
            Carp::croak( "handoff expects a positive integer literal group size at " . $self->_loc($count_token) )
                unless 0 + $count_token->{value} > 0;
            $count = 0 + $count_token->{value};
            Carp::croak( "handoff count must not exceed 64 at " . $self->_loc($count_token) ) if $count > 64;
        }
        my $count_ast = Brocken::Katsuro::AST::Expr::Const->new(
            $self->_pos_token($count_token), value => $count, type => 'Int'
        );

        my $type_token = $self->peek();
        Carp::croak( "handoff requires an explicit scalar type at " . $self->_loc($type_token) )
            unless $self->_has_type();
        my $type = $self->_consume_type();
        Carp::croak( "handoff supports only immediate scalar types at " . $self->_loc($type_token) )
            unless $GUARD_TYPES{$type};

        my $var_token = $self->peek();
        my $var       = $self->consume( 'VAR', undef, 'Expected scalar variable name in handoff' );
        my $sigil     = substr( $var->{value}, 0, 1 );
        my $name      = substr( $var->{value}, 1 );
        Carp::croak( "handoff expects a scalar variable at " . $self->_loc($var) )
            unless $sigil eq '$';
        Carp::croak( "handoff payload '\$$name' shadows an existing lexical at " . $self->_loc($var) )
            if $known_names->{$name} || grep( { $_ eq $name } $guarded_names->@* );
        $guard_payload_names->{$name} = 1;

        $self->consume( 'OP', '=', "Expected '=' initializer in handoff" );
        my $init = $self->parse_expression(0);
        $self->consume(')');

        push $guarded_names->@*, $name;
        $handoff_body_depth++;
        my $body = eval { $self->parse_block() };
        my $parse_error = $@;
        $handoff_body_depth--;
        pop $guarded_names->@*;
        die $parse_error if $parse_error;

        my $id     = $safe_scope_counter++;
        my $chan   = '__bkn_handoff_chan_'   . $id;
        my $seed   = '__bkn_handoff_seed_'   . $id;
        my $worker = '__bkn_handoff_worker_' . $id;
        my $recv   = '__bkn_handoff_recv_'   . $id;

        my $chan_var = $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $chan
            )
        );
        my $seed_var = $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $seed
            )
        );
        my @sends;
        for ( 1 .. $count ) {
            push @sends, $self->_stamp_generated(
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token),
                    name => 'chan_send',
                    args => [ $chan_var, $seed_var ]
                )
            );
        }
        my $send_block = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => \@sends
            )
        );
        # The seed is parent-owned state. Guard it while copies are made, then release the mutex before any worker runs.
        my $seed_guard = $self->_build_guard_block( $token, $var_token, $type, $seed, $init, $send_block );

        # Each isolate owns the value it receives. The source name is lexical to the worker body; there is no mutex in
        # the worker because isolates deliberately run without any shared capability bit.
        my $recv_decl = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($token),
                sigil => '$', name => $recv, type => $type,
                init  => $self->_stamp_generated(
                    Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($token), name => 'chan_recv', args => [ $chan_var ]
                    )
                )
            )
        );
        my $recv_var = $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $recv
            )
        );
        my $payload_decl = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($var_token),
                sigil => '$', name => $name, type => $type, init => $recv_var
            )
        );
        unshift $body->statements->@*, $recv_decl, $payload_decl;
        push $body->statements->@*, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Return->new(
                $self->_pos_token($token),
                expr => Brocken::Katsuro::AST::Expr::Const->new(
                    $self->_pos_token($token), value => 0, type => 'Int'
                )
            )
        );
        my $worker_body = $self->_stamp_generated($body);
        push @$generated_decls, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::SubDecl->new(
                $self->_pos_token($token),
                name        => $worker,
                params      => [ { type => 'chan', sigil => '$', name => $chan, default => undef } ],
                return_type => 'i64',
                body        => $worker_body
            )
        );

        my @statements = (
            $self->_stamp_generated(
                Brocken::Katsuro::AST::Stmt::VarDecl->new(
                    $self->_pos_token($token),
                    sigil => '$', name => $chan, type => 'chan',
                    init  => $self->_stamp_generated(
                        Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                            $self->_pos_token($token), name => 'chan_create', args => [$count_ast]
                        )
                    )
                )
            ),
            $seed_guard
        );

        my @cleanup;
        for my $i ( 0 .. $count - 1 ) {
            my $handle = '__bkn_handoff_isolate_' . $id . '_' . $i;
            push @statements, $self->_stamp_generated(
                Brocken::Katsuro::AST::Stmt::VarDecl->new(
                    $self->_pos_token($token),
                    sigil => '$', name => $handle, type => 'i64',
                    init  => $self->_stamp_generated(
                        Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                            $self->_pos_token($token),
                            name => 'isolate_create',
                            args => [
                                Brocken::Katsuro::AST::Expr::Ident->new(
                                    $self->_pos_token($token), name => $worker
                                ),
                                $chan_var
                            ]
                        )
                    )
                )
            );
            push @cleanup, $self->_stamp_generated(
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token),
                    name => 'isolate_join',
                    args => [ $self->_stamp_generated(
                        Brocken::Katsuro::AST::Expr::Var->new(
                            $self->_pos_token($token), sigil => '$', name => $handle
                        )
                    ) ]
                )
            );
        }
        push @cleanup, $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                $self->_pos_token($token), name => 'chan_close', args => [$chan_var]
            )
        );
        push @statements, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::TryCatch->new(
                $self->_pos_token($token),
                try_body     => Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($token), statements => [] ),
                catch_var    => undef,
                catch_body   => undef,
                finally_body => $self->_stamp_generated(
                    Brocken::Katsuro::AST::Stmt::Block->new(
                        $self->_pos_token($token), statements => \@cleanup
                    )
                )
            )
        );

        $features->{'brocken_shared_threads'} = 1;
        return $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => \@statements
            )
        );
    }

    # Safe-tier scopes are parser sugar over the existing intrinsic surface. Generated nodes do not pass through
    # parse_statement, so stamp them with the package in force at the source location just as real statements are.
    method _stamp_generated($node) {
        $node->set_package($current_package)
            if defined $current_package && $node->isa('Brocken::Katsuro::AST::Node');
        return $node;
    }

    # `channel ($c) { ... }` closes a channel handle on every exit path. The handle is copied into a hidden local
    # before the body runs, so a reassignment inside the body cannot make the finally close the wrong channel. The
    # close is installed in a hidden finally, matching the cleanup shape used by `lock`, so an early `return`,
    # `last`/`next`, or exception cannot leak the handle.
    method parse_channel_scope() {
        my $token = $self->advance();
        $self->consume('(');
        my $handle_token = $self->peek();
        my $handle = $self->parse_expression(0);
        $self->consume(')');
        Carp::croak( "channel expects a simple scalar handle at " . $self->_loc($handle_token) )
            unless $handle->isa('Brocken::Katsuro::AST::Expr::Var') && $handle->sigil eq '$';

        my $id      = $safe_scope_counter++;
        my $guarded = '__bkn_channel_scope_' . $id;
        my $body    = $self->parse_block();
        my $snapshot = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($token),
                sigil => '$', name => $guarded, type => 'chan', init => $handle
            )
        );
        my $guarded_var = Brocken::Katsuro::AST::Expr::Var->new(
            $self->_pos_token($token), sigil => '$', name => $guarded
        );
        my $close = $self->_stamp_generated(
            Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                $self->_pos_token($token), name => 'chan_close', args => [$guarded_var]
            )
        );
        my $finally = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => [$close]
            )
        );
        my $scope = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::TryCatch->new(
                $self->_pos_token($token),
                try_body     => $body,
                catch_var    => undef,
                catch_body   => undef,
                finally_body => $finally
            )
        );
        return $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => [ $snapshot, $scope ]
            )
        );
    }

    # `parallel (N) { ... }` is the safe collective scope. It creates one barrier, spawns N static workers that all
    # execute the block, and joins every handle in a hidden finally. `rendezvous()` inside the block waits on the
    # implicit barrier, so membership is derived from N instead of being passed to `barrier_create` by hand. The worker
    # body is a generated top-level sub with the barrier as its only parameter; it cannot silently close over parent
    # heap state. The raw thread/barrier intrinsics remain available only under `brocken_shared_threads`.
    method parse_parallel() {
        my $token = $self->advance();
        $self->consume('(');
        my $count_token = $self->peek();
        my $count_ast = $self->parse_expression(0);
        $self->consume(')');
        Carp::croak( "parallel expects a positive integer literal count at " . $self->_loc($count_token) )
            unless $count_ast->isa('Brocken::Katsuro::AST::Expr::Const')
                && $count_ast->type eq 'Int'
                && 0 + $count_ast->value > 0;
        my $count = 0 + $count_ast->value;
        Carp::croak( "parallel count must not exceed 64 at " . $self->_loc($count_token) ) if $count > 64;

        my $id      = $safe_scope_counter++;
        my $bar     = '__bkn_parallel_barrier_' . $id;
        my $worker  = '__bkn_parallel_worker_'  . $id;
        my $cancel_name = @$cancellation_names ? $cancellation_names->[-1] : undef;
        my $previous = $rendezvous_handle;
        $rendezvous_handle = $bar;
        my $body = $self->parse_block();
        $rendezvous_handle = $previous;

        my @worker_body;
        if ( defined $cancel_name ) {
            my $cancel_var = Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $cancel_name
            );
            push @worker_body, $self->_stamp_generated(
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token), name => '__cancel_scope_enter', args => [$cancel_var]
                )
            );
        }
        push @worker_body, $body->statements->@*;
        if ( defined $cancel_name ) {
            push @worker_body, $self->_stamp_generated(
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token), name => '__cancel_scope_leave', args => []
                )
            );
        }
        push @worker_body, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Return->new(
                $self->_pos_token($token),
                expr => Brocken::Katsuro::AST::Expr::Const->new(
                    $self->_pos_token($token), value => 0, type => 'Int'
                )
            )
        );
        my @worker_params = ( { type => 'barrier', sigil => '$', name => $bar, default => undef } );
        push @worker_params, { type => 'Atomic<i64>', sigil => '$', name => $cancel_name, default => undef }
            if defined $cancel_name;
        push @$generated_decls, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::SubDecl->new(
                $self->_pos_token($token),
                name        => $worker,
                params      => \@worker_params,
                return_type => 'i64',
                body        => Brocken::Katsuro::AST::Stmt::Block->new(
                    $self->_pos_token($token), statements => \@worker_body
                )
            )
        );

        my $barrier_var = Brocken::Katsuro::AST::Expr::Var->new(
            $self->_pos_token($token), sigil => '$', name => $bar
        );
        my @statements = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($token),
                sigil => '$', name => $bar, type => 'barrier',
                init  => Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token), name => 'barrier_create', args => [$count_ast]
                )
            )
        );

        my @joins;
        for my $i ( 0 .. $count - 1 ) {
            my $name = '__bkn_parallel_thread_' . $id . '_' . $i;
            my @create_args = (
                Brocken::Katsuro::AST::Expr::Ident->new( $self->_pos_token($token), name => $worker ),
                $barrier_var
            );
            push @create_args, Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $cancel_name
            ) if defined $cancel_name;
            push @statements, $self->_stamp_generated(
                Brocken::Katsuro::AST::Stmt::VarDecl->new(
                    $self->_pos_token($token),
                    sigil => '$', name => $name, type => 'thread',
                    init  => Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($token),
                        name => 'thread_create',
                        args => \@create_args
                    )
                )
            );
            push @joins, $self->_stamp_generated(
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    $self->_pos_token($token),
                    name => 'thread_join',
                    args => [ Brocken::Katsuro::AST::Expr::Var->new(
                        $self->_pos_token($token), sigil => '$', name => $name
                    ) ]
                )
            );
        }

        my $finally = Brocken::Katsuro::AST::Stmt::Block->new(
            $self->_pos_token($token), statements => \@joins
        );
        push @statements, $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::TryCatch->new(
                $self->_pos_token($token),
                try_body     => Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($token), statements => [] ),
                catch_var    => undef,
                catch_body   => undef,
                finally_body => $self->_stamp_generated($finally)
            )
        );

        # The safe construct opts its generated intrinsics into the shared-thread source gate. Programmers still need
        # the gate for raw thread/mutex/condvar/rwlock/barrier calls; `parallel` itself does not expose those handles.
        $features->{'brocken_shared_threads'} = 1;
        return $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($token), statements => \@statements
            )
        );
    }

    # `rendezvous()` is only meaningful inside the worker body of a `parallel` scope. It lowers directly to a wait on
    # the generated barrier handle; there is no user-supplied participant count to drift out of sync with the group.
    method parse_rendezvous() {
        my $token = $self->advance();
        Carp::croak( "rendezvous requires a parallel scope at " . $self->_loc($token) )
            unless defined $rendezvous_handle;
        $self->consume('(');
        $self->consume(')');
        my $wait = Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
            $self->_pos_token($token),
            name => 'barrier_wait',
            args => [ Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($token), sigil => '$', name => $rendezvous_handle
            ) ]
        );
        return $self->_end_statement( $wait, "Expected ';' after rendezvous" );
    }

    # `cancellation ($token) { ... }` creates one shared atomic token and makes loop back-edges, calls, channel
    # operations, and thread creation observe it. The token is a typed Atomic<i64> local so it can travel as an ordinary
    # typed argument into the shared workers generated by `parallel`; isolates are share-nothing and reject nesting.
    method parse_cancellation_scope() {
        my $keyword = $self->advance();
        $self->consume('(');
        my $name_token = $self->consume( 'VAR', undef, "cancellation expects a scalar token name" );
        my $sigil = substr( $name_token->{value}, 0, 1 );
        my $name  = substr( $name_token->{value}, 1 );
        Carp::croak( "cancellation expects a scalar token name at " . $self->_loc($name_token) )
            unless $sigil eq '$';
        Carp::croak( "cancellation cannot run in a handoff isolate because isolates are share-nothing at "
            . $self->_loc($keyword) )
            if $handoff_body_depth;
        Carp::croak( "cancellation token '$name' shadows a guarded state payload at " . $self->_loc($name_token) )
            if $guard_payload_names->{$name};
        Carp::croak( "cancellation token '$name' shadows an existing lexical at " . $self->_loc($name_token) )
            if $known_names->{$name};
        $self->consume(')');
        $known_names->{$name} = 1;
        push $cancellation_names->@*, $name;
        my $body = $self->parse_block();
        pop $cancellation_names->@*;

        my $var = Brocken::Katsuro::AST::Expr::Var->new(
            $self->_pos_token($name_token), sigil => '$', name => $name
        );
        my $decl = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::VarDecl->new(
                $self->_pos_token($name_token),
                sigil => '$', name => $name, type => 'Atomic<i64>',
                init  => $self->_stamp_generated(
                    Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($keyword), name => '__cancel_token_create', args => []
                    )
                )
            )
        );
        my $enter = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($keyword),
                statements => [ $self->_stamp_generated(
                    Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($keyword), name => '__cancel_scope_enter', args => [$var]
                    )
                ) ]
            )
        );
        my $leave = $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($keyword),
                statements => [ $self->_stamp_generated(
                    Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                        $self->_pos_token($keyword), name => '__cancel_scope_leave', args => []
                    )
                ) ]
            )
        );

        $features->{'brocken_shared_threads'} = 1;
        return $self->_stamp_generated(
            Brocken::Katsuro::AST::Stmt::Block->new(
                $self->_pos_token($keyword),
                statements => [ $decl, $enter, $body, $leave ]
            )
        );
    }

    # `cancel()` requests the innermost active token. An explicit `cancel($token)` is accepted only for a name
    # introduced by an enclosing cancellation scope, so a programmer cannot turn an arbitrary pointer into a token.
    method parse_cancel() {
        my $keyword = $self->advance();
        $self->consume('(');
        my $name;
        if ( $self->check(')') ) {
            Carp::croak( "cancel requires an active cancellation scope at " . $self->_loc($keyword) )
                unless @$cancellation_names;
            $name = $cancellation_names->[-1];
        }
        else {
            my $arg = $self->parse_expression(0);
            Carp::croak( "cancel expects a cancellation token variable at " . $self->_loc($keyword) )
                unless $arg->isa('Brocken::Katsuro::AST::Expr::Var') && $arg->sigil eq '$';
            $name = $arg->name;
            Carp::croak( "cancel token '\$$name' is not an active cancellation scope at " . $self->_loc($keyword) )
                unless grep { $_ eq $name } $cancellation_names->@*;
        }
        $self->consume(')');
        my $call = Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
            $self->_pos_token($keyword),
            name => '__cancel_request',
            args => [ Brocken::Katsuro::AST::Expr::Var->new(
                $self->_pos_token($keyword), sigil => '$', name => $name
            ) ]
        );
        return $self->_end_statement( $self->_stamp_generated($call), "Expected ';' after cancel" );
    }

    # Parse (expr, expr, ...) as a list expression
    method parse_paren_list_expr() {
        $self->consume('(');
        my @elements;
        until ( $self->check(')') || $self->check('EOF') ) {
            if (@elements) {
                last if $self->check(')');
                $self->consume(',');
            }
            push @elements, $self->parse_expression(0);
        }
        $self->consume(')');
        return Brocken::Katsuro::AST::Expr::List->new( $self->_pos_token(), elements => \@elements );
    }

    method parse_want($token) {
        $self->consume('(');
        my $context;
        if ( $self->check('STRING') ) {
            $context = $self->advance()->{value};
            Carp::croak( "want() context must be 'list', 'scalar', or 'void' at " . $self->_loc($token) )
                unless $context eq 'list' || $context eq 'scalar' || $context eq 'void';
        }
        elsif ( $self->check('KEYWORD') || $self->check('IDENT') ) {
            $context = $self->advance()->{value};
        }
        else {
            Carp::croak( "want() expects a type name or context string at " . $self->_loc($token) );
        }
        $self->consume(')');
        return Brocken::Katsuro::AST::Expr::Want->new( $self->_pos_token($token), context => $context );
    }

    # Bare `caller(...)` is Perl spelling for `builtin::caller(...)`. Parentheses are required so a bareword call
    # cannot swallow a following postfix modifier or list expression.
    method parse_caller($token) {
        Carp::croak( "caller requires parentheses at " . $self->_loc($token) ) unless $self->check('(');
        $self->advance();
        my @args = $self->parse_call_args_after_paren()->@*;
        return Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
            $self->_pos_token($token),
            name => 'builtin::caller',
            args => \@args,
        );
    }

    # `open`/`close`/`readline`/`eof` are source-level builtins that compile to opaque I/O descriptors. They remain
    # plain identifiers in the lexer; recognising them here avoids breaking barewords elsewhere. Parenthesised and
    # list-operator forms both produce Expr::Call, which the lowerer dispatches on func_name.
    method parse_builtin_io( $name, $token ) {
        my @args;
        if ( $self->check('(') ) {
            $self->advance();
            @args = $self->parse_call_args_after_paren()->@*;
        }
        else {
            @args = $self->parse_parenless_args()->@*;
        }
        return Brocken::Katsuro::AST::Expr::Call->new(
            $self->_pos_token($token),
            func_name  => $name,
            args       => \@args,
            builtin_io => 1,
        );
    }

    # Perl's diamond read operator. `<$fh>` and `<STDIN>` are syntax, so they always lower to the readline builtin even
    # when the source also declares `sub readline`. `<>` defaults to STDIN. Only the simple variable and standard-handle
    # spellings are accepted here; a longer expression before `>` stays an ordinary comparison rather than being
    # silently reinterpreted.
    method parse_readline_operator($token) {
        my $handle;
        my $handle_expr;
        my $next = $self->peek();
        if ( $next && $next->{type} eq 'OP' && $next->{value} eq '>' ) {
            $handle = 'STDIN';
        }
        elsif ( $next && $next->{type} eq 'VAR' ) {
            $self->advance();
            $handle_expr = $self->_variable_node_from_spelling( $next->{value}, $next );
        }
        elsif ( $next && $next->{type} eq 'IDENT' ) {
            $self->advance();
            $handle = $next->{value};
        }
        else {
            Carp::croak( "Expected a handle or '>' after '<' at " . $self->_loc($next) );
        }
        $self->consume( 'OP', '>', "Expected '>' after input handle at " . $self->_loc() );

        return Brocken::Katsuro::AST::Expr::Call->new(
            $self->_pos_token($token),
            func_name    => 'readline',
            args         => [],
            handle       => $handle,
            handle_expr  => $handle_expr,
            builtin_io   => 1,
        );
    }

    method parse_builtin_print() {
        my $tok  = $self->advance();
        my $name = $tok->{value};

        # Perl's indirect-object form selects an output handle before the list: `print STDERR "oops"`. Only the two
        # standard output streams are recognised in the first Brocken I/O slice. A parenthesised argument list after
        # the handle is still parsed normally, so `print STDOUT("x")` selects STDOUT and prints `x`.
        my $handle;
        my $handle_expr;
        if ( !$self->check('(') ) {
            if ( $self->check('IDENT') ) {
                my $candidate = $self->peek();
                if ( $candidate->{value} =~ /^(?:STDOUT|STDERR|STDIN)$/ ) {
                    $self->advance();
                    Carp::croak( "Brocken I/O: STDIN is not an output handle at " . $self->_loc($candidate) )
                        if $candidate->{value} eq 'STDIN';
                    $handle = $candidate->{value};
                }
            }
            elsif ( $self->check('VAR') && $self->_starts_argument( $self->peek_at(1) ) ) {
                # Brocken I/O filehandles are opaque `ptr` values returned by `open`. `print $fh ...` selects one
                # without disturbing the existing bareword STDOUT/STDERR path. A lone `say $e` (or a comma after the
                # variable) keeps the Perl reading: the variable is data, not a handle.
                my $candidate = $self->peek();
                $self->advance();
                $handle_expr = $self->_variable_node_from_spelling( $candidate->{value}, $candidate );
            }
        }

        # `say`/`print` take either the parenthesised form or a bare list that runs to the end of the statement:
        # `say 'hi', 'there'`. The bare form is the same list-operator parsing a paren-less sub call uses.
        my $args;
        if ( $self->check('(') ) {
            $self->advance();
            $args = $self->parse_call_args_after_paren();
        }
        else {
            $args = $self->parse_parenless_args;
        }
        return $self->_end_statement(
            Brocken::Katsuro::AST::Expr::Call->new(
                $self->_pos_token($tok),
                func_name    => $name,
                args         => $args,
                handle       => $handle,
                handle_expr  => $handle_expr,
            ),
            "Expected ';' after $name()"
        );
    }

    method parse_block() {
        my $brace_token = $self->consume('{');
        my @stmts;
        until ( $self->check('}') || $self->check('EOF') ) {
            my $stmt = $self->parse_statement();
            push @stmts, $stmt if defined $stmt;
        }
        $self->consume('}');
        return Brocken::Katsuro::AST::Stmt::Block->new( $self->_pos_token($brace_token), statements => \@stmts );
    }

    # Parse an optional return annotation following a signature. Brocken uses the attribute form
    # ':returns(Type)' exclusively; the old '-> Type' spelling has been removed (TODO 3, spec 7.4).
    method parse_return_annotation() {
        return undef unless $self->check( 'OP', ':' );
        $self->advance();    # ':'
        my $attr = $self->consume( 'IDENT', undef, "Expected attribute name after ':'" );
        Carp::croak( "Unknown sub/method attribute ':" . $attr->{value} . "' at line $attr->{line}, col $attr->{col}" )
            unless $attr->{value} eq 'returns';
        $self->consume('(');
        my @types = ( $self->_parse_type_name("Expected type in ':returns(...)'") );
        while ( $self->check(',') ) {
            $self->advance();
            push @types, $self->_parse_type_name("Expected type in ':returns(...)'");
        }
        $self->consume(')');
        return @types == 1 ? $types[0] : \@types;
    }

    # Named subs also accept `:affix(library, symbol)`, an Affix-style declaration that binds the sub to a foreign
    # symbol. `library` is `libc()`, `libm()`, or a string literal; `symbol` defaults to the sub's own name. Keeping
    # this separate from `parse_attrs` avoids widening the class/field/variable attribute grammar.
    method parse_affix_annotation() {
        $self->advance();    # ':'
        my $attr = $self->consume( 'IDENT', 'affix', "Expected 'affix' attribute name" );
        $self->consume( '(', undef, "Expected '(' after ':affix'" );

        my $library_token = $self->peek();
        my $library;
        if ( $library_token && $library_token->{type} eq 'IDENT' && $library_token->{value} =~ /\A(?:libc|libm)\z/ ) {
            $self->advance();
            $self->consume( '(', undef, "Expected '(' after ':affix($library_token->{value})'" );
            $self->consume( ')', undef, "Expected ')' after ':affix($library_token->{value})'" );
            $library = $library_token->{value};
        }
        elsif ( $library_token && $library_token->{type} eq 'STRING' ) {
            $library = $self->advance()->{value};
        }
        else {
            Carp::croak( "Expected a library helper or string literal in ':affix(...)' at " . $self->_loc($library_token) );
        }

        my $symbol;
        if ( $self->check(',') ) {
            $self->advance();
            my $symbol_token = $self->peek();
            Carp::croak( "Expected a symbol name in ':affix(...)' at " . $self->_loc($symbol_token) )
                unless $symbol_token && ( $symbol_token->{type} eq 'STRING' || $symbol_token->{type} eq 'IDENT' );
            $symbol = $self->advance()->{value};
            if ( $self->check(',') ) {
                my $extra = $self->peek();
                Carp::croak( "Too many arguments in ':affix(...)' at " . $self->_loc($extra) );
            }
        }
        $self->consume( ')', undef, "Expected ')' after ':affix(...)'" );

        return {
            name    => 'affix',
            arg     => $symbol,
            library => $library,
            line    => $attr->{line},
            col     => $attr->{col}
        };
    }

    # Parse all named-sub annotations after the signature. `:returns` keeps its original parser and diagnostic; the
    # loop only adds `:affix`, so an anonymous sub, method, or role requirement still rejects any other attribute.
    method parse_sub_attributes() {
        my ( $return_type, @attrs );
        while ( $self->check( 'OP', ':' ) ) {
            my $next = $self->peek_at(1);
            if ( $next && $next->{type} eq 'IDENT' && $next->{value} eq 'affix' ) {
                push @attrs, $self->parse_affix_annotation();
            }
            else {
                my $parsed = $self->parse_return_annotation();
                Carp::croak( "Duplicate ':returns' annotation at " . $self->_loc($next) ) if defined $return_type;
                $return_type = $parsed;
            }
        }
        return ( $return_type, \@attrs );
    }

    method _parse_type_name($msg) {
        return $self->_consume_type($msg) if $self->_has_type();
        return $self->consume( 'IDENT', undef, $msg )->{value};
    }

    # A parenthesised parameter list, shared by named and anonymous subs. Each entry is
    # `{ type, sigil, name, default, named, ref }`; the type defaults to `Any` when omitted. The second return value
    # says whether the parentheses were present: a `sub` written without them (`sub f { ... }`) is variadic and binds
    # its arguments to `@_`, while `sub f() { ... }` declares a (zero-length) fixed parameter list.
    #
    # A leading `:` marks a named parameter (`:i64 $port = 8080`): a call site may fill it with a trailing fat-comma
    # pair (`port => 9000`) instead of by position. Named parameters must follow the positional ones, so a positional
    # argument always has an unambiguous slot. They are rejected in an anonymous sub, whose call site is an indirect
    # call that has no signature to match names against.
    #
    # A trailing `:ref_scalar(T)`, `:ref_array(T)`/`:ref_array(T, N)`, or `:ref_hash` annotates a `ptr` parameter with
    # the shape of the reference it holds, so postderef can interpret it inside the callee.
    method _parse_params( $allow_named = 1 ) {
        return ( [], 0 ) unless $self->check('(');
        $self->consume('(');
        my @params;
        my $seen_named = 0;
        until ( $self->check(')') || $self->check('EOF') ) {
            if (@params) {
                $self->consume(',');
                last if $self->check(')');
            }
            my $named = 0;
            if ( $self->check( 'OP', ':' ) ) {
                my $colon = $self->advance();
                Carp::croak( "Named parameters are only supported in sub and method signatures at " . $self->_loc($colon) )
                    unless $allow_named;
                $named = 1;
            }
            Carp::croak( "A positional parameter cannot follow a named one at " . $self->_loc( $self->peek() ) )
                if $seen_named && !$named;
            $seen_named ||= $named;
            my $ptype = 'Any';
            if ( $self->_has_type() ) {
                $ptype = $self->_consume_type();
            }
            my $var_token = $self->consume( 'VAR', undef, "Expected parameter variable" );
            my $psigil    = substr( $var_token->{value}, 0, 1 );
            my $pname     = substr( $var_token->{value}, 1 );
            Carp::croak( "Parameter '$psigil$pname' shadows a guarded state payload at " . $self->_loc($var_token) )
                if $guard_payload_names->{$pname};
            $known_names->{$pname} = 1;
            my $default   = undef;
            if ( $self->check( 'OP', '=' ) ) {
                $self->advance();
                $default = $self->parse_expression( PREC_ASSIGN - 1 );
            }
            my $ref = undef;
            if ( $self->check( 'OP', ':' ) && $self->_peek_ref_param_annotation() ) {
                $self->advance();    # ':'
                $ref = $self->_parse_ref_param_annotation();
            }
            push @params, { type => $ptype, sigil => $psigil, name => $pname, default => $default, named => $named, ref => $ref };
        }
        $self->consume(')');
        return ( \@params, 1 );
    }

    method _peek_ref_param_annotation() {
        my $tok = $tokens->[ $pos + 1 ] // return 0;
        return 0 unless $tok->{type} eq 'IDENT';
        return $tok->{value} eq 'ref_scalar' || $tok->{value} eq 'ref_array' || $tok->{value} eq 'ref_hash';
    }

    method _parse_ref_param_annotation() {
        my $kind = $self->consume( 'IDENT', undef, "Expected reference parameter annotation" )->{value};
        if ( $kind eq 'ref_hash' ) {
            return { sigil => '%' };
        }
        $self->consume('(');
        my $elem = $self->_parse_type_name("Expected element type in ':$kind(...)'");
        my $count = undef;
        if ( $kind eq 'ref_array' && $self->check(',') ) {
            $self->advance();
            my $count_tok = $self->consume( 'NUM', undef, "Expected array count in ':ref_array(...)'" );
            $count = $count_tok->{value} + 0;
        }
        $self->consume(')');
        if ( $kind eq 'ref_scalar' ) {
            return { sigil => '$', type => $elem };
        }
        if ( $kind eq 'ref_array' ) {
            return { sigil => '@', elem_type => $elem, count => $count };
        }
        Carp::croak("Unknown reference parameter annotation ':$kind'");
    }

    # `sub (params) :returns(T) { body }` in expression position. The closure pre-pass later hoists the body into a
    # synthesized top-level sub and fills in `hidden_name`/`captures`; the parser only records the surface syntax.
    method parse_anon_sub($sub_token) {
        my ( $params, undef ) = $self->_parse_params(0);
        my $return_type = $self->parse_return_annotation();
        if ( ref $return_type ) {
            my $t = $self->peek();
            Carp::croak("Tuple returns are only supported on named subs and methods at line $t->{line}, col $t->{col}");
        }
        my $body        = $self->parse_block();
        return Brocken::Katsuro::AST::Expr::AnonSub->new(
            $self->_pos_token($sub_token),
            params      => $params,
            return_type => $return_type,
            body        => $body,
            package     => $current_package
        );
    }

    # === Sub declarations ===
    method _peek_sub_name_token() {
        my $token = $self->peek() // return undef;
        return $token if $token->{type} eq 'IDENT';
        return $token if $token->{type} eq 'KEYWORD' && $TYPE_KEYWORDS{ $token->{value} };
        return undef;
    }

    method parse_sub_decl() {
        my $sub_token  = $self->advance();
        my $name_token = $self->_peek_sub_name_token();
        Carp::croak( "Expected subroutine name after 'sub' at " . $self->_loc() ) unless $name_token;
        $self->advance();
        my ( $params, $has_parens ) = $self->_parse_params();
        my ( $return_type, $attrs ) = $self->parse_sub_attributes();

        # `sub f();` is a prototype: the signature is declared but no body exists, so the SubDecl is flagged and the
        # definition that follows supplies it. A flagged prototype is never lowered to a definition of its own.
        if ( $self->check(';') ) {
            $self->advance();
            return Brocken::Katsuro::AST::Stmt::SubDecl->new(
                $self->_pos_token($sub_token),
                name        => $name_token->{value},
                params      => $params,
                return_type => $return_type,
                body        => Brocken::Katsuro::AST::Stmt::Block->new( statements => [] ),
                package     => $current_package,
                attrs       => $attrs,
                prototype   => 1,
                variadic    => $has_parens ? 0 : 1
            );
        }
        my $body = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::SubDecl->new(
            $self->_pos_token($sub_token),
            name        => $name_token->{value},
            params      => $params,
            return_type => $return_type,
            body        => $body,
            package     => $current_package,
            attrs       => $attrs,
            variadic    => $has_parens ? 0 : 1
        );
    }

    # Class declarations
    # `:attr` / `:attr(arg)` records, shared by class declarations and fields. `arg` is undef for a plain `:reader`.
    method parse_attrs() {
        my @attrs;
        while ( $self->check( 'OP', ':' ) ) {
            $self->advance();
            my $attr_token = $self->consume( 'IDENT', undef, "Expected attribute name after ':'" );
            my $arg        = undef;
            if ( $self->check('(') ) {
                $self->advance();
                my $arg_token = $self->consume( 'IDENT', undef, "Expected attribute argument after '('" );
                $arg = $arg_token->{value};
                $self->consume( ')', undef, "Expected ')' after attribute argument" );
            }
            push @attrs, { name => $attr_token->{value}, arg => $arg };
        }
        return \@attrs;
    }

    method parse_class_decl() {
        my $class_token = $self->advance();
        my $name_token  = $self->consume( 'IDENT', undef, "Expected class name after 'class'" );

        # `class NAME VERSION :ATTRS { ... }`. VERSION is the same literal `package NAME VERSION` takes; the
        # attribute list is shared with fields (`:isa(Base)` today).
        my $version;
        if ( $self->check('VERSION') || $self->check('FLOAT') || $self->check('NUM') ) {
            $version = $self->advance()->{value};
        }
        my $attrs = $self->parse_attrs();

        # `class NAME;` is a forward declaration: it registers the name, version and attributes but carries no body.
        # A later block for the same name replaces it.
        if ( $self->check(';') ) {
            $self->advance();
            return Brocken::Katsuro::AST::Stmt::ClassDecl->new(
                $self->_pos_token($class_token),
                name    => $name_token->{value},
                version => $version,
                attrs   => $attrs,
                package => $current_package
            );
        }
        $self->consume('{');
        my @adjoins;
        my @fields;
        my @methods;
        my @adjusts;
        my @destroys;
        until ( $self->check('}') || $self->check('EOF') ) {
            if ( $self->check('POD') || $self->check('DATA') ) {
                $self->_collect_pod_token( $self->advance() );
            }
            elsif ( $self->check( 'KEYWORD', 'field' ) ) {
                push @fields, $self->_attach_pod( $self->parse_field_decl(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'method' ) ) {
                push @methods, $self->_attach_pod( $self->parse_method_decl(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'adjoin' ) ) {
                push @adjoins, $self->_attach_pod( $self->parse_adjoin(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'ADJUST' ) ) {
                my $adjust_tok = $self->advance();
                push @adjusts, Brocken::Katsuro::AST::Stmt::Adjust->new( $self->_pos_token($adjust_tok), body => $self->parse_block() );
            }
            elsif ( $self->check( 'KEYWORD', 'DESTROY' ) ) {
                my $destroy_tok = $self->advance();
                push @destroys, Brocken::Katsuro::AST::Stmt::Adjust->new( $self->_pos_token($destroy_tok), body => $self->parse_block() );
            }
            else {
                my $t = $self->peek();
                Carp::croak(
                    "Expected 'field', 'method', 'adjoin', 'ADJUST', or 'DESTROY' in class body, got $t->{type} '$t->{value}' at line $t->{line}, col $t->{col}"
                );
            }
        }
        $self->consume('}');
        return Brocken::Katsuro::AST::Stmt::ClassDecl->new(
            $self->_pos_token($class_token),
            name     => $name_token->{value},
            version  => $version,
            attrs    => $attrs,
            adjoins  => \@adjoins,
            fields   => \@fields,
            methods  => \@methods,
            adjusts  => \@adjusts,
            destroys => \@destroys,
            package  => $current_package
        );
    }

    # A role is a fragment of fields, methods, and method requirements. The lowerer copies those members into each
    # class that writes `adjoin RoleName;`, so no role symbol, class id, or vtable entry is ever emitted. A bare
    # `role NAME;` is a forward declaration, matching the class statement form.
    method parse_role_decl() {
        my $role_token = $self->advance();
        my $name_token = $self->consume( 'IDENT', undef, "Expected role name after 'role'" );

        my $version;
        if ( $self->check('VERSION') || $self->check('FLOAT') || $self->check('NUM') ) {
            $version = $self->advance()->{value};
        }
        my $attrs = $self->parse_attrs();

        if ( $self->check(';') ) {
            $self->advance();
            return Brocken::Katsuro::AST::Stmt::RoleDecl->new(
                $self->_pos_token($role_token),
                name    => $name_token->{value},
                version => $version,
                attrs   => $attrs,
                package => $current_package
            );
        }

        $self->consume('{');
        my @adjoins;
        my @fields;
        my @methods;
        my @requires;
        until ( $self->check('}') || $self->check('EOF') ) {
            if ( $self->check('POD') || $self->check('DATA') ) {
                $self->_collect_pod_token( $self->advance() );
            }
            elsif ( $self->check( 'KEYWORD', 'field' ) ) {
                push @fields, $self->_attach_pod( $self->parse_field_decl(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'method' ) ) {
                push @methods, $self->_attach_pod( $self->parse_method_decl(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'requires' ) ) {
                push @requires, $self->_attach_pod( $self->parse_requires_decl(), $name_token->{value} );
            }
            elsif ( $self->check( 'KEYWORD', 'adjoin' ) ) {
                push @adjoins, $self->parse_adjoin();
            }
            else {
                my $t = $self->peek();
                Carp::croak(
                    "Expected 'field', 'method', 'requires', or 'adjoin' in role body, got $t->{type} '$t->{value}' at line $t->{line}, col $t->{col}"
                );
            }
        }
        $self->consume('}');

        # A role member keeps the package it was written in. The lowerer flattens role members into a consuming class
        # only when both declarations share that package, so the stamp identifies the namespace its bodies resolve in.
        $_->set_package($current_package) for @adjoins, @fields, @methods, @requires;

        return Brocken::Katsuro::AST::Stmt::RoleDecl->new(
            $self->_pos_token($role_token),
            name     => $name_token->{value},
            version  => $version,
            attrs    => $attrs,
            adjoins  => \@adjoins,
            fields   => \@fields,
            methods  => \@methods,
            requires => \@requires,
            package  => $current_package
        );
    }

    method parse_requires_decl() {
        my $req_token = $self->advance();    # consume 'requires'
        my $name_token = $self->consume( 'IDENT', undef, "Expected method name after 'requires'" );
        my ( $params, $has_parens ) = $self->_parse_params();
        my $return_type = $self->parse_return_annotation();
        Carp::croak( 'A role requirement cannot have a tuple return at ' . $self->_loc($req_token) ) if ref $return_type;
        $self->_semicolon("Expected ';' after 'requires $name_token->{value}'");
        return Brocken::Katsuro::AST::Stmt::RequiresDecl->new(
            $self->_pos_token($req_token),
            name          => $name_token->{value},
            params        => $params,
            return_type   => $return_type,
            has_signature => ( $has_parens || defined($return_type) ) ? 1 : 0
        );
    }

    method parse_adjoin() {
        my $adjoin_tok = $self->advance();    # consume 'adjoin'
        my $name_token = $self->consume( 'IDENT', undef, "Expected role name after 'adjoin'" );
        $self->_semicolon("Expected ';' after 'adjoin $name_token->{value}'");
        return Brocken::Katsuro::AST::Stmt::Adjoin->new(
            $self->_pos_token($adjoin_tok),
            name    => $name_token->{value},
            package => $current_package
        );
    }

    method parse_field_decl() {
        my $field_tok = $self->advance();    # consume 'field'

        # Array/hash fields get two shapes beyond the scalar `field T $name`:
        #
        #   field [T; N] $name   -- N elements stored inline in the object
        #   field T @name        -- one pointer slot holding an array's element base
        #   field T %name        -- one pointer slot holding hash data
        #
        # The sigil in the variable token decides which of the latter two is meant; a `[` type is always inline.
        if ( $self->check('[') ) {
            $self->advance();
            my $elem = 'Any';
            $elem = $self->_consume_type() if $self->_has_type();
            $self->consume( ';', undef, "Expected ';' between element type and size in inline array field" );
            my $size = $self->parse_expression(0);
            $self->consume( ']', undef, "Expected ']' after inline array field type" );
            my $fvar_token = $self->consume( 'VAR', undef, "Expected field name" );
            my $fname      = substr( $fvar_token->{value}, 1 );
            return $self->_finish_field_decl(
                $field_tok,
                type      => $elem,
                name      => $fname,
                sigil     => substr( $fvar_token->{value}, 0, 1 ),
                kind      => 'array',
                elem_type => $elem,
                size_expr => $size,
                inline    => 1
            );
        }
        my $ft = $self->peek();
        Carp::croak("Expected field type, got $ft->{type} '$ft->{value}' at line $ft->{line}, col $ft->{col}") unless $self->_has_type();
        my $ftype      = $self->_consume_type();
        my $fvar_token = $self->consume( 'VAR', undef, "Expected field name" );
        my $fname      = substr( $fvar_token->{value}, 1 );
        my $sigil      = substr( $fvar_token->{value}, 0, 1 );
        my $kind       = $sigil eq '@' ? 'array' : $sigil eq '%' ? 'hash' : 'scalar';
        return $self->_finish_field_decl(
            $field_tok,
            type      => $ftype,
            name      => $fname,
            sigil     => $sigil,
            kind      => $kind,
            elem_type => $kind eq 'array' ? $ftype : undef,
            inline    => 0
        );
    }

    method _finish_field_decl( $field_tok, %args ) {
        my $attrs      = $self->parse_attrs();
        my $default    = undef;
        my $default_op = undef;
        if ( $self->check( 'OP', '=' ) || $self->check( 'OP', '//=' ) || $self->check( 'OP', '||=' ) ) {
            $default_op = $self->advance()->{value};
            $default    = $self->parse_expression(0);
        }
        $self->_semicolon(undef);
        return Brocken::Katsuro::AST::Stmt::FieldDecl->new(
            $self->_pos_token($field_tok),
            type       => $args{type},
            name       => $args{name},
            sigil      => $args{sigil},
            kind       => $args{kind},
            elem_type  => $args{elem_type},
            size_expr  => $args{size_expr},
            inline     => $args{inline},
            attrs      => $attrs,
            default    => $default,
            default_op => $default_op
        );
    }

    method parse_method_decl() {
        my $method_tok = $self->advance();                                                          # consume 'method'
        my $name_token = $self->consume( 'IDENT', undef, "Expected method name after 'method'" );
        my ( $params, $has_parens ) = $self->_parse_params();
        my $return_type = $self->parse_return_annotation();
        my $body        = $self->parse_block();
        return Brocken::Katsuro::AST::Stmt::MethodDecl->new(
            $self->_pos_token($method_tok),
            name        => $name_token->{value},
            params      => $params,
            return_type => $return_type,
            body        => $body,
            variadic    => $has_parens ? 0 : 1
        );
    }

    method parse_loop_control() {
        my $tok  = $self->advance();
        my $stmt = $tok->{value} eq 'last' ? Brocken::Katsuro::AST::Stmt::Break->new( $self->_pos_token($tok) ) :
            Brocken::Katsuro::AST::Stmt::Continue->new( $self->_pos_token($tok) );
        return $self->_end_statement( $stmt, "Expected ';' after '$tok->{value}'" );
    }

    # Whether the token at the cursor can begin an expression operand. Used to tell an omitted operand (a bare
    # `shift`/`pop`, or the empty parens of `shift()`) apart from a real one: a terminator or end of input means the
    # operand was left out. An open `(` is only consumed before this test, so a `)` here closes the operator's own
    # parenthesised form.
    method _starts_operand($paren) {
        my $t = $self->peek();
        return 0 unless $t;
        return 0 if $t->{type} eq ';' || $t->{type} eq ')' || $t->{type} eq ',' || $t->{type} eq '}' || $t->{type} eq ']';
        return 1;
    }

    # `push @a, LIST` / `pop @a` / `shift @a` / `unshift @a, LIST` / `splice @a, OFFSET, LENGTH, LIST`, in both the bare
    # and the parenthesised Perl spelling (`push(@a, 1)`). The array operand is parsed as an ordinary expression, so a
    # field array (`$o->xs`) parses as well; the lowerer decides which operand shapes it can actually mutate. push,
    # unshift and splice take a trailing comma-separated argument list; splice interprets it positionally (offset,
    # optional length, then the inserted values), so the parser just collects the expressions.
    method parse_array_op($token) {
        my $op    = $token->{value};
        my $paren = $self->check('(');
        $self->advance() if $paren;

        # `shift`/`pop` with no operand act on `@_`, the running sub's argument array (spec 2.3). The operand is
        # omitted when the next token cannot begin one -- a terminator like `;`, `)`, `,`, `}`, or end of input -- so
        # `shift;`, `shift)`, `f(shift, 1)` and `shift()` all resolve to the implicit `@_`. The lowerer rejects `@_`
        # outside a variadic sub, so an implicit shift there is a clear diagnostic rather than a stray operand.
        my $array;
        if ( ( $op eq 'shift' || $op eq 'pop' ) && !$self->_starts_operand($paren) ) {
            $array = Brocken::Katsuro::AST::Expr::Var->new( $self->_pos_token($token), sigil => '@', name => '_' );
        }
        else {
            $array = $self->parse_expression(PREC_UNARY);
        }
        my @args;
        if ( $op eq 'push' || $op eq 'unshift' || $op eq 'splice' ) {
            while ( $self->check(',') ) {
                $self->advance();
                push @args, $self->parse_expression(0);
            }
        }
        $self->consume(')') if $paren;
        return Brocken::Katsuro::AST::Expr::ArrayOp->new( $self->_pos_token($token), op => $op, array => $array, args => \@args );
    }

    # `map { BODY } LIST`, `grep { BODY } LIST` and `sort { BODY } LIST`. The block is wrapped in an anonymous sub, so
    # the existing closure machinery hoists it, captures whatever the body closes over, and lowers the block to a
    # callable value; LIST is the growable array the helper walks. `map`/`grep` bind the block's single parameter to
    # `$_`, the element; `sort` binds its two parameters to `$a` and `$b`, the pair being compared. Those names are only
    # meaningful inside the block, which is why the parameters are synthesized here rather than left as ordinary
    # variables (outside a `sort` block `$a`/`$b` are ordinary names, exactly as in Perl).
    method parse_list_op($token) {
        my $op   = $token->{value};
        my $body = $self->parse_block();
        my @params = $op eq 'sort'
            ? (
                { type => 'Any', sigil => '$', name => 'a', default => undef },
                { type => 'Any', sigil => '$', name => 'b', default => undef }
            )
            : ( { type => 'Any', sigil => '$', name => '_', default => undef } );
        my $anon = Brocken::Katsuro::AST::Expr::AnonSub->new(
            $self->_pos_token($token),
            params      => \@params,
            return_type => 'Any',
            body        => $body,
            package     => $current_package,
        );
        my $list = $self->parse_expression(PREC_UNARY);
        return Brocken::Katsuro::AST::Expr::ListOp->new( $self->_pos_token($token), op => $op, block => $anon, list => $list );
    }

    # Resolve a source spelling (`$name`, `$Pkg::name`, or a punctuation special) to either a folded `const` node or an
    # ordinary variable node. Reads share this path with interpolation so a `const` is a literal in both places, and
    # the Special registry still decides which punctuation names are reserved.
    method _variable_node_from_spelling( $spelling, $token ) {
        if ( $pod6 && $spelling eq '$=pod' ) {
            return Brocken::Katsuro::AST::Expr::PodTable->new( $self->_pos_token($token) );
        }
        my $const = $self->_lookup_constant($spelling);
        return $self->_const_node_at( $const, $token ) if $const;
        my $sp = Brocken::Katsuro::Special::special_status($spelling);
        if ($sp) {
            Carp::croak( "The special variable '$spelling' is reserved but not implemented"
                    . ( $sp->{note} ? " ($sp->{note})" : '' ) . " at " . $self->_loc($token) )
                if $sp->{status} eq 'unsupported';
            $uses_match_state = 1 if $self->_is_match_special( $sp->{sigil}, $sp->{name} );
            return Brocken::Katsuro::AST::Expr::Var->new( $self->_pos_token($token), sigil => $sp->{sigil}, name => $sp->{name} );
        }
        Carp::croak( "Unknown special variable '$spelling' at " . $self->_loc($token) )
            if ( $token->{type} // 'VAR' ) eq 'SPECIAL';
        my $sigil = substr( $spelling, 0, 1 );
        my $name  = substr( $spelling, 1 );
        Carp::croak( "Guarded variable '$spelling' is only visible inside its guard block at " . $self->_loc($token) )
            if $sigil eq '$' && $guard_payload_names->{$name} && !grep( { $_ eq $name } $guarded_names->@* );
        return Brocken::Katsuro::AST::Expr::Var->new( $self->_pos_token($token), sigil => $sigil, name => $name );
    }

    # Match-state specials fold to bare names through the registry. This is the one place that decides which of them
    # force the lowerer's hidden match-record slot to exist, so a file that only reads `$1` still gets the state table.
    method _is_match_special( $sigil, $name ) {
        return 0 unless $sigil eq '$';
        return 1 if $name =~ /^[1-9]$/;
        return 1 if $name eq '&' || $name eq q{'} || $name eq '`' || $name eq '+';
        return 0;
    }

    # Expand `$name` and `${name}` in a double-quoted string (or `qq`) into a left-associated chain of `.` operations.
    # Lexing keeps the raw body alongside the decoded value so `\$name` is unambiguously a literal dollar; everything
    # else reuses the same escape table the lexer uses. A string with no interpolation stays one `Expr::Const`.
    method _interpolate_string($token) {
        my $raw   = exists $token->{raw} ? $token->{raw} : $token->{value};
        my $close = $token->{quote_close};
        my %esc   = ( 'n' => "\n", 't' => "\t", 'r' => "\r", '0' => "\0", '\\' => "\\", '"' => '"', "'" => "'" );
        $esc{$close} = $close if defined $close && length $close;

        my @parts;
        my $literal = '';
        my $uses_parts = 0;
        my $flush = sub {
            if ( length $literal ) {
                push @parts,
                    Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $literal, type => 'String' );
                $literal = '';
            }
        };

        my $i   = 0;
        my $len = length($raw);
        while ( $i < $len ) {
            my $ch = substr( $raw, $i, 1 );
            if ( $ch eq '\\' && $i + 1 < $len ) {
                my $next = substr( $raw, $i + 1, 1 );
                if ( $next eq '$' ) {
                    $literal   .= '$';
                    $uses_parts = 1;
                }
                else {
                    $literal .= exists $esc{$next} ? $esc{$next} : "\\$next";
                }
                $i += 2;
                next;
            }
            if ( $ch ne '$' ) {
                $literal .= $ch;
                $i++;
                next;
            }

            my $rest = substr( $raw, $i );
            my ( $spelling, $consumed, $var_type );
            if ( $rest =~ /^\$\{([^{}]*)\}/ ) {
                my $inner = $1;
                Carp::croak( 'Empty ${} in string at ' . $self->_loc($token) ) unless length $inner;
                $spelling  = '$' . $inner;
                $consumed  = length($&);
                $var_type  = $inner =~ /^[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*$/ ? 'VAR' : 'SPECIAL';
            }
            elsif ( $rest =~ /^\$([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)/ ) {
                $spelling  = $&;
                $consumed  = length($&);
                $var_type  = 'VAR';
            }
            elsif ( $rest =~ /^(\$\^[A-Za-z]|\$[0-9]+|\$[^\w\s])/ ) {
                $spelling  = $1;
                $consumed  = length($1);
                $var_type  = 'SPECIAL';
            }
            else {
                $literal .= '$';
                $i++;
                next;
            }

            $flush->();
            my $var_token = { %$token, type => $var_type, value => $spelling };
            push @parts, $self->_variable_node_from_spelling( $spelling, $var_token );
            $uses_parts = 1;
            $i += $consumed;
        }
        $flush->();

        my $expr = shift @parts;
        for my $part (@parts) {
            $expr = Brocken::Katsuro::AST::Expr::BinOp->new(
                $self->_pos_token($token), op => '.', lhs => $expr, rhs => $part
            );
        }
        return $expr if $expr && $uses_parts;
        return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $token->{value}, type => 'String' );
    }

    # === Expressions (Pratt Parser) ===
    method parse_expression($precedence) {
        my $token = $self->advance();
        my $left  = $self->nud($token);
        while ( $precedence < $self->get_precedence( $self->peek() ) ) {
            $token = $self->advance();
            $left  = $self->led( $left, $token );
        }
        return $left;
    }

    method nud($token) {
        if ( $token->{type} eq 'FLOAT' ) {
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $token->{value}, type => 'Float' );
        }
        if ( $token->{type} eq 'NUM' ) {
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $token->{value}, type => 'Int' );
        }
        if ( $token->{type} eq 'STRING' ) {
            return $self->_interpolate_string($token) if ( $token->{quote} // 'single' ) eq 'double';
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $token->{value}, type => 'String' );
        }
        if ( $token->{type} eq 'QW' ) {
            return Brocken::Katsuro::AST::Expr::List->new(
                $self->_pos_token($token),
                elements => [
                    map { Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $_, type => 'String' ) }
                        $token->{value}->@*
                ]
            );
        }
        if ( $token->{type} eq 'REGEX' || $token->{type} eq 'SUBST' || $token->{type} eq 'COMPILED_REGEX' ) {
            my $capture_count = $token->{capture_count} // 0;
            # A compiled descriptor can be stored and matched later, so reserve the hidden match record at the point of
            # creation rather than relying on a later `=~` node to be visible in this AST.
            $uses_match_state = 1 if $capture_count || $token->{type} eq 'COMPILED_REGEX';
            my $regex = Brocken::Katsuro::AST::Expr::Regex->new(
                $self->_pos_token($token),
                pattern        => $token->{pattern} // $token->{value},
                program        => $token->{program} // '',
                start          => $token->{start} // 0,
                needs_matcher  => $token->{needs_matcher} // 0,
                flags          => $token->{flags} // '',
                capture_count  => $capture_count,
                anchored_start => $token->{anchored_start} // 0,
                anchored_end   => $token->{anchored_end} // 0
            );
            if ( $token->{type} eq 'SUBST' ) {
                # Substitution always commits offsets into the hidden match record, even for a plain literal pattern,
                # because the replacement needs the successful match's byte range. A pattern written as `$re` names a
                # runtime descriptor instead of a literal program, so carry that variable node through to the lowerer.
                $uses_match_state = 1;
                my $pattern = defined $token->{pattern_var}
                    ? $self->_variable_node_from_spelling( $token->{pattern_var}, $token )
                    : $regex;
                return Brocken::Katsuro::AST::Expr::Substitution->new(
                    $self->_pos_token($token),
                    op          => undef,
                    target      => undef,
                    regex       => $pattern,
                    replacement => $token->{replacement} // ''
                );
            }
            if ( $token->{type} eq 'COMPILED_REGEX' ) {
                return Brocken::Katsuro::AST::Expr::CompiledRegex->new(
                    $self->_pos_token($token),
                    regex => $regex
                );
            }
            return $regex;
        }
        if ( $token->{type} eq 'VAR' || $token->{type} eq 'SPECIAL' ) {
            return $self->_variable_node_from_spelling( $token->{value}, $token );
        }
        if ( $token->{type} eq 'IDENT' ) {
            my $name = $token->{value};

            # Perl parses a known sub followed by brackets as a call with one arrayref argument (`Mutex[i64]` is
            # `Mutex([i64()])`). That check must precede the ordinary paren-less-call and bareword paths.
            return $self->parse_bracket_call( $name, $token )
                if $self->_sub_names->{$name} && $self->check('[');
            # A known sub may be called without parentheses: `render2 'Alex'`. The name is left a bareword when a
            # parenthesised call, a method/field access, or a subscript follows (see `_is_parenless_call`).
            return $self->parse_parenless_call( $name, $token ) if $self->_sub_names->{$name} && $self->_is_parenless_call( $self->peek() );
            return $self->parse_builtin_io( $name, $token ) if $self->_io_builtin_names->{$name};
            return Brocken::Katsuro::AST::Expr::Ident->new( $self->_pos_token($token), name => $name );
        }
        if ( $token->{type} eq '(' ) {
            my @elements;
            my $has_fat_comma = 0;
            until ( $self->check(')') || $self->check('EOF') ) {
                if (@elements) {
                    last if $self->check(')');
                    $self->consume(',');
                }
                my $expr = $self->parse_expression(0);
                if ( $self->check('OP') && $self->peek()->{value} eq '=>' ) {
                    $has_fat_comma = 1;
                    if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                        $expr = Brocken::Katsuro::AST::Expr::Const->new(
                            file  => $expr->file,
                            line  => $expr->line,
                            col   => $expr->col,
                            value => $expr->name,
                            type  => 'String'
                        );
                    }
                    $self->advance();
                    my $rhs = $self->parse_expression(0);
                    push @elements, { key => $expr, value => $rhs };
                }
                else {
                    push @elements, { key => undef, value => $expr };
                }
            }
            $self->consume(')');
            if ($has_fat_comma) {
                my ( @positional, @pairs );
                for my $e (@elements) {
                    if ( defined $e->{key} ) { push @pairs, { key => $e->{key}, value => $e->{value} }; }
                    else                     { push @positional, $e->{value}; }
                }
                my $hash = Brocken::Katsuro::AST::Expr::Hash->new( $self->_pos_token($token), pairs => \@pairs );
                return $hash unless @positional;
                return Brocken::Katsuro::AST::Expr::List->new( $self->_pos_token($token), elements => [ @positional, $hash ] );
            }
            if ( scalar @elements == 0 ) {
                return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => 0, type => 'Int' );
            }
            if ( scalar @elements == 1 ) {
                return Brocken::Katsuro::AST::Expr::Paren->new( $self->_pos_token($token), expr => $elements[0]->{value} );
            }
            return Brocken::Katsuro::AST::Expr::List->new( $self->_pos_token($token), elements => [ map { $_->{value} } @elements ] );
        }
        if ( $token->{type} eq 'KEYWORD' ) {
            # Type keywords can be ordinary sub names in Perl-ish source (`sub i64() { ... }`). In expression
            # position they behave exactly like IDENT sub names, including the bracketed arrayref call form. This
            # only applies when the name is actually declared as a sub, so `my i64 $x` and casts stay type syntax.
            my $kw = $token->{value};
            if ( $TYPE_KEYWORDS{$kw} && $self->_sub_names->{$kw} ) {
                return $self->parse_bracket_call( $kw, $token ) if $self->check('[');
                return $self->parse_parenless_call( $kw, $token ) if $self->_is_parenless_call( $self->peek() );
                return Brocken::Katsuro::AST::Expr::Ident->new( $self->_pos_token($token), name => $kw );
            }
            return $self->parse_anon_sub($token) if $token->{value} eq 'sub';
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => 1, type => 'Bool' ) if $token->{value} =~ /^true$/i;
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => 0, type => 'Bool' ) if $token->{value} =~ /^false$/i;

            # `__PACKAGE__` folds to the in-effect package name as a string. The parser already stamps `$current_package`
            # onto the nodes it builds, and the top level (where no `package` is declared) is `main`, the module's name.
            return Brocken::Katsuro::AST::Expr::Const->new(
                $self->_pos_token($token),
                value => ( defined $current_package && length $current_package ? $current_package : 'main' ),
                type  => 'String'
            ) if $token->{value} eq '__PACKAGE__';

            # `__LINE__`/`__FILE__` fold to the line and filename of this token. The lexer already stamps `line`/`col`
            # on every token and carries the `filename` the unit was compiled under, so both are ordinary constants.
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => ( $token->{line} // 0 ), type => 'Int' )
                if $token->{value} eq '__LINE__';
            return Brocken::Katsuro::AST::Expr::Const->new( $self->_pos_token($token), value => $filename, type => 'String' )
                if $token->{value} eq '__FILE__';
            return Brocken::Katsuro::AST::Expr::ClassConst->new( $self->_pos_token($token) ) if $token->{value} eq '__CLASS__';
            return $self->parse_want($token)                                                 if $token->{value} eq 'want';
            return $self->parse_caller($token)                                               if $token->{value} eq 'caller';
            if ( $token->{value} eq 'exists' ) {
                my $arg = $self->parse_expression(PREC_UNARY);
                return Brocken::Katsuro::AST::Expr::Exists->new( $self->_pos_token($token), expr => $arg );
            }
            if ( $token->{value} eq 'defined' ) {
                my $arg = $self->parse_expression(PREC_UNARY);
                return Brocken::Katsuro::AST::Expr::Defined->new( $self->_pos_token($token), expr => $arg );
            }
            if ( $token->{value} eq 'delete' ) {
                my $arg = $self->parse_expression(PREC_UNARY);
                return Brocken::Katsuro::AST::Expr::Delete->new( $self->_pos_token($token), expr => $arg );
            }
            if ( $token->{value} eq 'undef' ) {

                # `undef($x)` / `undef $x` resets a target to the undefined state; a bare `undef` is the null value.
                if ( $self->check('(') ) {
                    $self->advance();
                    my $arg = $self->parse_expression(0);
                    $self->consume( ')', undef, "Expected ')' after undef argument" );
                    return Brocken::Katsuro::AST::Expr::UndefOp->new( $self->_pos_token($token), expr => $arg );
                }
                if ( $self->check('VAR') ) {
                    return Brocken::Katsuro::AST::Expr::UndefOp->new( $self->_pos_token($token), expr => $self->parse_expression(PREC_UNARY) );
                }
                return Brocken::Katsuro::AST::Expr::Undef->new( $self->_pos_token($token) );
            }
            if ( $token->{value} eq 'keys' || $token->{value} eq 'values' ) {
                my $arg = $self->parse_expression(PREC_UNARY);
                return Brocken::Katsuro::AST::Expr::HashKeys->new( $self->_pos_token($token), op => $token->{value}, expr => $arg );
            }
            if ( $token->{value} eq 'each' ) {
                my $arg = $self->parse_expression(PREC_UNARY);
                return Brocken::Katsuro::AST::Expr::Each->new( $self->_pos_token($token), expr => $arg );
            }
            if ( $token->{value} eq 'length' ) {
                $self->consume( '(', undef, "Expected '(' after 'length'" );
                my $arg = $self->parse_expression(0);
                $self->consume( ')', undef, "Expected ')' after length argument" );
                return Brocken::Katsuro::AST::Expr::Call->new( $self->_pos_token($token), func_name => 'length', args => [$arg] );
            }
            if ( $token->{value} eq 'push' ||
                $token->{value} eq 'pop'     ||
                $token->{value} eq 'shift'   ||
                $token->{value} eq 'unshift' ||
                $token->{value} eq 'splice' ) {
                return $self->parse_array_op($token);
            }
            if ( $token->{value} eq 'map' || $token->{value} eq 'grep' || $token->{value} eq 'sort' ) {
                return $self->parse_list_op($token);
            }
            Carp::croak( "Unexpected keyword '$token->{value}' in expression at " . $self->_loc($token) );
        }
        if ( $token->{type} eq 'OP' ) {
            # A leading `<` is the diamond read operator. Infix `$a < $b` still reaches `led` with `$a` as its left
            # operand, so this prefix case cannot steal a comparison.
            return $self->parse_readline_operator($token) if $token->{value} eq '<';
            if ( $token->{value} eq '\\' ) {
                my $operand = $self->parse_expression(PREC_UNARY);
                $operand = $operand->expr while $operand->isa('Brocken::Katsuro::AST::Expr::Paren');
                my $ok = $operand->isa('Brocken::Katsuro::AST::Expr::Var') && $operand->sigil =~ /^[\$@%]$/;
                $ok ||= $operand->isa('Brocken::Katsuro::AST::Expr::Const') && $operand->type eq 'String';
                $ok ||= $operand->isa('Brocken::Katsuro::AST::Expr::Hash');
                $ok ||= $operand->isa('Brocken::Katsuro::AST::Expr::List');
                $ok ||= $operand->isa('Brocken::Katsuro::AST::Expr::AnonSub');
                Carp::croak( 'A reference needs a variable, string literal, list, hash literal, or anonymous sub at '
                    . $self->_loc($token) ) unless $ok;
                $self->_assert_not_const_write( $operand, 'a reference', $token );
                return Brocken::Katsuro::AST::Expr::Ref->new( $self->_pos_token($token), operand => $operand );
            }
            if ( $token->{value} eq '++' || $token->{value} eq '--' ) {
                my $operand = $self->parse_expression(PREC_UNARY);
                $self->_assert_not_const_write( $operand, $token->{value}, $token );
                return Brocken::Katsuro::AST::Expr::IncDec->new(
                    $self->_pos_token($token),
                    op      => $token->{value},
                    prefix  => 1,
                    operand => $operand
                );
            }
            if ( $token->{value} eq '-' ) {
                return Brocken::Katsuro::AST::Expr::UnOp->new( $self->_pos_token($token), op => '-', expr => $self->parse_expression(PREC_UNARY) );
            }
            if ( $token->{value} eq '!' ) {
                return Brocken::Katsuro::AST::Expr::UnOp->new( $self->_pos_token($token), op => '!', expr => $self->parse_expression(PREC_UNARY) );
            }
        }
        Carp::croak( "Unexpected token $token->{type} '$token->{value}' in expression at " . $self->_loc($token) );
    }

    method led( $left, $token ) {
        if ( $token->{type} eq 'OP' ) {
            my $op = $token->{value};
            if ( $ASSIGN_OPS{$op} ) {
                $self->_assert_not_const_write( $left, $op, $token );
                my $right = $self->parse_expression( PREC_ASSIGN - 1 );
                return Brocken::Katsuro::AST::Stmt::Assign->new( $self->_pos_token($token), target => $left, expr => $right, op => $op );
            }
            if ( $op eq '=~' || $op eq '!~' ) {
                my $rhs = $self->parse_expression(PREC_COMPARE);
                if ( $rhs->isa('Brocken::Katsuro::AST::Expr::Substitution') ) {
                    Carp::croak( "s/// cannot be used with !~ at " . $self->_loc($token) ) if $op eq '!~';
                    Carp::croak( "The left operand of s/// must be a scalar variable at " . $self->_loc($token) )
                        unless $left->isa('Brocken::Katsuro::AST::Expr::Var') && $left->sigil eq '$';
                    return Brocken::Katsuro::AST::Expr::Substitution->new(
                        $self->_pos_token($token),
                        op          => $op,
                        target      => $left,
                        regex       => $rhs->regex,
                        replacement => $rhs->replacement
                    );
                }
                my $pattern = $rhs;
                $pattern = $pattern->expr while $pattern->isa('Brocken::Katsuro::AST::Expr::Paren');
                Carp::croak( "The right operand of $op must be a regex or substitution literal at " . $self->_loc($token) )
                    unless $pattern->isa('Brocken::Katsuro::AST::Expr::Regex')
                    || $pattern->isa('Brocken::Katsuro::AST::Expr::CompiledRegex')
                    || ( $pattern->isa('Brocken::Katsuro::AST::Expr::Var') && $pattern->sigil eq '$' );
                return Brocken::Katsuro::AST::Expr::Match->new(
                    $self->_pos_token($token),
                    op    => $op,
                    expr  => $left,
                    regex => $rhs
                );
            }
            if ( $op eq '++' || $op eq '--' ) {
                $self->_assert_not_const_write( $left, $op, $token );
                return Brocken::Katsuro::AST::Expr::IncDec->new( $self->_pos_token($token), op => $op, prefix => 0, operand => $left );
            }
            if ( $op =~ /^->(?:\$|@|%)/ ) {
                ( my $form = $op ) =~ s/^->//;
                $form = '@[]' if $form eq '@[';
                $form = '@{}' if $form eq '@{';
                my @subscripts;
                if ( $form eq '@[]' ) {
                    until ( $self->check(']') || $self->check('EOF') ) {
                        if (@subscripts) {
                            last if $self->check(']');
                            $self->consume(',');
                        }
                        my $element = $self->parse_expression(0);
                        if ( $self->check( 'OP', '..' ) ) {
                            my $range_token = $self->advance();
                            my $to          = $self->parse_expression(0);
                            Carp::croak( "a range must be the whole postderef slice subscript at " . $self->_loc($range_token) )
                                if @subscripts;
                            $element = Brocken::Katsuro::AST::Expr::Range->new(
                                $self->_pos_token($range_token), from => $element, to => $to );
                        }
                        push @subscripts, $element;
                    }
                    $self->consume(']');
                }
                elsif ( $form eq '@{}' ) {
                    until ( $self->check('}') || $self->check('EOF') ) {
                        if (@subscripts) {
                            last if $self->check('}');
                            $self->consume(',');
                        }
                        push @subscripts, $self->parse_expression(0);
                    }
                    $self->consume('}');
                }
                return Brocken::Katsuro::AST::Expr::PostDeref->new(
                    $self->_pos_token($token), operand => $left, form => $form, subscripts => \@subscripts );
            }
            if ( $op eq '->' ) {
                # `$r->()` calls a code reference. The scalar deref yields the closure box that `\(sub {...})` stored,
                # and the call goes through the same indirect-call path as `$c()`.
                if ( $self->check('(') ) {
                    $self->advance();
                    my $args = $self->parse_call_args_after_paren();
                    return Brocken::Katsuro::AST::Expr::IndirectCall->new(
                        $self->_pos_token($token),
                        callee => Brocken::Katsuro::AST::Expr::PostDeref->new(
                            $self->_pos_token($token), operand => $left, form => '$*' ),
                        args => $args
                    );
                }
                # `$r->{key}` and `$r->[index]` are the ordinary arrow forms for hash/array references. Both reuse the
                # postderef lowering: the braces become a `%*` deref feeding a hash element, and the brackets become a
                # one-subscript `@[]` slice (whose scalar context is the element itself).
                if ( $self->check('{') ) {
                    $self->advance();
                    my $key = $self->parse_expression(0);
                    $self->consume('}');
                    return Brocken::Katsuro::AST::Expr::HashIndex->new(
                        $self->_pos_token($token),
                        hash => Brocken::Katsuro::AST::Expr::PostDeref->new(
                            $self->_pos_token($token), operand => $left, form => '%*' ),
                        key => $key
                    );
                }
                if ( $self->check('[') ) {
                    $self->advance();
                    my @subscripts;
                    until ( $self->check(']') || $self->check('EOF') ) {
                        if (@subscripts) { $self->consume(','); }
                        push @subscripts, $self->parse_expression(0);
                    }
                    $self->consume(']');
                    return Brocken::Katsuro::AST::Expr::PostDeref->new(
                        $self->_pos_token($token), operand => $left, form => '@[]', subscripts => \@subscripts );
                }
                my $ident;
                if ( $self->check('IDENT') ) {
                    $ident = $self->advance();
                }
                elsif ( $self->check( 'KEYWORD', 'DESTROY' ) ) {

                    # `$obj->DESTROY` is an ordinary method call even though the lexer reserves the word as the
                    # class-body DESTROY member.
                    $ident = $self->advance();
                }
                else {
                    my $t = $self->peek();
                    Carp::croak("Expected field or method name after '->' at line $t->{line}, col $t->{col}");
                }
                if ( $self->check('(') ) {
                    $self->advance();
                    my $args = $self->parse_call_args_after_paren();
                    return Brocken::Katsuro::AST::Expr::MethodCall->new(
                        $self->_pos_token($token),
                        obj    => $left,
                        method => $ident->{value},
                        args   => $args
                    );
                }
                else {
                    return Brocken::Katsuro::AST::Expr::FieldAccess->new( $self->_pos_token($token), obj => $left, field => $ident->{value} );
                }
            }
            if ( $op eq '||' || $op eq '//' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_OR)
                );
            }
            if ( $op eq '&&' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_AND)
                );
            }
            if ( $op eq '==' || $op eq '!=' || $op eq '<' || $op eq '>' || $op eq '<=' || $op eq '>=' || $op eq '<=>' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_COMPARE)
                );
            }
            if ( $op eq '<<' || $op eq '>>' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_SHIFT)
                );
            }
            if ( $op eq '&' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_BITAND)
                );
            }
            if ( $op eq '^' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_BITXOR)
                );
            }
            if ( $op eq '|' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_BITOR)
                );
            }
            if ( $op eq '+' || $op eq '-' || $op eq '.' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_SUM)
                );
            }
            if ( $op eq '*' || $op eq '/' || $op eq '%' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $op,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_PRODUCT)
                );
            }
            if ( $op eq '?' ) {
                my $then = $self->parse_expression(0);
                $self->consume( 'OP', ':', "Expected ':' after ternary then-expression" );
                my $else = $self->parse_expression(PREC_TERNARY);
                return Brocken::Katsuro::AST::Expr::Ternary->new( $self->_pos_token($token), cond => $left, then => $then, else => $else );
            }
            Carp::croak( "Unknown operator '$op' at " . $self->_loc($token) );
        }
        if ( $token->{type} eq 'KEYWORD' ) {
            my $kw = $token->{value};
            if ( $kw eq 'eq' || $kw eq 'ne' || $kw eq 'lt' || $kw eq 'gt' || $kw eq 'le' || $kw eq 'ge' || $kw eq 'cmp' ) {
                return Brocken::Katsuro::AST::Expr::BinOp->new(
                    $self->_pos_token($token),
                    op  => $kw,
                    lhs => $left,
                    rhs => $self->parse_expression(PREC_COMPARE)
                );
            }
        }
        if ( $token->{type} eq '[' ) {

            # `@a[...]` is an array slice (spec 6.1): a comma list of indices, a `from .. to` range, or a single
            # local array whose elements supply the indices. `$a[i]` stays a single-element access, so a multi-index
            # subscript under the `$` sigil is reported rather than silently taking one index.
            if ( $left->isa('Brocken::Katsuro::AST::Expr::Var') && $left->sigil eq '@' ) {
                my @indices;
                until ( $self->check(']') || $self->check('EOF') ) {
                    if (@indices) {
                        last if $self->check(']');
                        $self->consume(',');
                    }
                    my $element = $self->parse_expression(0);

                    # `from .. to` is a range; `..` carries no binding power, so parse_expression stops in front of it
                    # (exactly as in a `for` header). A range must be the whole subscript.
                    if ( $self->check( 'OP', '..' ) ) {
                        my $range_token = $self->advance();
                        my $to          = $self->parse_expression(0);
                        Carp::croak( "a range must be the whole slice subscript at " . $self->_loc($range_token) ) if @indices;
                        $element = Brocken::Katsuro::AST::Expr::Range->new( $self->_pos_token($range_token), from => $element, to => $to );
                    }
                    push @indices, $element;
                }
                $self->consume(']');
                if ( @indices > 1 && grep { $_->isa('Brocken::Katsuro::AST::Expr::Range') } @indices ) {
                    Carp::croak( "a range must be the whole slice subscript at " . $self->_loc($token) );
                }

                # A lone ordinary index (`@a[3]`, `@a[$i]`) is the element `$a[...]` and keeps the `ArrayIndex` node, so
                # the common element forms are unchanged; a comma list, a range, or an array of indices is a real slice.
                if ( @indices == 1
                    && !$indices[0]->isa('Brocken::Katsuro::AST::Expr::Range')
                    && !( $indices[0]->isa('Brocken::Katsuro::AST::Expr::Var') && $indices[0]->sigil eq '@' ) ) {
                    return Brocken::Katsuro::AST::Expr::ArrayIndex->new( $self->_pos_token($token), array => $left, index => $indices[0] );
                }
                return Brocken::Katsuro::AST::Expr::ArraySlice->new( $self->_pos_token($token), array => $left, indices => \@indices );
            }
            my $index = $self->parse_expression(0);
            Carp::croak( "an array element takes one index; use the '\@' sigil for a slice at " . $self->_loc($token) )
                if $self->check(',') || $self->check( 'OP', '..' );
            $self->consume(']');
            return Brocken::Katsuro::AST::Expr::ArrayIndex->new( $self->_pos_token($token), array => $left, index => $index );
        }

        # `$h{key}` is a hash element, exactly as `$a[i]` is an array element: the `$` sigil marks the single element
        # and the braces say its container is the hash `%h` (spec 2.1). The subscript is looked up on the `%h` slot, so
        # the node carries a `%`-sigilled base and the rest of the pipeline is unchanged. `%h{key}` still parses to the
        # same node, so the older spelling keeps working.
        if ( $token->{type} eq '{' && $left->isa('Brocken::Katsuro::AST::Expr::Var') && $left->sigil eq '$' ) {
            my $key = $self->parse_expression(0);
            $self->consume('}');
            my $hash = Brocken::Katsuro::AST::Expr::Var->new( $self->_pos_token($token), sigil => '%', name => $left->name );
            return Brocken::Katsuro::AST::Expr::HashIndex->new( $self->_pos_token($token), hash => $hash, key => $key );
        }
        if ( $token->{type} eq '{' && $left->isa('Brocken::Katsuro::AST::Expr::Var') && $left->sigil eq '%' ) {
            my $key = $self->parse_expression(0);
            $self->consume('}');
            return Brocken::Katsuro::AST::Expr::HashIndex->new( $self->_pos_token($token), hash => $left, key => $key );
        }

        # `@h{...}` is a hash slice: the `@` sigil (rather than `$`) distinguishes it from the single-element
        # `$h{key}`, and a block `{` never follows an expression, so the `{` is unambiguously the slice subscript.
        if ( $token->{type} eq '{' && $left->isa('Brocken::Katsuro::AST::Expr::Var') && $left->sigil eq '@' ) {
            my @keys;
            until ( $self->check('}') || $self->check('EOF') ) {
                if (@keys) {
                    last if $self->check('}');
                    $self->consume(',');
                }
                push @keys, $self->parse_expression(0);
            }
            $self->consume('}');
            return Brocken::Katsuro::AST::Expr::HashSlice->new( $self->_pos_token($token), hash => $left, keys => \@keys );
        }
        if ( $token->{type} eq '(' ) {
            my $name;
            if ( $left->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                $name = $left->name;
            }
            else {

                # A call whose callee is not a statically named sub -- `$c(...)`, `$obj.field(...)`, an element of a
                # container -- is an indirect call through a runtime closure value.
                my $args = $self->parse_call_args_after_paren();
                return Brocken::Katsuro::AST::Expr::IndirectCall->new( $self->_pos_token($token), callee => $left, args => $args );
            }
            return $self->_parse_pod_why_call($token) if $pod6 && $name eq 'WHY';
            my $args = $self->parse_call_args_after_paren();
            if ( $name =~ /^Brocken::([^:]+)$/ ) {
                return Brocken::Katsuro::AST::Expr::IntrinsicCall->new( $self->_pos_token($token), name => $1, args => $args );
            }

            # The `builtin::` namespace mirrors Perl's `builtin` pragma: a utility function present in the
            # interpreter and callable by its fully-qualified name. It shares the intrinsic call node and is
            # dispatched by `lower_builtin`.
            if ( $name =~ /^builtin::([^:]+)$/ ) {
                return Brocken::Katsuro::AST::Expr::IntrinsicCall->new( $self->_pos_token($token), name => 'builtin::' . $1, args => $args );
            }
            return Brocken::Katsuro::AST::Expr::Call->new( $self->_pos_token($token), func_name => $name, args => $args );
        }
        Carp::croak( "Unexpected token $token->{type} '$token->{value}' after expression at " . $self->_loc($token) );
    }

    method parse_call_args_after_paren() {
        my @elements;
        my $has_fat_comma = 0;
        until ( $self->check(')') || $self->check('EOF') ) {
            if (@elements) {
                last if $self->check(')');
                $self->consume(',');
            }
            my $expr = $self->parse_expression(0);
            if ( $self->check('OP') && $self->peek()->{value} eq '=>' ) {
                $has_fat_comma = 1;
                if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                    $expr = Brocken::Katsuro::AST::Expr::Const->new(
                        file  => $expr->file,
                        line  => $expr->line,
                        col   => $expr->col,
                        value => $expr->name,
                        type  => 'String'
                    );
                }
                $self->advance();
                my $rhs = $self->parse_expression(0);
                push @elements, { key => $expr, value => $rhs };
            }
            else {
                push @elements, { key => undef, value => $expr };
            }
        }
        $self->consume(')');
        if ($has_fat_comma) {
            my ( @positional, @pairs );
            for my $e (@elements) {
                if ( defined $e->{key} ) { push @pairs, { key => $e->{key}, value => $e->{value} }; }
                else                     { push @positional, $e->{value}; }
            }
            my @result = @positional;
            push @result, Brocken::Katsuro::AST::Expr::Hash->new( pairs => \@pairs ) if @pairs;
            return \@result;
        }
        return [ map { $_->{value} } @elements ];
    }

    method get_precedence($token) {
        return 0 unless $token;
        if ( $token->{type} eq 'OP' ) {
            my $op = $token->{value};
            return PREC_ASSIGN  if $ASSIGN_OPS{$op};
            return PREC_DEREF   if $op eq '->' || $op =~ /^->(?:\$|@|%)/;
            return PREC_POSTFIX if $op eq '++' || $op eq '--';
            return PREC_TERNARY if $op eq '?';
            return PREC_OR      if $op eq '||' || $op eq '//';
            return PREC_AND     if $op eq '&&';
            return PREC_BITOR   if $op eq '|';
            return PREC_BITXOR  if $op eq '^';
            return PREC_BITAND  if $op eq '&';
            return PREC_COMPARE if $op eq '==' || $op eq '!=' || $op eq '<' || $op eq '>' || $op eq '<=' || $op eq '>=' || $op eq '<=>' || $op eq '=~' || $op eq '!~';
            return PREC_SHIFT   if $op eq '<<' || $op eq '>>';
            return PREC_SUM     if $op eq '+'  || $op eq '-' || $op eq '.';
            return PREC_PRODUCT if $op eq '*'  || $op eq '/' || $op eq '%';
            return 0;
        }
        return PREC_DEREF if $token->{type} eq '[';
        return PREC_DEREF if $token->{type} eq '{';    # hash element access `%h{key}`; a block `{` never follows an expression
        return PREC_CALL  if $token->{type} eq '(';
        if ( $token->{type} eq 'KEYWORD' ) {
            my $kw = $token->{value};
            return PREC_COMPARE if $kw eq 'eq' || $kw eq 'ne' || $kw eq 'lt' || $kw eq 'gt' || $kw eq 'le' || $kw eq 'ge' || $kw eq 'cmp';
        }
        return 0;
    }
};
#
1;
