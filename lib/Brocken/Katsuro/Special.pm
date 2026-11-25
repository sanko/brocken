use v5.42;
package Brocken::Katsuro::Special v0.0.1 {
    use Exporter 'import';
    our @EXPORT_OK = qw(%SPECIAL special_status special_name);

    # The reserved Perl special variables (spec 2.3), keyed by the spelling they have in source. This table is the one
    # place that decides what a special variable means; the parser consults it for every `$...`/`@...`/`%...` name and
    # the lowerer consults it again where a special needs runtime state rather than an ordinary scope binding.
    #
    #   sigil   -- the leading `$`/`@`/`%` the ordinary variable machinery keys on.
    #   name    -- the bare name that machinery binds (`$_` -> `_`, `$@` -> `@`).
    #   status  -- how the name lowers:
    #                'lexical'     scope-bound by the construct that owns it: `$_` by `for`/`map`/`grep`, `$a`/`$b` by
    #                              `sort`. Outside that construct the name is an ordinary variable, exactly as in Perl.
    #                'global'      read from runtime state; the lowerer recognizes it and never binds it in `%symbols`.
    #                'unsupported' reserved but not implemented yet. Using one is a compile error -- never a silent
    #                              `undef` -- so a typo cannot quietly become a global.
    #   note    -- shown to the user when an unsupported variable is used, so the error says what the variable is.
    #
    # Adding a special is a one-line change here plus, for a 'global', one lowering branch. Names that are ordinary
    # variables in Perl but are listed below only for documentation (`$a`, `$b`) carry no reserved spelling of their own
    # beyond the bare name.
    our %SPECIAL = (
        '$_'          => { sigil => '$', name => '_',  status => 'lexical', note => 'the default loop variable' },
        '@_'          => { sigil => '@', name => '_',  status => 'lexical', note => "the running sub's arguments" },
        '$a'          => { sigil => '$', name => 'a',  status => 'lexical', note => 'the sort comparison variable (left)' },
        '$b'          => { sigil => '$', name => 'b',  status => 'lexical', note => 'the sort comparison variable (right)' },
        '$@'          => { sigil => '$', name => '@',  status => 'global',  note => 'the error from the last failing try' },
        '$EVAL_ERROR' => { sigil => '$', name => '@',  status => 'global' },
        '@ARGV'       => { sigil => '@', name => 'ARGV', status => 'global', note => 'the command-line arguments' },
        '%ENV'        => { sigil => '%', name => 'ENV',  status => 'global', note => 'the process environment' },
        '$$'          => { sigil => '$', name => '$',  status => 'global', note => 'the process ID' },
        '$PID'        => { sigil => '$', name => '$',  status => 'global' },
        '$!'          => { sigil => '$', name => '!',  status => 'global', note => 'the host errno' },
        '$ERRNO'      => { sigil => '$', name => '!',  status => 'global' },

        # Every other spelling the lexer emits as a SPECIAL token is reserved, even when Brocken has no runtime state
        # for it yet. Keeping the full punctuation surface here is what lets the parser say "reserved but not
        # implemented" instead of "unknown", which matters for old Perl source full of `$?`, `$/`, and `$^O`.
        '$0'          => { sigil => '$', name => '0',  status => 'unsupported', note => 'the program name' },
        '$&'          => { sigil => '$', name => '&',  status => 'global',      note => 'the whole last successful match' },
        q{$'}         => { sigil => '$', name => q{'}, status => 'global',      note => 'the text after the last successful match' },
        q{$`}         => { sigil => '$', name => '`',  status => 'global',      note => 'the text before the last successful match' },
        '$+'          => { sigil => '$', name => '+',  status => 'global',      note => 'the highest-numbered capture that matched' },
        '$.'          => { sigil => '$', name => '.',  status => 'unsupported', note => 'the last line number read' },
        '$/'          => { sigil => '$', name => '/',  status => 'unsupported', note => 'the input record separator' },
        '$\\'         => { sigil => '$', name => '\\', status => 'unsupported', note => 'the output record separator' },
        '$,'          => { sigil => '$', name => ',',  status => 'unsupported', note => 'the output field separator' },
        '$;'          => { sigil => '$', name => ';',  status => 'unsupported', note => 'the subscript separator' },
        '$|'          => { sigil => '$', name => '|',  status => 'unsupported', note => 'autoflush on the selected handle' },
        '$?'          => { sigil => '$', name => '?',  status => 'unsupported', note => 'the child exit status' },
        '$<'          => { sigil => '$', name => '<',  status => 'unsupported', note => 'the real user ID' },
        '$>'          => { sigil => '$', name => '>',  status => 'unsupported', note => 'the effective user ID' },
        '$('          => { sigil => '$', name => '(',  status => 'unsupported', note => 'the real group ID' },
        '$)'          => { sigil => '$', name => ')',  status => 'unsupported', note => 'the effective group ID' },
        '$['          => { sigil => '$', name => '[',  status => 'unsupported', note => 'the deprecated array base index' },
        '$]'          => { sigil => '$', name => ']',  status => 'unsupported', note => 'the Perl version' },
        '$#'          => { sigil => '$', name => '#',  status => 'unsupported', note => 'the default output format number' },
        '$%'          => { sigil => '$', name => '%',  status => 'unsupported', note => 'the current page number' },
        '$='          => { sigil => '$', name => '=',  status => 'unsupported', note => 'the page length' },
        '$-'          => { sigil => '$', name => '-',  status => 'unsupported', note => 'the lines remaining on the page' },
        '$~'          => { sigil => '$', name => '~',  status => 'unsupported', note => 'the current report format name' },
        '$:'          => { sigil => '$', name => ':',  status => 'unsupported', note => 'the format line-break characters' },
        '$"'          => { sigil => '$', name => '"',  status => 'unsupported', note => 'the list separator' },
        '$*'          => { sigil => '$', name => '*',  status => 'unsupported', note => 'the deprecated multi-line matching flag' },
        '$^'          => { sigil => '$', name => '^',  status => 'unsupported', note => 'a Perl compiler flag' },
        '$^O'         => { sigil => '$', name => '^O', status => 'unsupported', note => 'the operating system name' },
        '$^V'         => { sigil => '$', name => '^V', status => 'unsupported', note => 'the Perl version object' },
        '$^X'         => { sigil => '$', name => '^X', status => 'unsupported', note => 'the Perl executable name' },
        '$^W'         => { sigil => '$', name => '^W', status => 'unsupported', note => 'the warnings switch' },
        '$^H'         => { sigil => '$', name => '^H', status => 'unsupported', note => 'the compiler hints' },
    );

    for my $digit ( 1 .. 9 ) {
        $SPECIAL{"\$$digit"} = {
            sigil => '$', name => $digit, status => 'global', note => "capture group $digit"
        };
    }

    # The registry entry for a source spelling, or undef when the spelling is not a reserved special at all. The
    # literal table covers the common punctuation names; these fallbacks cover the open-ended families the lexer also
    # emits -- multi-digit captures and any other caret variable -- so no SPECIAL token is ever mistaken for a typo.
    sub special_status ($spelling) {
        return $SPECIAL{$spelling} if exists $SPECIAL{$spelling};
        if ( $spelling =~ /^\$(\d+)$/ ) {
            my $digits = $1;
            return {
                sigil  => '$',
                name   => $digits,
                status => 'unsupported',
                note   => $digits eq '0' ? 'the program name' : "capture group $digits"
            };
        }
        if ( $spelling =~ /^\$\^([A-Za-z])$/ ) {
            my $letter = $1;
            return {
                sigil  => '$',
                name   => "^$letter",
                status => 'unsupported',
                note   => "the Perl '$letter' compiler or regex variable"
            };
        }
        if ( $spelling =~ /^\$[^\w\s]$/ ) {
            my $punct = substr( $spelling, 1 );
            return {
                sigil  => '$',
                name   => $punct,
                status => 'unsupported',
                note   => 'a reserved Perl punctuation variable'
            };
        }
        return undef;
    }

    # The `[sigil, name]` pair the ordinary variable machinery uses for a spelling, or the empty list when the spelling
    # is not reserved.
    sub special_name ($spelling) {
        my $sp = special_status($spelling) or return;
        return ( $sp->{sigil}, $sp->{name} );
    }
} 1;
