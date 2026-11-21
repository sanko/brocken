use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Katsuro::Lexer v0.0.1 {
    use Carp qw[croak];
    field $source : param;
    field $filename : param = '(eval)';
    field $pos  = 0;
    field $line = 1;
    field $col  = 1;
    my %KEYWORDS = map { $_ => 1 } qw[
        my our state const type sub method class role requires adjoin has field ADJUST DESTROY package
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

            # A version literal, as written after `package NAME`: a v-string (`v1.2.3`) or a dotted decimal with three
            # or more parts (`1.0.0`). It must precede the identifier and number rules, which would otherwise split it.
            if ( $remaining =~ /^(v\d+(?:\.\d+)+|\d+(?:\.\d+){2,})/ ) {
                push @tokens, $self->_token( 'VERSION', $1 );
                $self->_advance_pos( length($1) );
                next;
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

            # 3. Match Numbers (hex, float, then decimal)
            if ( $remaining =~ /^(0x([0-9a-fA-F]+))/ ) {
                my $h   = $2;
                my $val = length($h) > 8 ? do { require Math::BigInt; Math::BigInt->new( '0x' . $h ) } : hex($h);
                push @tokens, $self->_token( 'NUM', $val );
                $self->_advance_pos( length($1) );
                next;
            }

            # `\d+\.(?!\.)\d*` keeps `1.` a float but lets the range operator win in `0..3`: without the lookahead the
            # leading `\d+\.\d*` would eat `0.` as a float and leave `.3` as a second one.
            if ( $remaining =~ /^((?:\d+\.(?!\.)\d*|\.\d+)(?:[eE][+-]?\d+)?|\d+[eE][+-]?\d+)/ ) {
                my $val = 0 + $1;
                push @tokens, $self->_token( 'FLOAT', $val );
                $self->_advance_pos( length($1) );
                next;
            }
            if ( $remaining =~ /^(\d+)/ ) {
                my $raw = $1;
                my $val = length($raw) > 18 ? do { require Math::BigInt; Math::BigInt->new($raw) } : $raw;
                push @tokens, $self->_token( 'NUM', $val );
                $self->_advance_pos( length($raw) );
                next;
            }

            # 4. Match Strings (Double or Single Quoted)
            if ( $remaining =~ /^"((?:[^"\\]|\\.)*)"/s || $remaining =~ /^'((?:[^'\\]|\\.)*)'/s ) {
                my $raw = $1;
                my $val = $raw;
                my %esc = ( 'n' => "\n", 't' => "\t", 'r' => "\r", '0' => "\0", '\\' => "\\", '"' => '"', "'" => "'" );
                $val =~ s{\\(.)}{ $esc{$1} // "\\$1" }ges;
                push @tokens, $self->_token( 'STRING', $val );
                $self->_advance_pos( length($raw) + 2 );    # account for quotes
                next;
            }

            # 5. Match Operators (multi-character first)
            # Postfix dereference tokens come before `->` so `->@*` is one operator rather than `->` followed by a
            # sigil the general rules cannot lex (`@*` and `%*` have no identifier after the sigil).
            if ( $remaining
                =~ /^(->\$\*|->@\*|->%\*|->@\[|->@\{|<<=|>>=|<<|>>|<=>|==|!=|<=|>=|=>|->|\+\+|\-\-|\&\&|\|\|=|\|\||\/\/=|\/\/|\+=|-=|\*=|\/=|%=|\&=|\|=|\^=|\.=|\.\.\.?)/ ) {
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

    method _token( $type, $val ) {
        return { type => $type, value => $val, line => $line, col => $col };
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
