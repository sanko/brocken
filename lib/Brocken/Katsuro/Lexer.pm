use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::Lexer v0.0.1 {
    use Carp qw[croak];
    field $source : param;
    field $filename : param = '(eval)';
    field $pod6 : param = 0;                 # opt-in: keep POD as structured tokens instead of skipping it
    field $pos  = 0;
    field $line = 1;
    field $col  = 1;
    my %KEYWORDS = map { $_ => 1 } qw[
        my our state local const type sub method class role requires adjoin has field ADJUST DESTROY package
        return exit fiber yield transfer try catch finally throw defer die warn
        if elsif else unless while until for foreach next last redo map say print
        true false True False __CLASS__ __PACKAGE__ __LINE__ __FILE__ want caller Int String Any Bool ptr int bool i1 i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64
        eq ne lt gt le ge cmp
        length
        exists
        defined
        delete
        undef
        keys values each
        push pop shift unshift splice
        grep sort
        use no require
    ];

    method lex() {
        my @tokens;
        my $len = length($source);
        while ( $pos < $len ) {
            my $remaining = substr( $source, $pos );

            # 1. Skip Whitespace & Comments
            if ( $remaining =~ /^(\s+)/ ) {
                my $matched = $1;
                $self->_advance_pos( length($matched) );
                next;
            }
            if ( $remaining =~ /^(#[^\n]*)/ ) {
                my $matched = $1;
                $self->_advance_pos( length($matched) );
                next;
            }

            # Perl data markers and POD directives are recognized only at the start of a line. By default a data marker
            # ends the compilation unit and a POD block is skipped through `=cut`. Under the Pod6 opt-in the same source
            # produces structured POD/DATA tokens; the text still stops code tokenization. Both paths go through
            # _advance_pos so later diagnostics report the real source line.
            if ( $col == 1 ) {
                if ( $pod6 && $remaining =~ /^__(?:END|DATA)__(?=\r?\n|\z)/ ) {
                    my ($marker) = $remaining =~ /^(__[A-Z]+__)/;
                    my $body = $remaining;
                    $body =~ s/^__[A-Z]+__(?:\r?\n)?//;
                    push @tokens, $self->_token( 'DATA', $marker, body => $body );
                    $self->_advance_pos( length($remaining) );
                    last;
                }
                last if !$pod6 && $remaining =~ /^__(?:END|DATA)__(?=\r?\n|\z)/;
                if ( $remaining =~ /^=[A-Za-z]/ ) {
                    if ($pod6) {
                        my $pod = $self->_lex_pod6($remaining);
                        if ($pod) {
                            push @tokens, @{ $pod->{tokens} };
                            $self->_advance_pos( $pod->{consumed} );
                            next;
                        }
                    }
                    my $offset = 0;
                    my $skip   = length($remaining);
                    my $len    = length($remaining);
                    while ( $offset < $len ) {
                        my $newline = index( $remaining, "\n", $offset );
                        my $end     = $newline < 0 ? $len : $newline + 1;
                        my $text    = substr( $remaining, $offset, $end - $offset );
                        $offset     = $end;
                        if ( $text =~ /^=cut\b/ ) {
                            $skip = $offset;
                            last;
                        }
                    }
                    $self->_advance_pos($skip);
                    next;
                }
            }

            # A version literal, as written after `package NAME`: a v-string (`v1.2.3`) or a dotted decimal with three
            # or more parts (`1.0.0`). It must precede the identifier and number rules, which would otherwise split it.
            if ( $remaining =~ /^(v\d+(?:\.\d+)+|\d+(?:\.\d+){2,})/ ) {
                push @tokens, $self->_token( 'VERSION', $1 );
                $self->_advance_pos( length($1) );
                next;
            }

            # Perl's quote-like operators win over the identifier rule: `q(...)`, `qq{...}` and `qw/.../` are string and
            # list literals, not calls to subs named q/qq/qw. The operator must be followed by a supported delimiter --
            # `q => 1` stays a bareword hash key instead of being mistaken for a quote.
            if ( $remaining =~ /^(q|qq|qw)(?![\w])/ ) {
                my $quoted = $self->_lex_quote_like( $1, $remaining );
                if ($quoted) {
                    push @tokens, $quoted->{token};
                    $self->_advance_pos( $quoted->{length} );
                    next;
                }
            }

            # `m//` is the first regex spelling: a compile-time literal pattern used by `=~`/`!~`. `qr//` and `s///` are
            # recognized only so they can report an explicit "not supported yet" diagnostic instead of degrading into
            # a confusing sequence of ordinary operators. A parenthesized spelling stays an ordinary identifier:
            # existing Brocken source uses `sub m()` / `method m()` extensively, and `m(...)` is not needed by the
            # literal slice.
            if ( $remaining =~ /^(m|qr|s)(?![\w])(?![ \t]*\()/ ) {
                my $quoted = $self->_lex_regex_like( $1, $remaining );
                if ($quoted) {
                    push @tokens, $quoted->{token};
                    $self->_advance_pos( $quoted->{length} );
                    next;
                }
            }
            if ( $remaining =~ /^([\$@%]?[a-zA-Z_]\w*(?:::[a-zA-Z_]\w*)*)/ ) {
                my $val  = $1;
                my $type = 'IDENT';
                if ( exists $KEYWORDS{$val} ) {
                    $type = 'KEYWORD';
                }
                elsif ( $val =~ /^[\$@%]/ ) {
                    $type = 'VAR';
                }
                push @tokens, $self->_token( $type, $val );
                $self->_advance_pos( length($val) );
                next;
            }

            # Under Pod6, `$=pod` is one opaque table-handle token. Without the opt-in it stays the reserved `$=` punctuation
            # special followed by an identifier, so the ordinary "reserved but not implemented" diagnostic is unchanged.
            if ( $pod6 && $remaining =~ /^\$=(?=pod(?![\w:]))/ ) {
                push @tokens, $self->_token( 'SPECIAL', '$=pod' );
                $self->_advance_pos( 5 );
                next;
            }

            # Perl's punctuation special variables (`$$`, `$!`, `$@`, `$?`, `$0`, `$.`, `$/`, `$^X`, ...). A `$`
            # directly followed by punctuation -- or by a caret variable's letter, or by digits -- is one reserved
            # token, kept whole so the special-variable registry can decide whether Brocken supports it. Without this
            # the sigil would fall through to the operator rule and surface as a lexical error instead of the clear
            # "reserved but not implemented" compile error the spec asks for. The identifier rule above runs first, so
            # `$x`, `$_` and `$Brocken::x` are untouched.
            if ( $remaining =~ /^(\$\$|\$\^[A-Za-z]|\$[0-9]+|\$[^\w\s])/ ) {
                push @tokens, $self->_token( 'SPECIAL', $1 );
                $self->_advance_pos( length($1) );
                next;
            }

            # 3. Match Numbers. Historical Perl spellings are recognized ahead of the decimal rule: `0b...`, `0x...`,
            # leading-zero octal, and underscores between digits. The underscore is only a separator -- it is removed
            # before the value is computed, while the token still advances over the full source spelling.
            if ( $remaining =~ /^(0[bB]([01](?:_?[01])*))/ ) {
                my ( $raw, $digits ) = ( $1, $2 );
                push @tokens, $self->_token( 'NUM', $self->_integer_value( $digits, 2 ) );
                $self->_advance_pos( length($raw) );
                next;
            }
            if ( $remaining =~ /^(0[xX]([0-9a-fA-F](?:_?[0-9a-fA-F])*))/ ) {
                my ( $raw, $digits ) = ( $1, $2 );
                push @tokens, $self->_token( 'NUM', $self->_integer_value( $digits, 16 ) );
                $self->_advance_pos( length($raw) );
                next;
            }
            if ( $remaining =~ /^(0(?:_?[0-7])+)/ ) {
                my $raw  = $1;
                my $tail = substr( $remaining, length($raw) );
                croak "Invalid octal digit '$1' in numeric literal at $filename line $line, col $col"
                    if $tail =~ /^_?([89])/;
                push @tokens, $self->_token( 'NUM', $self->_integer_value( $raw, 8 ) );
                $self->_advance_pos( length($raw) );
                next;
            }

            # A leading zero makes the rest of the literal octal in Perl, so `08` and `0_8` are errors rather than
            # decimal values (or a stray `0` followed by another number). Report the bad digit where it was written.
            if ( $remaining =~ /^0(?:_?[0-7])*(_?[89])/ ) {
                my $bad = $1;
                $bad =~ tr/_//d;
                croak "Invalid octal digit '$bad' in numeric literal at $filename line $line, col $col";
            }

            # `\d+\.(?!\.)\d*` keeps `1.` a float but lets the range operator win in `0..3`: without the lookahead the
            # leading `\d+\.\d*` would eat `0.` as a float and leave `.3` as a second one. Integer parts and fractions
            # accept Perl-style separators, so `1_000.5` is one FLOAT token.
            if ( $remaining =~ /^((?:(?:\d(?:_?\d)*)\.(?!\.)(\d(?:_?\d)*)*|\.\d(?:_?\d)*)(?:[eE][+-]?\d+)?|\d(?:_?\d)*[eE][+-]?\d+)/ ) {
                my $raw = $1;
                ( my $clean = $raw ) =~ s/_//g;
                push @tokens, $self->_token( 'FLOAT', 0 + $clean );
                $self->_advance_pos( length($raw) );
                next;
            }
            if ( $remaining =~ /^(\d(?:_?\d)*)/ ) {
                my $raw = $1;
                push @tokens, $self->_token( 'NUM', $self->_integer_value( $raw, 10 ) );
                $self->_advance_pos( length($raw) );
                next;
            }

            # 4. Match Strings (Double or Single Quoted). The quote style rides along so the parser can interpolate
            # double-quoted strings (and `qq`) while leaving single-quoted ones untouched.
            if ( $remaining =~ /^"((?:[^"\\]|\\.)*)"/s || $remaining =~ /^'((?:[^'\\]|\\.)*)'/s ) {
                my $raw   = $1;
                my $close = substr( $remaining, 0, 1 );
                my $style = $close eq '"' ? 'double' : 'single';
                my $val   = $self->_decode_string_body($raw);
                push @tokens,
                    $self->_token( 'STRING', $val, quote => $style, raw => $raw, quote_close => $close );
                $self->_advance_pos( length($raw) + 2 );    # account for quotes
                next;
            }

            # 5. Match Operators (multi-character first)
            # Postfix dereference tokens come before `->` so `->@*` is one operator rather than `->` followed by a
            # sigil the general rules cannot lex (`@*` and `%*` have no identifier after the sigil).
            if ( $remaining
                =~ /^(->\$\*|->@\*|->%\*|->@\[|->@\{|<<=|>>=|<<|>>|<=>|==|!=|=~|!~|<=|>=|=>|->|\+\+|\-\-|\&\&|\|\|=|\|\||\/\/=|\/\/|\+=|-=|\*=|\/=|%=|\&=|\|=|\^=|\.=|\.\.\.?)/ ) {
                my $val = $1;
                push @tokens, $self->_token( 'OP', $val );
                $self->_advance_pos( length($val) );
                next;
            }
            if ( $remaining =~ /^([+\-*\/%=<>!&|^~?:.\\])/ ) {
                my $val = $1;
                push @tokens, $self->_token( 'OP', $val );
                $self->_advance_pos(1);
                next;
            }

            # 6. Match Punctuation
            if ( $remaining =~ /^([{};(),\[\]])/ ) {
                my $val = $1;
                push @tokens, $self->_token( $val, $val );
                $self->_advance_pos(1);
                next;
            }

            # Lexical Error fallback
            my $bad_char = substr( $remaining, 0, 1 );
            croak "Lexical Error: Unexpected character '$bad_char' at $filename line $line, col $col";
        }
        push @tokens, $self->_token( 'EOF', '' );
        return \@tokens;
    }

    # Structured Pod6 lexing. This is only reached under the explicit pod6 opt-in; the default path above keeps the
    # Perl-compatible "skip POD" behaviour. Each directive becomes one token carrying its source span and raw body, so
    # the parser can build a document tree without ever treating documentation text as executable source.
    method _lex_pod6($remaining) {
        my $len       = length($remaining);
        my $newline   = index( $remaining, "\n" );
        my $first_end = $newline < 0 ? $len : $newline + 1;
        my $first     = substr( $remaining, 0, $first_end );
        ( my $first_line = $first ) =~ s/\r?\n\z//;
        my ( $directive, $rest ) = $first_line =~ /^=([A-Za-z][\w-]*)\b(.*)$/;
        $rest //= '';
        $rest =~ s/^\s+//;

        # `=cut` belongs to Perl POD's skip form. In Pod6 mode it simply ends a region; `=end NAME` is consumed by the
        # matching `=begin` scanner below, but a stray one is still harmless.
        return { tokens => [], consumed => $first_end } if $directive eq 'cut' || $directive eq 'end';

        my ( $name, $config );
        if ( $directive eq 'begin' || $directive eq 'for' ) {
            ( $name, $config ) = $rest =~ /^([A-Za-z_][\w:-]*)(?:\s+(.*))?$/;
            $name   //= $directive eq 'for' ? 'para' : lc($directive);
            $config //= '';
        }
        else {
            $name   = $directive;
            $config = $rest;
        }

        # A first bare word is the block's subject (`=for method greet`); the remainder is Pod6 config. Config-only
        # forms such as `=begin data :name<defaults>` keep an empty subject and the whole `:key<value>` text as config.
        my $argument = $config;
        if ( $config =~ /^([^\s:][^\s]*)(?:\s+(.*))?$/ ) {
            $argument = $1;
            $config   = $2 // '';
        }

        my $raw_token = sub ( $body, $consumed ) {
            my $raw = substr( $remaining, 0, $consumed );
            return {
                tokens => [
                    $self->_token(
                        'POD', $raw,
                        directive => $directive,
                        name      => $name,
                        config    => $config,
                        argument  => $argument,
                        body      => $body,
                    )
                ],
                consumed => $consumed,
            };
        };

        if ( $directive eq 'begin' ) {
            my $scan     = $first_end;
            my $body     = '';
            my $consumed = $len;
            while ( $scan < $len ) {
                my $nl   = index( $remaining, "\n", $scan );
                my $end  = $nl < 0 ? $len : $nl + 1;
                my $line = substr( $remaining, $scan, $end - $scan );
                ( my $clean = $line ) =~ s/\r?\n\z//;
                if ( $clean =~ /^=end\s+\Q$name\E\b/ ) {
                    $consumed = $end;
                    last;
                }
                $body .= $line;
                $scan = $end;
            }
            return $raw_token->( $body, $consumed );
        }

        # Single-line directives own one paragraph, so a blank line returns to code. That is what lets a declarator doc
        # attach to the next declaration and keeps unknown directives opaque instead of swallowing later source text.
        # Heading text lives on the directive line; other bodies start on the following line.
        my $body = $directive =~ /^head\d+$/ ? "$rest\n" : '';
        my $scan = $first_end;
        while ( $scan < $len ) {
            my $nl   = index( $remaining, "\n", $scan );
            my $end  = $nl < 0 ? $len : $nl + 1;
            my $line = substr( $remaining, $scan, $end - $scan );
            last if $line =~ /^=[A-Za-z]/ || $line =~ /^\s*$/;
            $body .= $line;
            $scan = $end;
        }
        return $raw_token->( $body, $scan );
    }

    # Lex one of Perl's quote-like operators at the current position. Returns the token and how many characters of
    # $remaining it consumed, or undef when the next character is not a supported delimiter. Balanced delimiters nest,
    # and an escaped delimiter never closes the literal.
    method _lex_quote_like( $op, $remaining, %opt ) {
        my $cursor = length($op);
        $cursor++ while substr( $remaining, $cursor, 1 ) =~ /[ \t]/;
        return undef if substr( $remaining, $cursor, 2 ) eq '=>';

        my $delim = substr( $remaining, $cursor, 1 );
        return undef unless defined $delim && $delim =~ m{^[\(\{\[\<\|\!\#~/'"]$};

        my %paired  = ( '(' => ')', '{' => '}', '[' => ']', '<' => '>' );
        my $close   = $paired{$delim} // $delim;
        my @body;
        my $depth = 0;
        my $i     = $cursor + 1;
        my $len   = length($remaining);
        while ( $i < $len ) {
            my $ch = substr( $remaining, $i, 1 );
            if ( $ch eq '\\' && $i + 1 < $len ) {
                push @body, $ch, substr( $remaining, $i + 1, 1 );
                $i += 2;
                next;
            }
            if ( $paired{$delim} && $ch eq $delim ) {
                $depth++;
                push @body, $ch;
                $i++;
                next;
            }
            if ( $ch eq $close ) {
                last if !$paired{$delim} || $depth == 0;
                $depth--;
                push @body, $ch;
                $i++;
                next;
            }
            push @body, $ch;
            $i++;
        }
        croak "Unterminated " . ( $opt{label} // "'$op' quote-like literal" ) . " at $filename line $line, col $col"
            if $i >= $len;

        my $raw = join '', @body;
        my $decoded = $opt{decode}
            ? $opt{decode}->( $raw, $delim, $close )
            : $self->_decode_string_body( $raw, { $delim => $delim, $close => $close } );
        my $consumed = $i + 1;
        if ( $opt{token_type} ) {
            return {
                token => $self->_token(
                    $opt{token_type}, $decoded,
                    op          => $op,
                    pattern     => $decoded,
                    raw         => $raw,
                    delim       => $delim,
                    quote_close => $close
                ),
                length => $consumed
            };
        }
        if ( $op eq 'qw' ) {
            ( my $words = $decoded ) =~ s/\\(\s)/$1/g;
            my @words = grep { length } split /\s+/, $words;
            return { token => $self->_token( 'QW', \@words, quote => 'single' ), length => $consumed };
        }
        return {
            token => $self->_token(
                'STRING', $decoded,
                quote       => $op eq 'qq' ? 'double' : 'single',
                raw         => $raw,
                quote_close => $close
            ),
            length => $consumed
        };
    }

    # Lex the first regex-like literal at the current position. `m//` produces a REGEX token whose value is the literal
    # pattern; `qr//` and `s///` are recognized but rejected immediately so historical source gets a named diagnostic.
    # The raw body is kept until the optional edge anchors are split off, so `^` and `$` are anchors only at those edges.
    method _lex_regex_like( $op, $remaining ) {
        my $quoted = $self->_lex_quote_like(
            $op, $remaining,
            token_type => $op eq 'm' ? 'REGEX' : 'REGEX_UNSUPPORTED',
            label      => $op eq 's' ? 'substitution pattern' : 'regex literal',
            decode     => $op eq 'm' ? sub { $_[0] } : undef
        );
        return undef unless $quoted;

        my $cursor = $quoted->{length};
        my ($flags) = substr( $remaining, $cursor ) =~ /^([A-Za-z]+)/;
        $cursor += length($flags) if defined $flags;

        if ( $op eq 'qr' || $op eq 's' ) {
            my $spelling = $op eq 'qr' ? 'qr//' : 's///';
            croak "The '$spelling' operator is not supported yet at $filename line $line, col $col";
        }
        croak "Regex modifiers are not supported yet (found '$flags') at $filename line $line, col $col"
            if defined $flags && length $flags;

        my $token = $quoted->{token};
        my ( $body, $anchored_start, $anchored_end ) = $self->_split_regex_anchors( $token->{raw} );
        my $pattern = $self->_decode_regex_body( $body, $token->{delim}, $token->{quote_close} );
        $token->{value}          = $pattern;
        $token->{pattern}        = $pattern;
        $token->{anchored_start} = $anchored_start;
        $token->{anchored_end}   = $anchored_end;
        $token->{flags}          = '';
        return { token => $token, length => $cursor };
    }

    # Split the supported edge anchors from a raw regex body. Only a leading `^` and a trailing `$` are structural;
    # escaped anchors stay literal bytes, and any other anchor is left for the decoder's explicit diagnostic. Counting
    # preceding backslashes keeps `\$` literal while `\\$` ends with a real anchor.
    method _split_regex_anchors($raw) {
        my $body           = $raw;
        my $anchored_start = 0;
        my $anchored_end   = 0;
        if ( length $body && substr( $body, 0, 1 ) eq '^' ) {
            $anchored_start = 1;
            $body = substr( $body, 1 );
        }
        if ( length $body && substr( $body, -1, 1 ) eq '$' ) {
            my $backslashes = 0;
            for ( my $i = length($body) - 2; $i >= 0 && substr( $body, $i, 1 ) eq '\\'; $i-- ) {
                $backslashes++;
            }
            if ( $backslashes % 2 == 0 ) {
                $anchored_end = 1;
                $body = substr( $body, 0, -1 );
            }
        }
        return ( $body, $anchored_start, $anchored_end );
    }

    # Decode a literal regex body. Metacharacters are not implemented yet, so an unescaped one is a compile error rather
    # than being silently treated as literal text. An escaped metacharacter, delimiter, or backslash means its literal
    # byte; the small control escapes match the string-literal spellings Brocken already accepts.
    method _decode_regex_body( $raw, $delim, $close ) {
        my %control = ( n => "\n", t => "\t", r => "\r", f => "\f" );
        my %meta    = map { $_ => 1 } split //, '.^$*+?()[]{}|';
        my @out;
        my $i   = 0;
        my $len = length $raw;
        while ( $i < $len ) {
            my $ch = substr( $raw, $i, 1 );
            if ( $ch eq '\\' ) {
                croak "A regex pattern cannot end with a backslash at $filename line $line, col $col"
                    if $i + 1 >= $len;
                my $esc = substr( $raw, $i + 1, 1 );
                $i += 2;
                if ( $esc eq $delim || $esc eq $close || $esc eq '\\' || $esc eq '/' || $meta{$esc} ) {
                    push @out, $esc;
                    next;
                }
                if ( exists $control{$esc} ) {
                    push @out, $control{$esc};
                    next;
                }
                if ( $esc eq '0' ) {
                    croak "NUL bytes are not supported in regex patterns at $filename line $line, col $col";
                }
                croak "Unsupported regex escape '\\$esc' at $filename line $line, col $col";
            }
            if ( $meta{$ch} ) {
                croak "Brocken regular expressions support literal patterns only; unsupported metacharacter '$ch' at "
                    . "$filename line $line, col $col";
            }
            if ( $ch eq "\0" ) {
                croak "NUL bytes are not supported in regex patterns at $filename line $line, col $col";
            }
            push @out, $ch;
            $i++;
        }
        return join '', @out;
    }

    # Decode the backslash escapes inside a string body. Extra mappings let a quote-like delimiter escape itself.
    method _decode_string_body( $raw, $extra = {} ) {
        my %esc = ( 'n' => "\n", 't' => "\t", 'r' => "\r", '0' => "\0", '\\' => "\\", '"' => '"', "'" => "'", %$extra );
        $raw =~ s{\\(.)}{ $esc{$1} // "\\$1" }ges;
        return $raw;
    }

    # Compute an integer literal's value after separators have been stripped. Small values stay plain Perl scalars so
    # the parser's constant folder keeps its existing shape; only genuinely wide literals become Math::BigInt objects.
    method _integer_value( $digits, $base ) {
        my $clean = $digits;
        $clean =~ tr/_//d;
        if ( $base == 16 ) {
            return length($clean) > 8 ? do { require Math::BigInt; Math::BigInt->from_hex($clean) } : hex($clean);
        }
        if ( $base == 2 ) {
            return length($clean) > 18 ? do { require Math::BigInt; Math::BigInt->from_bin($clean) } : oct("0b$clean");
        }
        if ( $base == 8 ) {
            return length($clean) > 18 ? do { require Math::BigInt; Math::BigInt->from_oct($clean) } : oct("0$clean");
        }
        return length($clean) > 18 ? do { require Math::BigInt; Math::BigInt->new($clean) } : $clean;
    }

    method _token( $type, $val, %extra ) {
        return { type => $type, value => $val, line => $line, col => $col, %extra };
    }

    method _advance_pos($count) {
        for ( 1 .. $count ) {
            my $char = substr( $source, $pos++, 1 );
            if ( $char eq "\n" ) {
                $line++;
                $col = 1;
            }
            else {
                $col++;
            }
        }
    }
} 1;
