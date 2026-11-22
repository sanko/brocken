use v5.42;
use strict;
use warnings;

package Brocken::Katsuro::PodTable;

# Canonical on-disk layout for the opt-in Pod6 runtime table. The compiler writes this blob into the ordinary rodata
# map and the runtime helpers in core.brocken read it back with unaligned little-endian loads. All offsets are relative
# to the start of the blob, so the linker can concatenate rodata labels in sorted order without data-to-data
# relocations. Strings live in an inline pool rather than in separate labels for the same reason.

use Scalar::Util qw[refaddr];

use constant {
    MAGIC        => 0x504f4436,    # 'POD6'
    VERSION      => 1,

    HEADER_WORDS          => 8,
    HEADER_MAGIC          => 0,
    HEADER_VERSION        => 1,
    HEADER_BLOCK_COUNT    => 2,
    HEADER_STRING_POOL    => 3,
    HEADER_BLOCK_TABLE    => 4,
    HEADER_CONFIG_TABLE   => 5,
    HEADER_CHILD_TABLE    => 6,
    HEADER_EMPTY_STRING   => 7,

    BLOCK_WORDS         => 18,
    BLOCK_NAME_OFF      => 0,
    BLOCK_NAME_LEN      => 1,
    BLOCK_DIRECTIVE_OFF => 2,
    BLOCK_DIRECTIVE_LEN => 3,
    BLOCK_KIND_OFF      => 4,
    BLOCK_KIND_LEN      => 5,
    BLOCK_BODY_OFF      => 6,
    BLOCK_BODY_LEN      => 7,
    BLOCK_SYMBOL_OFF    => 8,
    BLOCK_SYMBOL_LEN    => 9,
    BLOCK_ARGUMENT_OFF  => 10,
    BLOCK_ARGUMENT_LEN  => 11,
    BLOCK_CONFIG_START  => 12,
    BLOCK_CONFIG_COUNT  => 13,
    BLOCK_CHILD_START   => 14,
    BLOCK_CHILD_COUNT   => 15,
    BLOCK_LINE          => 16,
    BLOCK_COL           => 17,

    CONFIG_WORDS        => 5,
    CONFIG_KEY_OFF      => 0,
    CONFIG_KEY_LEN      => 1,
    CONFIG_VALUE_OFF    => 2,
    CONFIG_VALUE_LEN    => 3,
    CONFIG_FLAGS        => 4,
    CONFIG_FLAG_NEGATED => 1,
    CONFIG_FLAG_BARE    => 2,

    CHILD_WORDS       => 2,
    CHILD_START       => 0,
    CHILD_COUNT       => 1,
};

sub word ($n)  { pack( 'q<', $n ) }
sub words (@n) { pack( 'q<*', @n ) }

sub _config_value_text ($value) {
    return '' unless defined $value;
    return join( "\x1f", @$value ) if ref($value) eq 'ARRAY';
    return "$value";
}

# Build the string pool in first-use order. The map is keyed by the bytes including the terminator so two identical
# strings share one slot. Offsets are absolute from the start of the blob; the caller passes the pool's base address
# once the fixed-width table sizes are known. Offset 0 still means "no string" because the header starts there.
sub _string_pool_builder ($base) {
    my @chunks;
    my %offsets;
    my $cursor = $base;

    my $add = sub ($text) {
        return ( 0, 0 ) unless defined $text;
        my $bytes = $text . "\0";
        if ( exists $offsets{$bytes} ) {
            return ( $offsets{$bytes}[0], $offsets{$bytes}[1] );
        }
        my $offset = $cursor;
        push @chunks, $bytes;
        $cursor += length($bytes);
        $offsets{$bytes} = [ $offset, length($text) ];
        return ( $offset, length($text) );
    };
    return ( $add, \@chunks );
}

sub build_bytes ($document) {
    my @blocks = @{ $document ? $document->blocks : [] };
    my %index_of;
    for my $i ( 0 .. $#blocks ) {
        $index_of{ refaddr( $blocks[$i] ) } = $i;
    }

    # The record sizes depend only on the block, config-entry and child counts, not on the strings themselves, so the
    # pool base is known before any string is interned.
    my @entry_lists = map { [ @{ $_->config ? $_->config->entries : [] } ] } @blocks;
    my @child_lists = map { [ grep { defined $index_of{ refaddr($_) } } @{ $_->children || [] } ] } @blocks;
    my $config_count = 0;
    my $child_count  = 0;
    $config_count += scalar @$_ for @entry_lists;
    $child_count  += scalar @$_ for @child_lists;

    my $block_table  = HEADER_WORDS * 8;
    my $config_table = $block_table  + scalar(@blocks)  * BLOCK_WORDS  * 8;
    my $child_table  = $config_table + $config_count    * CONFIG_WORDS * 8;
    my $string_pool  = $child_table  + $child_count     * CHILD_WORDS  * 8;

    my ( $add_string, $pool_chunks ) = _string_pool_builder($string_pool);
    my ( $empty_off, $empty_len )    = $add_string->('');
    die "Pod table empty string must be first in the pool" unless $empty_off == $string_pool && $empty_len == 0;

    my ( @block_words, @config_words, @child_words );
    for my $i ( 0 .. $#blocks ) {
        my $block = $blocks[$i];
        my ( $name_off,   $name_len )   = $add_string->( $block->name );
        my ( $dir_off,    $dir_len )    = $add_string->( $block->directive );
        my ( $kind_off,   $kind_len )   = $add_string->( $block->kind );
        my ( $body_off,   $body_len )   = $add_string->( $block->text );
        my ( $sym_off,    $sym_len )    = $add_string->( $block->symbol );
        my ( $arg_off,    $arg_len )    = $add_string->( $block->argument );

        my $config_start = scalar @config_words / CONFIG_WORDS;
        for my $entry ( @{ $entry_lists[$i] } ) {
            my ( $key_off,   $key_len )   = $add_string->( $entry->{key} );
            my ( $value_off, $value_len ) = $add_string->( _config_value_text( $entry->{value} ) );
            my $flags = 0;
            $flags |= CONFIG_FLAG_NEGATED if $entry->{negated};
            $flags |= CONFIG_FLAG_BARE    if !$entry->{negated} && !defined $entry->{value};
            push @config_words, $key_off, $key_len, $value_off, $value_len, $flags;
        }

        my $child_start = scalar @child_words / CHILD_WORDS;
        push @child_words, map { ( $index_of{ refaddr($_) }, 1 ) } @{ $child_lists[$i] };

        push @block_words,
            $name_off,   $name_len,
            $dir_off,    $dir_len,
            $kind_off,   $kind_len,
            $body_off,   $body_len,
            $sym_off,    $sym_len,
            $arg_off,    $arg_len,
            $config_start, scalar @{ $entry_lists[$i] },
            $child_start,  scalar @{ $child_lists[$i] },
            $block->line // 0, $block->col // 0;
    }

    my @header = (
        MAGIC, VERSION, scalar @blocks, $string_pool,
        $block_table, $config_table, $child_table, $empty_off,
    );

    return words( @header, @block_words, @config_words, @child_words ) . join( '', @$pool_chunks );
}

1;

__END__

=head1 NAME

Brocken::Katsuro::PodTable - canonical rodata serialization for opt-in Pod6 runtime tables

=head1 DESCRIPTION

The table is an array of little-endian 64-bit words followed by an inline NUL-terminated string pool. Every offset in
the fixed-width records is relative to the start of the blob, so the blob can be interned as one ordinary rodata label
without linker relocations. Runtime helpers in C<core.brocken> read the words with C<load_unaligned_i64> because rodata
labels are concatenated without per-label alignment.
