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
        '@_'          => { sigil => '@', name => '_',  status => 'unsupported', note => "the running sub's arguments" },
        '$a'          => { sigil => '$', name => 'a',  status => 'lexical', note => 'the sort comparison variable (left)' },
        '$b'          => { sigil => '$', name => 'b',  status => 'lexical', note => 'the sort comparison variable (right)' },
        '$@'          => { sigil => '$', name => '@',  status => 'global',  note => 'the error from the last failing try' },
        '$EVAL_ERROR' => { sigil => '$', name => '@',  status => 'global' },
        '@ARGV'       => { sigil => '@', name => 'ARGV', status => 'unsupported', note => 'the command-line arguments' },
        '%ENV'        => { sigil => '%', name => 'ENV',  status => 'unsupported', note => 'the process environment' },
        '$$'          => { sigil => '$', name => '$',  status => 'unsupported', note => 'the process ID' },
        '$PID'        => { sigil => '$', name => '$',  status => 'unsupported' },
        '$!'          => { sigil => '$', name => '!',  status => 'unsupported', note => 'the host errno' },
        '$ERRNO'      => { sigil => '$', name => '!',  status => 'unsupported' },
    );

    # The registry entry for a source spelling, or undef when the spelling is not a reserved special at all.
    sub special_status ($spelling) {
        return $SPECIAL{$spelling};
    }

    # The `[sigil, name]` pair the ordinary variable machinery uses for a spelling, or the empty list when the spelling
    # is not reserved.
    sub special_name ($spelling) {
        my $sp = $SPECIAL{$spelling} or return;
        return ( $sp->{sigil}, $sp->{name} );
    }
} 1;
