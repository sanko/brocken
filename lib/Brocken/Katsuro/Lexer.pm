use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::Lexer v0.0.1 {
    use Carp qw[croak];
    field $source : param;
    field $filename : param = '(eval)';
    field $pod6 : param = 0;                 # opt-in: keep POD as structured tokens instead of skipping it
    field $regex_capture_count = 0;          # capture groups seen while compiling the current regex body
    field $pos  = 0;
    field $line = 1;
    field $col  = 1;
    my %KEYWORDS = map { $_ => 1 } qw[
        my our state local const type sub method class role requires adjoin has field ADJUST DESTROY package
        return exit fiber yield transfer try catch finally throw defer die warn
        if elsif else unless while until for foreach next last redo map say print
        true false True False __CLASS__ __PACKAGE__ __LINE__ __FILE__ want caller Int String Any Bool chan channel ptr thread shared mutex condvar rwlock barrier once semaphore lock read_lock write_lock permit guard handoff parallel rendezvous cancellation cancel int bool i1 i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64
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

            # `m//` and `s///` are compile-time literal spellings used by `=~`/`!~`; `qr//` produces an immutable
            # compiled-regex descriptor that can be stored in a native `ptr` scalar and reused. A parenthesized spelling
            # stays an ordinary identifier: existing Brocken source uses `sub m()` / `method m()` extensively, and
            # parenthesized regex-like spellings are not needed by this slice.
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

    # Lex one regex-like literal at the current position. `m//` produces a REGEX token, `s///` a SUBST token, and `qr//`
    # a COMPILED_REGEX token; all three carry a compile-time literal pattern and the same canonical metadata. A
    # substitution's second body is decoded as a literal string and may not interpolate: `$` and `@` must be escaped to
    # appear as replacement bytes. The supported modifiers are `i`, `m`, `s`, and `x`, canonicalized in that order. `/x`
    # is folded into the pattern body here, while `/i`, `/m`, and `/s` are carried to the runtime matcher as a bitmask.
    # The raw pattern is kept until the optional edge anchors are split off, so `^` and `$` are anchors only at those
    # edges.
    method _lex_regex_like( $op, $remaining ) {
        my $substitution = $op eq 's';
        my $quoted = $self->_lex_quote_like(
            $op, $remaining,
            token_type => $op eq 'qr' ? 'COMPILED_REGEX' : ( $substitution ? 'SUBST' : 'REGEX' ),
            label      => $substitution ? 'substitution pattern' : ( $op eq 'qr' ? 'compiled regex literal' : 'regex literal' ),
            decode     => sub { $_[0] }
        );
        return undef unless $quoted;

        my $cursor = $quoted->{length};
        my $replacement;
        my $pattern_var;
        if ($substitution) {
            # A substitution pattern that is exactly a scalar name denotes a compiled descriptor at runtime. Keep the
            # name rather than compiling those bytes as a literal regex, just as Perl treats `s/$re/.../` as a dynamic
            # pattern. Only simple `$name` spellings are admitted in this slice; `${name}` and interpolation stay
            # deferred with the rest of the string-eval work.
            my $raw_pattern = $quoted->{token}{raw};
            $pattern_var = $raw_pattern
                if $raw_pattern =~ /^\$([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)$/;
        }
        if ($substitution) {
            # `_lex_quote_like` skips the operator at the front, so re-prefix it to the tail rather than teaching the
            # quote scanner about an arbitrary starting offset. With a non-paired delimiter the pattern's closing byte
            # is also the replacement's opening byte, so that byte has to be reinserted in the synthetic tail; paired
            # delimiters already carry their own replacement opener.
            my $token_delim = $quoted->{token}{delim};
            my $inserted    = $quoted->{token}{quote_close} eq $token_delim ? 1 : 0;
            my $tail        = $op . ( $inserted ? $token_delim : '' ) . substr( $remaining, $cursor );
            my $quoted_replacement = $self->_lex_quote_like(
                $op, $tail,
                label  => 'substitution replacement',
                decode => sub {
                    $self->_decode_string_body( $_[0], { $_[1] => $_[1], $_[2] => $_[2], '$' => '$', '@' => '@' } );
                }
            );
            return undef unless $quoted_replacement;

            my $raw = $quoted_replacement->{token}{raw};
            my $i   = 0;
            while ( $i < length($raw) ) {
                my $ch = substr( $raw, $i, 1 );
                if ( $ch eq '\\' ) { $i += 2; next; }
                croak "Substitution replacement interpolation is not supported yet at $filename line $line, col $col"
                    if $ch eq '$' || $ch eq '@';
                $i++;
            }
            $replacement = $quoted_replacement->{token}{value};
            croak "Substitution replacement may not contain a NUL byte at $filename line $line, col $col"
                if index( $replacement, "\0" ) >= 0;
            $cursor += $quoted_replacement->{length} - length($op) - $inserted;
        }

        my ($flag_text) = substr( $remaining, $cursor ) =~ /^([A-Za-z]+)/;
        $cursor += length($flag_text) if defined $flag_text;

        my %modifier;
        if ( defined $flag_text && length $flag_text ) {
            for my $letter ( split //, $flag_text ) {
                croak "Regex modifiers are not supported yet (found '$flag_text') at $filename line $line, col $col"
                    unless $letter =~ /^[imsx]$/;
                $modifier{$letter} = 1;
            }
        }
        my $flags = join '', grep { $modifier{$_} } qw(i m s x);
        croak "Substitution pattern variables cannot carry modifiers yet at $filename line $line, col $col"
            if defined $pattern_var && length $flags;

        my $token = $quoted->{token};
        my ( $pattern, $program, $needs_matcher, $start, $capture_count );
        my ( $anchored_start, $anchored_end ) = ( 0, 0 );
        if ( defined $pattern_var ) {
            $pattern       = $pattern_var;
            $program       = '';
            $needs_matcher = 0;
            $start         = 0;
            $capture_count = 0;
        }
        else {
            my $body = $token->{raw};
            $body = $self->_strip_extended_regex_body($body) if $modifier{x};
            my ( $anchored_body, $start_anchor, $end_anchor ) = $self->_split_regex_anchors($body);
            ( $anchored_start, $anchored_end ) = ( $start_anchor, $end_anchor );
            ( $pattern, $program, $needs_matcher, $start )
                = $self->_compile_regex_body( $anchored_body, $token->{delim}, $token->{quote_close} );
            $needs_matcher = 1
                if $modifier{i} || ( $modifier{m} && ( $anchored_start || $anchored_end ) );
            $capture_count = $regex_capture_count;
        }
        $token->{value}          = $pattern;
        $token->{pattern}        = $pattern;
        $token->{program}        = $program;
        $token->{needs_matcher}  = $needs_matcher;
        $token->{start}          = $start;
        $token->{anchored_start} = $anchored_start;
        $token->{anchored_end}   = $anchored_end;
        $token->{flags}          = $flags;
        $token->{capture_count}  = $capture_count;
        $token->{pattern_var}    = $pattern_var if defined $pattern_var;
        $token->{replacement}    = $replacement if $substitution;
        return { token => $token, length => $cursor };
    }

    # Under /x, unescaped whitespace and `#` comments outside character classes are ignored before the pattern is parsed.
    # Escaped whitespace and escaped `#` become literal bytes, so `_parse_regex_unit` still sees a plain atom. Class bodies
    # keep their bytes verbatim because whitespace and `#` are significant there in this slice.
    method _strip_extended_regex_body($raw) {
        my $out        = '';
        my $in_class   = 0;
        my $in_comment = 0;
        my $i          = 0;
        my $len        = length $raw;
        while ( $i < $len ) {
            my $ch = substr( $raw, $i, 1 );
            if ($in_comment) {
                $in_comment = 0 if $ch eq "\n";
                $i++;
                next;
            }
            if ( $ch eq '\\' && $i + 1 < $len ) {
                my $next = substr( $raw, $i + 1, 1 );
                $out .= ( $next =~ /\s/ || $next eq '#' ) ? $next : $ch . $next;
                $i += 2;
                next;
            }
            if ( !$in_class && $ch eq '#' ) {
                $in_comment = 1;
                $i++;
                next;
            }
            if ( $ch eq '[' ) {
                $in_class = 1;
                $out .= $ch;
                $i++;
                next;
            }
            if ( $ch eq ']' && $in_class ) {
                $in_class = 0;
                $out .= $ch;
                $i++;
                next;
            }
            if ( !$in_class && $ch =~ /\s/ ) {
                $i++;
                next;
            }
            $out .= $ch;
            $i++;
        }
        return $out;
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

    # Compile a regex body into a display form and a printable byte program. The parser builds a tiny syntax tree first,
    # then the assembler threads every node's successor explicitly. Records are 13 bytes: `L`, `D`, and `B` atoms carry
    # an argument byte, repetition metadata, and a 24-bit successor; `S` carries two 24-bit branch targets; `E` ends a
    # successful match, `F` ends a failed one, `G` opens or closes a capture (its argument is index*2 or index*2+1), and
    # `C` clears the captures inside one quantified iteration so a later iteration that skips a group forgets it. `C`
    # carries a nine-bit capture mask in its first three argument bytes. A `B` record is followed by its 256-byte bitmap.
    # Backward assembly
    # makes branches and quantifier loops share successors without a runtime stack, so alternation and grouping need no
    # second helper.
    method _compile_regex_body( $raw, $delim, $close ) {
        $regex_capture_count = 0;
        my $i = 0;
        my $root = $self->_parse_regex_alternation( $raw, \$i, $delim, $close, 0 );
        croak "Unmatched ')' in regex pattern at $filename line $line, col $col"
            if $i < length($raw) && substr( $raw, $i, 1 ) eq ')';
        my ( $program, $start ) = $self->_emit_regex_program($root);
        my $needs_matcher = $self->_regex_is_plain_literal($root) ? 0 : 1;
        return ( $self->_regex_display($root), $program, $needs_matcher, $start );
    }

    # Parse one alternation level. A single branch collapses to its sequence node so plain literals keep their old tree.
    method _parse_regex_alternation( $raw, $i, $delim, $close, $in_group ) {
        my @branches;
        while (1) {
            push @branches, $self->_parse_regex_sequence( $raw, $i, $delim, $close, $in_group );
            last unless $$i < length($raw) && substr( $raw, $$i, 1 ) eq '|';
            $$i++;
        }
        return @branches == 1 ? $branches[0] : { kind => 'alt', branches => \@branches };
    }

    method _parse_regex_sequence( $raw, $i, $delim, $close, $in_group ) {
        my @items;
        my $len = length $raw;
        while ( $$i < $len ) {
            my $ch = substr( $raw, $$i, 1 );
            last if $ch eq '|' || ( $ch eq ')' && $in_group );
            if ( $ch =~ /^[*+?]$/ ) {
                croak "Regex quantifier '$ch' has nothing to repeat at $filename line $line, col $col";
            }
            if ( $ch eq '{' ) {
                croak "Regex quantifier has nothing to repeat at $filename line $line, col $col";
            }
            croak "Unmatched ')' in regex pattern at $filename line $line, col $col" if $ch eq ')';

            my $unit = $self->_parse_regex_unit( $raw, $i, $delim, $close );
            my $quant = $self->_parse_regex_quantifier( $raw, $i );
            if ($quant) {
                croak "Regex quantifiers cannot repeat a pattern that matches the empty string at $filename line $line, col $col"
                    if $quant->{max} == 255 && $self->_regex_min_width($unit) == 0;
                $unit = { kind => 'quant', node => $unit, %$quant };
            }
            push @items, $unit;
        }
        return { kind => 'empty' } unless @items;
        return $items[0] if @items == 1;
        return { kind => 'seq', items => \@items };
    }

    method _parse_regex_unit( $raw, $i, $delim, $close ) {
        my $ch  = substr( $raw, $$i, 1 );
        my $len = length $raw;
        if ( $ch eq '\\' ) {
            croak "A regex pattern cannot end with a backslash at $filename line $line, col $col"
                if $$i + 1 >= $len;
            my $esc  = substr( $raw, $$i + 1, 1 );
            my $item = $self->_regex_escape_item( $esc, $delim, $close );
            $$i += 2;
            return $item->{kind} eq 'class'
                ? { kind => 'atom', type => 'B', bitmap => $item->{bits}, display => $item->{display} }
                : { kind => 'atom', type => 'L', arg => $item->{byte}, display => $item->{display} };
        }
        if ( $ch eq '[' ) {
            my ( $bits, $next, $display ) = $self->_parse_regex_class( $raw, $$i, $delim, $close );
            $$i = $next;
            return { kind => 'atom', type => 'B', bitmap => $bits, display => $display };
        }
        if ( $ch eq '.' ) {
            $$i++;
            return { kind => 'atom', type => 'D', display => '.' };
        }
        if ( $ch eq '(' ) {
            if ( $$i + 1 < $len && substr( $raw, $$i + 1, 1 ) eq '?' ) {
                if ( $$i + 2 < $len && substr( $raw, $$i + 2, 1 ) eq ':' ) {
                    $$i += 3;
                    my $body = $self->_parse_regex_alternation( $raw, $i, $delim, $close, 1 );
                    croak "Unterminated regex group at $filename line $line, col $col"
                        unless $$i < $len && substr( $raw, $$i, 1 ) eq ')';
                    $$i++;
                    return { kind => 'group', body => $body };
                }
                croak "Brocken regular expressions do not support group modifiers yet at $filename line $line, col $col";
            }
            $regex_capture_count++;
            croak "Regex patterns support at most 9 capture groups at $filename line $line, col $col"
                if $regex_capture_count > 9;
            my $index = $regex_capture_count;
            $$i++;
            my $body = $self->_parse_regex_alternation( $raw, $i, $delim, $close, 1 );
            croak "Unterminated regex group at $filename line $line, col $col"
                unless $$i < $len && substr( $raw, $$i, 1 ) eq ')';
            $$i++;
            return { kind => 'group', body => $body, capture => $index };
        }
        croak "Brocken regular expressions do not support '$ch' yet at $filename line $line, col $col"
            if $ch eq '^' || $ch eq '$';
        croak "NUL bytes are not supported in regex patterns at $filename line $line, col $col" if $ch eq "\0";
        croak "Regex patterns accept bytes only at $filename line $line, col $col" if ord($ch) > 255;
        $$i++;
        return { kind => 'atom', type => 'L', arg => ord($ch), display => $ch };
    }

    method _parse_regex_quantifier( $raw, $i ) {
        return undef if $$i >= length($raw);
        my $q = substr( $raw, $$i, 1 );
        my ( $min, $max, $suffix, $next );
        if ( $q eq '*' ) {
            ( $min, $max, $suffix, $next ) = ( 0, 255, '*', $$i + 1 );
        }
        elsif ( $q eq '+' ) {
            ( $min, $max, $suffix, $next ) = ( 1, 255, '+', $$i + 1 );
        }
        elsif ( $q eq '?' ) {
            ( $min, $max, $suffix, $next ) = ( 0, 1, '?', $$i + 1 );
        }
        elsif ( $q eq '{' ) {
            my $end = index( $raw, '}', $$i + 1 );
            croak "Unterminated regex quantifier at $filename line $line, col $col" if $end < 0;
            my $spec = substr( $raw, $$i + 1, $end - $$i - 1 );
            croak "Invalid regex quantifier '{$spec}' at $filename line $line, col $col"
                unless $spec =~ /^\d+(?:,(?:\d*)?)?$/;
            my ( $lo, $hi ) = split /,/, $spec, 2;
            $min = 0 + $lo;
            $max = !defined $hi ? $min : ( $hi eq '' ? 255 : 0 + $hi );
            croak "Regex repetition counts are limited to 254 in this slice at $filename line $line, col $col"
                if $min > 254 || ( defined $hi && $hi ne '' && $max > 254 );
            croak "Regex quantifier maximum $max is below minimum $min at $filename line $line, col $col"
                if $max != 255 && $max < $min;
            ( $suffix, $next ) = ( '{' . $spec . '}', $end + 1 );
        }
        else {
            return undef;
        }
        croak "Regex quantifiers cannot be stacked at $filename line $line, col $col"
            if $next < length($raw) && substr( $raw, $next, 1 ) =~ /^[*+?{]$/;
        $$i = $next;
        return { min => $min, max => $max, suffix => $suffix };
    }

    method _regex_min_width($node) {
        return 0 unless $node;
        my $kind = $node->{kind};
        return 0 if $kind eq 'empty';
        return 1 if $kind eq 'atom';
        return $self->_regex_min_width( $node->{body} ) if $kind eq 'group';
        if ( $kind eq 'seq' ) {
            my $width = 0;
            $width += $self->_regex_min_width($_) for $node->{items}->@*;
            return $width;
        }
        if ( $kind eq 'alt' ) {
            my $width;
            for my $branch ( $node->{branches}->@* ) {
                my $candidate = $self->_regex_min_width($branch);
                $width = $candidate if !defined $width || $candidate < $width;
            }
            return $width // 0;
        }
        if ( $kind eq 'quant' ) {
            return $self->_regex_min_width( $node->{node} ) * $node->{min};
        }
        return 0;
    }

    # Bitmask of capture groups anywhere below a node. A quantified node uses it to clear every capture it contains at
    # the start of each iteration; Perl forgets a capture when a later repetition takes a branch that skips it.
    method _regex_capture_mask($node) {
        return 0 unless $node;
        my $kind = $node->{kind};
        if ( $kind eq 'group' ) {
            my $mask = $self->_regex_capture_mask( $node->{body} );
            return $mask | ( 1 << ( $node->{capture} - 1 ) ) if $node->{capture};
            return $mask;
        }
        if ( $kind eq 'seq' ) {
            my $mask = 0;
            $mask |= $self->_regex_capture_mask($_) for $node->{items}->@*;
            return $mask;
        }
        if ( $kind eq 'alt' ) {
            my $mask = 0;
            $mask |= $self->_regex_capture_mask($_) for $node->{branches}->@*;
            return $mask;
        }
        return $self->_regex_capture_mask( $node->{node} ) if $kind eq 'quant';
        return 0;
    }

    method _regex_is_plain_literal($node) {
        return 1 if $node->{kind} eq 'empty';
        return 1 if $node->{kind} eq 'atom' && $node->{type} eq 'L';
        return 0 unless $node->{kind} eq 'seq';
        for my $item ( $node->{items}->@* ) {
            return 0 unless $item->{kind} eq 'atom' && $item->{type} eq 'L';
        }
        return 1;
    }

    method _regex_display($node) {
        my $kind = $node->{kind};
        return '' if $kind eq 'empty';
        return $node->{display} if $kind eq 'atom';
        if ( $kind eq 'group' ) {
            my $body = $self->_regex_display( $node->{body} );
            return $node->{capture} ? '(' . $body . ')' : '(?:' . $body . ')';
        }
        return join( '|', map { $self->_regex_display($_) } $node->{branches}->@* ) if $kind eq 'alt';
        return join( '', map { $self->_regex_display($_) } $node->{items}->@* ) if $kind eq 'seq';
        return $self->_regex_display( $node->{node} ) . $node->{suffix} if $kind eq 'quant';
        croak "Unknown regex node '$kind' at $filename line $line, col $col";
    }

    method _emit_regex_program($root) {
        my @records;
        my $pos = 0;
        $self->_regex_emit_record( 'F' . ( '0' x 12 ), \@records, \$pos );
        my ( $end ) = $self->_regex_emit_record( 'E' . ( '0' x 12 ), \@records, \$pos );
        my $start = $self->_compile_regex_node( $root, $end, \@records, \$pos );
        return ( join( '', @records ), $start );
    }

    method _regex_emit_record( $record, $records, $pos ) {
        my $address = $$pos;
        my $index   = scalar @$records;
        push @$records, $record;
        $$pos += length($record);
        return ( $address, $index );
    }

    method _regex_emit_atom( $atom, $next, $records, $pos ) {
        my $arg = $atom->{type} eq 'L' ? $atom->{arg} : 0;
        my $record = sprintf( '%s%02X%02X%02X%06X', $atom->{type}, $arg, 1, 1, $next );
        $record .= $atom->{bitmap} if $atom->{type} eq 'B';
        my ( $address ) = $self->_regex_emit_record( $record, $records, $pos );
        return $address;
    }

    method _regex_emit_split( $first, $second, $records, $pos ) {
        return $self->_regex_emit_record( sprintf( 'S%06X%06X', $first, $second ), $records, $pos );
    }

    method _regex_emit_clear( $mask, $next, $records, $pos ) {
        my ($address) = $self->_regex_emit_record(
            sprintf( 'C%02X%01X%01X%02X%06X', $mask & 0xff, ( $mask >> 8 ) & 0xff, 1, 1, $next ),
            $records, $pos
        );
        return $address;
    }

    method _compile_regex_node( $node, $next, $records, $pos ) {
        my $kind = $node->{kind};
        return $next if $kind eq 'empty';
        if ( $kind eq 'group' ) {
            return $self->_compile_regex_node( $node->{body}, $next, $records, $pos ) unless $node->{capture};
            my $arg     = ( $node->{capture} - 1 ) * 2;
            my ($close) = $self->_regex_emit_record(
                sprintf( 'G%02X%02X%02X%06X', $arg + 1, 1, 1, $next ), $records, $pos
            );
            my $start = $self->_compile_regex_node( $node->{body}, $close, $records, $pos );
            my ($open) = $self->_regex_emit_record(
                sprintf( 'G%02X%02X%02X%06X', $arg, 1, 1, $start ), $records, $pos
            );
            return $open;
        }
        if ( $kind eq 'atom' ) {
            return $self->_regex_emit_atom( $node, $next, $records, $pos );
        }
        if ( $kind eq 'seq' ) {
            my $address = $next;
            $address = $self->_compile_regex_node( $_, $address, $records, $pos )
                for reverse $node->{items}->@*;
            return $address;
        }
        if ( $kind eq 'alt' ) {
            my $address = 0;    # F -- every branch failed
            for my $branch ( reverse $node->{branches}->@* ) {
                my ( $split, $index ) = $self->_regex_emit_split( 0, $address, $records, $pos );
                my $start = $self->_compile_regex_node( $branch, $next, $records, $pos );
                $records->[$index] = sprintf( 'S%06X%06X', $start, $address );
                $address = $split;
            }
            return $address;
        }
        if ( $kind eq 'quant' ) {
            return $self->_compile_regex_quantifier( $node, $next, $records, $pos );
        }
        croak "Unknown regex node '$kind' at $filename line $line, col $col";
    }

    method _compile_regex_quantifier( $node, $next, $records, $pos ) {
        my ( $child, $min, $max ) = ( $node->{node}, $node->{min}, $node->{max} );
        return $self->_compile_regex_node( $child, $next, $records, $pos )
            if $min == 1 && $max == 1;

        my $mask = $self->_regex_capture_mask($child);
        if ( $max == 255 ) {
            my ( $split, $index ) = $self->_regex_emit_split( 0, $next, $records, $pos );
            my $start = $self->_compile_regex_node( $child, $split, $records, $pos );
            $start = $self->_regex_emit_clear( $mask, $start, $records, $pos ) if $mask;
            $records->[$index] = sprintf( 'S%06X%06X', $start, $next );
            my $address = $split;
            for ( 1 .. $min ) {
                my $body = $self->_compile_regex_node( $child, $address, $records, $pos );
                $address = $mask ? $self->_regex_emit_clear( $mask, $body, $records, $pos ) : $body;
            }
            return $address;
        }

        my $address = $next;
        for ( 1 .. $max - $min ) {
            my ( $split, $index ) = $self->_regex_emit_split( 0, $address, $records, $pos );
            my $body = $self->_compile_regex_node( $child, $address, $records, $pos );
            $body = $self->_regex_emit_clear( $mask, $body, $records, $pos ) if $mask;
            $records->[$index] = sprintf( 'S%06X%06X', $body, $address );
            $address = $split;
        }
        for ( 1 .. $min ) {
            my $body = $self->_compile_regex_node( $child, $address, $records, $pos );
            $address = $mask ? $self->_regex_emit_clear( $mask, $body, $records, $pos ) : $body;
        }
        return $address;
    }

    # Decode one backslash escape as either a literal byte or a character-class bitmap. Escaped metacharacters, the
    # current delimiter, slash, and backslash mean their literal byte; \d/\D, \w/\W, \s/\S are the ASCII class shorthands.
    method _regex_escape_item( $esc, $delim, $close ) {
        my %control = ( n => "\n", t => "\t", r => "\r", f => "\f" );
        my %meta    = map { $_ => 1 } split //, '.^$*+?()[]{}|-\\/';
        if ( $esc eq $delim || $esc eq $close || $esc eq '\\' || $esc eq '/' || $meta{$esc} ) {
            return { kind => 'literal', byte => ord($esc), display => $esc };
        }
        if ( exists $control{$esc} ) {
            return { kind => 'literal', byte => ord( $control{$esc} ), display => $control{$esc} };
        }
        if ( $esc eq '0' ) {
            croak "NUL bytes are not supported in regex patterns at $filename line $line, col $col";
        }
        my %class = ( d => [ 'd', 0 ], D => [ 'd', 1 ], w => [ 'w', 0 ], W => [ 'w', 1 ], s => [ 's', 0 ], S => [ 's', 1 ] );
        if ( exists $class{$esc} ) {
            my ( $kind, $negate ) = $class{$esc}->@*;
            return { kind => 'class', bits => $self->_regex_class_shorthand( $kind, $negate ), display => '\\' . $esc };
        }
        croak "Unsupported regex escape '\\$esc' at $filename line $line, col $col";
    }

    method _regex_class_shorthand( $kind, $negate ) {
        my @ranges = $kind eq 'd' ? ( [ 48, 57 ] ) :
            $kind eq 'w' ? ( [ 48, 57 ], [ 65, 90 ], [ 95, 95 ], [ 97, 122 ] ) :
            ( [ 9, 13 ], [ 32, 32 ] );
        my $bits = '0' x 256;
        for my $range (@ranges) {
            substr( $bits, $range->[0], $range->[1] - $range->[0] + 1 ) = '1' x ( $range->[1] - $range->[0] + 1 );
        }
        $bits =~ tr/01/10/ if $negate;
        return $bits;
    }

    # Parse one `[...]` class starting at the opening bracket. Ranges, negated classes, and the shorthand escapes are
    # folded into a 256-bit bitmap at compile time, so the runtime helper only has to test one byte.
    method _parse_regex_class( $raw, $start, $delim, $close ) {
        my $i       = $start + 1;
        my $len     = length $raw;
        my $negated = 0;
        if ( $i < $len && substr( $raw, $i, 1 ) eq '^' ) {
            $negated = 1;
            $i++;
        }
        my $bits    = '0' x 256;
        my $display = '';
        my $have    = 0;
        my $closed  = 0;
        while ( $i < $len ) {
            my $ch = substr( $raw, $i, 1 );
            if ( $ch eq ']' && $have ) {
                $closed = 1;
                $i++;
                last;
            }
            my ( $lo, $hi, $class_bits, $part, $next ) = ( 0, 0, undef, '', $i );
            if ( $ch eq '\\' ) {
                croak "A regex character class cannot end with a backslash at $filename line $line, col $col"
                    if $i + 1 >= $len;
                my $esc  = substr( $raw, $i + 1, 1 );
                my $item = $self->_regex_escape_item( $esc, $delim, $close );
                if ( $item->{kind} eq 'class' ) {
                    $class_bits = $item->{bits};
                    $part       = $item->{display};
                }
                else {
                    ( $lo, $hi ) = ( $item->{byte}, $item->{byte} );
                    $part = '\\' . $esc;
                }
                $next = $i + 2;
            }
            else {
                croak "Regex patterns accept bytes only at $filename line $line, col $col" if ord($ch) > 255;
                ( $lo, $hi ) = ( ord($ch), ord($ch) );
                $part = $ch;
                $next = $i + 1;
            }
            if ( defined $class_bits ) {
                croak "Regex character ranges need literal endpoints at $filename line $line, col $col"
                    if $next < $len && substr( $raw, $next, 1 ) eq '-' && $next + 1 < $len
                    && substr( $raw, $next + 1, 1 ) ne ']';
                # Fold the class shorthand into the class bitmap one byte at a time.
                for my $byte ( 0 .. 255 ) {
                    if ( substr( $class_bits, $byte, 1 ) eq '1' ) { substr( $bits, $byte, 1 ) = '1'; }
                }
                $display .= $part;
            }
            else {
                if ( $next < $len && substr( $raw, $next, 1 ) eq '-' && $next + 1 < $len
                    && substr( $raw, $next + 1, 1 ) ne ']' ) {
                    my $end_ch = substr( $raw, $next + 1, 1 );
                    my $end_part;
                    if ( $end_ch eq '\\' ) {
                        croak "A regex character class cannot end with a backslash at $filename line $line, col $col"
                            if $next + 2 >= $len;
                        my $esc  = substr( $raw, $next + 2, 1 );
                        my $item = $self->_regex_escape_item( $esc, $delim, $close );
                        croak "Regex character ranges need literal endpoints at $filename line $line, col $col"
                            if $item->{kind} ne 'literal';
                        ( $hi, $end_part ) = ( $item->{byte}, '\\' . $esc );
                        $next += 3;
                    }
                    else {
                        croak "Regex patterns accept bytes only at $filename line $line, col $col" if ord($end_ch) > 255;
                        ( $hi, $end_part ) = ( ord($end_ch), $end_ch );
                        $next += 2;
                    }
                    croak "Invalid reversed regex character range '$part-$end_part' at $filename line $line, col $col"
                        if $hi < $lo;
                    $part .= '-' . $end_part;
                }
                for my $byte ( $lo .. $hi ) { substr( $bits, $byte, 1 ) = '1'; }
                $display .= $part;
            }
            $have = 1;
            $i    = $next;
        }
        croak "Unterminated regex character class at $filename line $line, col $col" unless $closed;
        croak "Empty regex character class at $filename line $line, col $col" unless $have;
        $bits =~ tr/01/10/ if $negated;
        return ( $bits, $i, '[' . ( $negated ? '^' : '' ) . $display . ']' );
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
