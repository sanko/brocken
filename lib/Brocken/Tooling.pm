use v5.42;
use strict;
use warnings;

package Brocken::Tooling;

use Exporter 'import';
use Brocken ();

our @EXPORT_OK = qw[hover diagnostics];

# Tooling is an explicit opt-in of its own: like `bkn doc`, it enables Pod6 parsing by default so editors can see docs
# even in files that rely on tooling-side opt-in. Callers can pass pod6 => 0 to require a source-level pragma, and
# pod6_meta => 1 only when the caller explicitly wants meta validation.

sub _compiler (%opts) {
    return Brocken->new(
        pod6          => exists $opts{pod6}          ? $opts{pod6}          : 1,
        pod6_meta     => exists $opts{pod6_meta}     ? $opts{pod6_meta}     : 0,
        tooling_build => exists $opts{tooling_build} ? $opts{tooling_build} : 1,
    );
}

sub _source_program ($source, $filename, %opts) {
    my $program;
    my $ok = eval { $program = _compiler(%opts)->parse( $source, $filename ); 1 };
    return $ok ? $program : undef;
}

sub _lines ($source) {
    return [ split /\r?\n/, $source, -1 ];
}

sub _word_at ($source, $line, $character) {
    my $lines = _lines($source);
    return undef if $line < 0 || $line > $#$lines;
    my $text = $lines->[$line];
    return undef if $character < 0 || $character > length($text);

    while ( $text =~ /([\$\@\%\&]?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*)/g ) {
        my ( $start, $end ) = ( $-[1], $+[1] );
        next unless $character >= $start && $character <= $end;
        my $raw = substr( $text, $start, $end - $start );
        ( my $symbol = $raw ) =~ s/^[\$\@\%\&]//;
        return {
            symbol => $symbol,
            raw    => $raw,
            start  => $start,
            end    => $end,
        };
    }
    return undef;
}

sub _find_block ($program, $symbol) {
    return undef unless $program && defined $symbol && length $symbol;
    my $doc = $program->pod or return undef;

    my $block = $doc->for_symbol($symbol);
    return $block if $block;

    for my $candidate ( @{ $doc->blocks } ) {
        my $candidate_symbol = $candidate->symbol;
        next unless defined $candidate_symbol && length $candidate_symbol;
        return $candidate if $candidate_symbol eq $symbol;
        return $candidate if $candidate_symbol =~ /(?:^|::)\Q$symbol\E\z/;
    }
    return undef;
}

sub _block_meta ($block) {
    my $config = $block->config;
    return {
        directive => $block->directive,
        name      => $block->name,
        symbol    => $block->symbol,
        file      => $block->file,
        line      => $block->line,
        col       => $block->col,
        config    => [ map {
            { key => $_->{key}, value => $_->{value}, negated => $_->{negated} ? 1 : 0 }
        } @{ $config->entries } ],
    };
}

# Public: resolve an LSP-style zero-based position to the nearest attached Pod6 declarator doc.
sub hover ( $source, $filename, $line, $character, %opts ) {
    my $program = _source_program( $source, $filename, %opts ) or return undef;
    return undef unless $program->pod;

    my $word = _word_at( $source, $line, $character ) or return undef;
    my $block = _find_block( $program, $word->{symbol} ) or return undef;

    return {
        contents => { kind => 'markdown', value => $block->text },
        range    => {
            start => { line => $line, character => $word->{start} },
            end   => { line => $line, character => $word->{end} },
        },
        symbol => $word->{symbol},
        block  => _block_meta($block),
    };
}

sub _location ($message) {
    return ( $1, $2 ) if $message =~ /\bline\s+(\d+),\s*col\s+(\d+)/;
    return ( $1, 1 )   if $message =~ /\bline\s+(\d+)/;
    return ( undef, undef );
}

sub _nearest_block ($program, $line) {
    return undef unless $program && $program->pod && defined $line;
    my $best;
    for my $block ( @{ $program->pod->blocks } ) {
        my $symbol = $block->symbol;
        next unless defined $symbol && length $symbol;
        my $block_line = $block->line // 0;
        next if $block_line > $line;
        $best = $block if !$best || $block_line > ( $best->line // 0 );
    }
    return $best;
}

sub _summary_for ( $program, $source, $message, $line, $col ) {
    return undef unless $program && $program->pod;

    my $symbol;
    if ( $message =~ /named '([^']+)'/ ) {
        $symbol = $1;
    }
    else {
        my $word = _word_at( $source, ( $line // 1 ) - 1, ( $col // 1 ) - 1 );
        $symbol = $word->{symbol} if $word;
    }

    my $block = _find_block( $program, $symbol );
    $block = _nearest_block( $program, $line ) if !$block && $message !~ /named '[^']+'/;
    return undef unless $block;

    return {
        pod_summary => $block->text,
        pod_symbol  => $block->symbol,
        pod_block   => _block_meta($block),
    };
}

# Public: compile source and return LSP-shaped diagnostics. The first compiler exception is preserved verbatim;
# attached Pod summaries are added under `data` so existing compiler messages and `bkn check` stay unchanged.
sub diagnostics ( $source, $filename, %opts ) {
    my $program = _source_program( $source, $filename, %opts );
    my $ok = eval { _compiler(%opts)->compile( $source, $filename ); 1 };
    return [] if $ok;

    my $message = $@;
    $message =~ s/\s+\z//;
    my ( $line, $col ) = _location($message);
    my $start_line      = defined $line ? $line - 1      : 0;
    my $start_character = defined $col  ? $col - 1       : 0;

    my $diagnostic = {
        severity => 1,
        source   => 'brocken',
        message  => $message,
        range    => {
            start => { line => $start_line, character => $start_character },
            end   => { line => $start_line, character => $start_character },
        },
    };
    if ( my $summary = _summary_for( $program, $source, $message, $line, $col ) ) {
        $diagnostic->{data} = $summary;
    }
    return [$diagnostic];
}

1;

__END__

=head1 NAME

Brocken::Tooling - read-only hover and diagnostics helpers for editors

=head1 SYNOPSIS

    use Brocken::Tooling qw[hover diagnostics];

    my $hover = hover( $source, 'demo.brocken', 5, 6 );
    my $diagnostics = diagnostics( $source, 'demo.brocken' );

=head1 DESCRIPTION

These helpers parse and compile Brocken source through the ordinary compiler front end, then expose attached Pod6
declarator documentation in editor-friendly structures. Positions passed to C<hover> and positions returned in
 diagnostics are zero-based LSP positions.

Tooling enables Pod6 parsing by default, like C<bkn doc>. Pass C<pod6 => 0> to require a source-level opt-in and
 C<pod6_meta => 1> only when meta validation is explicitly wanted. Tooling also enables C<tooling_build =E<gt> 1>
 by default so opt-in source diagnostics such as deterministic lock-order cycles surface through C<diagnostics>;
 pass C<tooling_build =E<gt> 0> for release-style lowering. Neither helper changes emitted code, compiler exception
 text, or default POD comment behavior when a program compiles.
