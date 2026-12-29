use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
use Brocken ();

# A parser-backed source formatter. The AST itself is used as the parse gate: source that Brocken cannot parse is
# never rewritten. The pretty-printer then walks the lexical stream and emits canonical 4-space indentation, K&R
# braces, and normalized operator spacing while copying strings, comments, POD, and data regions verbatim. Keeping
# the original token spellings is the semantic guarantee: no token is reordered, renamed, or decoded.
class Brocken::Katsuro::Formatter v0.0.1 {
    field $source : param;
    field $filename : param = '(eval)';
    field @items;
    field @brace_stack;
    field $last_token;
    field $pos  = 0;
    field $line = 1;
    field $col  = 1;
    my %KEYWORDS = map { $_ => 1 } qw[
        my our state local const type sub method class role requires adjoin has field ADJUST DESTROY package
        return exit fiber yield transfer try catch finally throw defer die warn
        if elsif else unless while until for foreach next last redo map say print
        true false True False __CLASS__ __PACKAGE__ __LINE__ __FILE__ want caller Int String Any Bool chan ptr thread shared mutex condvar rwlock barrier once semaphore lock read_lock write_lock permit int bool
        i1 i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64
        eq ne lt gt le ge cmp length exists defined delete undef keys values each push pop shift unshift splice grep sort
        use no require
    ];
    my %CONTROL  = map { $_ => 1 } qw[if elsif unless while until for foreach lock read_lock write_lock once permit];
    my %CONTINUE = map { $_ => 1 } qw[else elsif catch finally];

    method format() {

        # Parse before touching whitespace. A syntax error is reported with the compiler's own message instead of
        # producing a half-formatted file that no longer matches the user's intent.
        Brocken->new->parse( $source, $filename );
        $self->_scan();
        return $self->_emit();
    }

    method _scan() {
        @items       = ();
        @brace_stack = ();
        $last_token  = undef;
        $pos         = 0;
        $line        = 1;
        $col         = 1;
        my $len = length($source);
        while ( $pos < $len ) {
            my $rest   = substr( $source, $pos );
            my $at_bol = ( $col == 1 );
            if ( $at_bol && $rest =~ /^__(?:END|DATA)__(?=\r?\n|\z)/ ) {
                push @items, { kind => 'data', raw => $rest };
                $self->_advance( length $rest );
                last;
            }
            if ( $at_bol && $rest =~ /^=[A-Za-z]/ ) {
                my ($raw) = $rest =~ /\A(.*?(?:^=cut[^\n]*(?:\n|\z)|\z))/ms;
                $raw = $rest unless defined $raw && length $raw;
                push @items, { kind => 'pod', raw => $raw };
                $self->_advance( length $raw );
                next;
            }
            if ( $rest =~ /^(\s+)/s ) {
                my $raw = $1;
                push @items, { kind => 'ws', raw => $raw };
                $self->_advance( length $raw );
                next;
            }
            if ( $rest =~ /^(#[^\n]*)/ ) {
                my $raw = $1;
                push @items, { kind => 'comment', raw => $raw };
                $self->_advance( length $raw );
                next;
            }

            # Quote-like operators must be recognized before the identifier rule, exactly as in the lexer. The whole
            # literal (delimiters included) becomes one opaque token.
            if ( $rest =~ /^(q|qq|qw)(?![\w])/ || $rest =~ /^(m)(?![\w])(?![ \t]*\()/ ) {
                my $op     = $1;
                my $cursor = length($op);
                $cursor++ while substr( $rest, $cursor, 1 ) =~ /[ \t]/;
                if ( substr( $rest, $cursor, 2 ) ne '=>' ) {
                    my $delim = substr( $rest, $cursor, 1 );
                    if ( defined $delim && $delim =~ m{^[\(\{\[\<\|\!\#~/'"]$} ) {
                        my %paired = ( '(' => ')', '{' => '}', '[' => ']', '<' => '>' );
                        my $close  = $paired{$delim} // $delim;
                        my $i      = $cursor + 1;
                        my $depth  = 0;
                        my $end;
                        while ( $i < length($rest) ) {
                            my $ch = substr( $rest, $i, 1 );
                            if ( $ch eq '\\'     && $i + 1 < length($rest) ) { $i += 2; next; }
                            if ( $paired{$delim} && $ch eq $delim ) { $depth++; $i++; next; }
                            if ( $ch eq $close ) {
                                if ( !$paired{$delim} || $depth == 0 ) { $end = $i + 1; last; }
                                $depth--;
                            }
                            $i++;
                        }
                        if ( defined $end ) {
                            $self->_push_token( 'LITERAL', substr( $rest, 0, $end ) );
                            $self->_advance($end);
                            next;
                        }
                    }
                }
            }
            if ( $rest =~ /^"((?:[^"\\]|\\.)*)"/s || $rest =~ /^'((?:[^'\\]|\\.)*)'/s ) {
                my $raw = substr( $rest, 0, $+[0] );
                $self->_push_token( 'LITERAL', $raw );
                $self->_advance( length $raw );
                next;
            }

            # Pod6's `$=pod` handle and Perl punctuation specials are single opaque tokens.
            if ( $rest =~ /^(\$=(?=pod(?![\w:]))|\$\$|\$\^[A-Za-z]|\$[0-9]+|\$[^\w\s])/ ) {
                my $raw = $1;
                $self->_push_token( 'SPECIAL', $raw );
                $self->_advance( length $raw );
                next;
            }
            if ( $rest =~ /^(v\d+(?:\.\d+)+|\d+(?:\.\d+){2,})/ ) {
                $self->_push_token( 'WORD', $1 );
                $self->_advance( length $1 );
                next;
            }
            if ( $rest
                =~ /^(0[bB][01](?:_?[01])*|0[xX][0-9a-fA-F](?:_?[0-9a-fA-F])*|0(?:_?[0-7])+|(?:(?:\d(?:_?\d)*\.(?!\.)(\d(?:_?\d)*)*|\.\d(?:_?\d)*)(?:[eE][+-]?\d+)?|\d(?:_?\d)*[eE][+-]?\d+)|\d(?:_?\d)*)/
            ) {
                my $raw = $1;
                $self->_push_token( 'WORD', $raw );
                $self->_advance( length $raw );
                next;
            }
            if ( $rest =~ /^([\$@%]?[a-zA-Z_]\w*(?:::[a-zA-Z_]\w*)*)/ ) {
                my $raw  = $1;
                my $type = exists $KEYWORDS{$raw} ? 'KEYWORD' : 'WORD';
                $self->_push_token( $type, $raw );
                $self->_advance( length $raw );
                next;
            }
            if ( $rest
                =~ /^(->\$\*|->@\*|->%\*|->@\[|->@\{|<<=|>>=|<<|>>|<=>|==|!=|=~|!~|<=|>=|=>|->|\+\+|\-\-|\&\&|\|\||\|\|=|\/\/=|\/\/|\+=|-=|\*=|\/=|%=|\&=|\|=|\^=|\.=|\.\.\.?)/
            ) {
                my $raw = $1;
                $self->_push_token( 'OP', $raw );
                $self->_advance( length $raw );
                next;
            }
            if ( $rest =~ /^([+\-*\/%=<>!&|^~?:.\\])/ ) {
                $self->_push_token( 'OP', $1 );
                $self->_advance(1);
                next;
            }
            if ( $rest =~ /^([{};(),\[\]])/ ) {
                $self->_push_token( $1, $1 );
                $self->_advance(1);
                next;
            }
            $self->_push_token( 'WORD', substr( $rest, 0, 1 ) );
            $self->_advance(1);
        }
    }

    method _push_token( $type, $raw ) {
        my $role;
        if ( $raw eq '{' ) {

            # A brace following a variable, postderef arrow, or close bracket is a hash/subscript brace, not a block.
            my $subscript = $last_token && ( $last_token->{raw} =~ /^[\$@%]/ || $last_token->{raw} eq '->' || $last_token->{raw} eq ']' );
            push @brace_stack, $subscript ? 'sub' : 'block';
            if ($subscript) { $type = 'SUBBRACE'; $role = 'open'; }
        }
        elsif ( $raw eq '}' ) {
            my $kind = pop @brace_stack // 'block';
            if ( $kind eq 'sub' ) { $type = 'SUBBRACE'; $role = 'close'; }
        }
        my $token = { kind => 'token', type => $type, raw => $raw, line => $line, col => $col, role => $role };
        push @items, $token;
        $last_token = $token;
    }

    method _advance($count) {
        for ( 1 .. $count ) {
            my $char = substr( $source, $pos++, 1 );
            if ( $char eq "\n" ) { $line++; $col = 1; }
            else                 { $col++; }
        }
    }

    method _emit() {
        my $out           = '';
        my $indent        = 0;
        my $at_bol        = 1;
        my $saw_newline   = 0;
        my $blank_line    = 0;
        my $force_newline = 0;
        my $prev;
        my $prevprev;

        for ( my $i = 0; $i < @items; $i++ ) {
            my $item = $items[$i];
            if ( $item->{kind} eq 'ws' ) {
                my $newlines = () = $item->{raw} =~ /\n/g;
                if ($newlines) {
                    $saw_newline = 1;
                    $blank_line  = 1 if $newlines >= 2;
                }
                next;
            }
            if ( $item->{kind} eq 'comment' ) {

                # A comment written after code on the same line stays trailing; statement-newline pressure applies only
                # to the next code token.
                if ( $saw_newline || $at_bol || !$prev ) {
                    $out .= $self->_newline( \$at_bol, $indent, $blank_line && !$force_newline );
                }
                elsif ($prev) {
                    $out .= ' ';
                }
                $out .= $item->{raw};
                $prev          = undef;
                $prevprev      = undef;
                $at_bol        = 0;
                $saw_newline   = 0;
                $blank_line    = 0;
                $force_newline = 1;
                next;
            }
            if ( $item->{kind} eq 'pod' || $item->{kind} eq 'data' ) {
                $out .= $self->_newline( \$at_bol, $indent, $blank_line ) if !$at_bol;
                $out .= $item->{raw};
                $out .= "\n" unless $item->{raw} =~ /\n\z/;
                $at_bol        = 1;
                $saw_newline   = 0;
                $blank_line    = 0;
                $force_newline = 0;
                $prev          = undef;
                $prevprev      = undef;
                next;
            }
            my $tok  = $item;
            my $raw  = $tok->{raw};
            my $next = $items[ $i + 1 ];
            while ( $next && $next->{kind} ne 'token' && $next->{kind} ne 'pod' && $next->{kind} ne 'data' && $next->{kind} ne 'comment' ) {
                $i++;
                $next = $items[ $i + 1 ];
            }
            my $next_raw = ( $next && ( $next->{kind} eq 'token' || $next->{kind} eq 'comment' ) ) ? $next->{raw} : undef;
            my $newline  = $saw_newline || $force_newline || $at_bol;
            my $blank    = $blank_line && !$force_newline;
            if ( $raw eq '}' && $tok->{type} ne 'SUBBRACE' && $prev && $prev->{raw} ne '{' ) {
                $indent-- if $indent > 0;
                $newline = 1;
                $blank   = 0;
            }
            if ( $prev && $prev->{raw} eq '{' && $prev->{type} ne 'SUBBRACE' && $raw ne '}' ) {
                $newline = 1;
                $blank   = 0;
            }
            if ( $CONTINUE{$raw} && $prev && $prev->{raw} eq '}' ) {
                $newline = 0;
                $blank   = 0;
            }
            if ( $raw eq '{' && $tok->{type} ne 'SUBBRACE' && $prev && $prev->{raw} ne ';' ) {

                # K&R: the opening brace stays on the header line.
                $newline = 0 if !$saw_newline || $prev->{raw} eq ')' || $prev->{type} eq 'KEYWORD' || $prev->{type} eq 'WORD';
                $blank   = 0;
            }
            if ($newline) {
                $out .= $self->_newline( \$at_bol, $indent, $blank );
            }
            else {
                $out .= $self->_space_before( $tok, $prev, $prevprev, $next_raw );
            }
            $out .= $raw;
            $prevprev      = $prev;
            $prev          = $tok;
            $at_bol        = 0;
            $saw_newline   = 0;
            $blank_line    = 0;
            $force_newline = 0;

            if ( $raw eq '{' && $tok->{type} ne 'SUBBRACE' ) {
                $indent++;
                $force_newline = 1 unless defined($next_raw) && $next_raw eq '}';
            }
            elsif ( $raw eq '}' && $tok->{type} ne 'SUBBRACE' ) {
                $force_newline = 1 unless defined($next_raw) && $CONTINUE{$next_raw};
            }
            elsif ( $raw eq ';' ) {
                $force_newline = 1 unless defined($next_raw) && $next_raw eq '}';
            }
            elsif ( $tok->{type} eq 'comment' ) {
                $force_newline = 1;
            }
        }
        $out .= "\n" unless $out =~ /\n\z/;
        $out =~ s/[ \t]+\z//;
        return $out;
    }

    method _newline( $at_bol_ref, $indent, $blank ) {
        my $out = $$at_bol_ref ? '' : "\n";
        $out .= "\n" if $blank && !$$at_bol_ref;
        $out .= '  ' x ( $indent * 2 );
        $$at_bol_ref = 1;
        return $out;
    }

    method _space_before( $tok, $prev, $prevprev, $next_raw ) {
        return '' unless $prev;
        my $raw  = $tok->{raw};
        my $praw = $prev->{raw};
        return ''  if $raw =~ /^[;,)\]}]$/;
        return ''  if $tok->{type} eq 'SUBBRACE';
        return ''  if $prev->{type} eq 'SUBBRACE' && $prev->{role} eq 'open';
        return ''  if $raw eq '->' || $raw eq '++' || $raw eq '--';
        return ' ' if $praw eq '{';
        return ''  if $praw eq '(' || $praw eq '[' || $praw eq '->';

        if ( $raw eq ':' ) {
            return ' ' if $praw eq ')';
            return ''  if $praw eq '(' || $praw eq ',';
            return ' ';
        }
        if ( $praw eq ':' && $prevprev && $prevprev->{raw} =~ /^[(),]$/ ) {

            # Attribute and named-parameter colons bind to the name that follows them; only a ternary colon is spaced.
            return '';
        }
        if ( $raw eq '(' ) {
            return ' ' if $prev->{type} eq 'KEYWORD' && $CONTROL{$praw};
            return '';
        }
        if ( $raw eq '{' ) {
            return ' ';
        }
        if ( $tok->{type} eq 'OP' ) {

            # Unary operators only suppress the space after themselves; spacing before an operator is always normal
            # unless the operator is a postfix/no-space form handled above.
            return ' ';
        }
        if ( $prev->{type} eq 'OP' ) {
            my $punary = ( $praw eq '!' || $praw eq '~' || $praw eq '\\' || $praw eq '++' || $praw eq '--' ) ||
                ( ( $praw eq '-' || $praw eq '+' ) && $self->_expression_start($prevprev) );

            # A prefix operator is followed immediately by its operand. Everything else spaces from its right side.
            return $punary ? '' : ' ' unless $praw eq '->';
        }
        return ' ';
    }

    method _expression_start($token) {
        return 1 unless $token;
        return 1 if $token->{type} eq 'OP' || $token->{raw} =~ /^[({;,[]$/;
        return 1
            if $token->{type} eq 'KEYWORD' &&
            $token->{raw} =~ /^(?:return|say|print|die|warn|throw|if|unless|while|until|for|foreach|given|when|exit)$/;
        return 0;
    }
} 1;
