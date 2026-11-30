use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
use Carp ();

# The Pod document model is deliberately parallel to the executable AST: it is only built when the source, API, or CLI
# opted into Pod6, and lowering never walks it unless a future builtin explicitly asks for documentation data.
class Brocken::Katsuro::Pod::Config v0.0.1 {
    field $entries : param : reader = [];

    method has($key) {
        return scalar grep { $_->{key} eq $key && !$_->{negated} } @$entries;
    }

    method get( $key, $default = undef ) {
        for my $entry (@$entries) {
            next unless $entry->{key} eq $key;
            return 0 if $entry->{negated};
            return defined $entry->{value} ? $entry->{value} : 1;
        }
        return $default;
    }

    method values($key) {
        return map { $_->{value} } grep { $_->{key} eq $key && !$_->{negated} && defined $_->{value} } @$entries;
    }

    method flag($key) {
        for my $entry (@$entries) {
            next unless $entry->{key} eq $key;
            return $entry->{negated} ? 0 : 1;
        }
        return undef;
    }
};
class Brocken::Katsuro::Pod::Block v0.0.1 {
    field $name      : param : reader;              # directive name or =begin/=for block name
    field $directive : param : reader = 'para';     # begin, for, head1, comment, data, meta, ...
    field $kind      : param : reader = 'named';    # named, code, comment, data, meta, para
    field $config    : param : reader;              # Pod::Config
    field $body      : param : reader = '';         # decoded body text
    field $raw       : param : reader = '';         # original source slice
    field $argument  : param : reader = '';         # text after the directive/name on the first line
    field $file      : param : reader = '';
    field $line      : param : reader = 0;
    field $col       : param : reader = 0;
    field $symbol    : param : reader = undef;      # symbol this block documents, when attached
    field $children  : param : reader = [];         # reserved for nested =begin blocks
    method set_symbol($value) { $symbol = $value }

    method text() {
        my $text = $body;
        $text =~ s/\r?\n\z//;
        $text =~ s/\s+\z//;
        return $text;
    }
};
class Brocken::Katsuro::Pod::Document v0.0.1 {
    field $blocks      : param : reader = [];
    field $data_blocks : param : reader = [];
    field $by_symbol   : param : reader = {};
    field $by_data     : param : reader = {};
    field $meta_index  : param = {};
    field $meta_gate   : param : reader = 0;
    field $file        : param : reader = '';
    method for_symbol($symbol) { $by_symbol->{$symbol} }
    method data($name)         { $by_data->{$name} }

    # Only populated when the source/API/CLI enabled the separate :meta gate. Without that gate, meta blocks stay
    # inert document text and cannot influence compilation or tooling.
    method meta( $key, $default = undef ) {
        my $values = $meta_index->{$key};
        return defined $values && @$values ? $values->[0] : $default;
    }

    method meta_values($key) {
        my $values = $meta_index->{$key};
        return $values ? @$values : ();
    }

    method render_markdown( $title = 'Documentation' ) {
        my @out = ( "# $title", '' );
        for my $block (@$blocks) {
            my $directive = $block->directive;
            my $text      = $block->text;
            next if $directive eq 'cut' || $directive eq 'end' || $directive eq 'comment';
            if ( $directive =~ /^head(\d+)$/ ) {
                my ( $heading, @rest ) = split /\n/, $text, 2;
                push @out, ( '#' x $1 ) . ' ' . $heading, '';
                push @out, @rest, '' if @rest;
            }
            elsif ( $directive eq 'code' || $block->kind eq 'code' || $block->config->flag('code') ) {
                my $lang = $block->config->get('lang') // '';
                push @out, "```$lang", $text, '```', '';
            }
            elsif ( $directive eq 'data' || $block->kind eq 'data' ) {
                my $name = $block->config->get('name') // $block->argument;
                push @out, "<!-- pod data: $name -->", '', $text, '';
            }
            elsif ( $directive eq 'meta' || $block->kind eq 'meta' ) {

                # Meta blocks are inert documentation until an explicit gate interprets them.
                push @out, '<!-- pod meta -->', '';
            }
            elsif ( $directive eq 'for' && $text ne '' ) {
                push @out, $text, '';
            }
            else {
                push @out, $text, '' if $text ne '';
            }
        }
        pop @out while @out && $out[-1] eq '';
        return join "\n", @out, '';
    }

    sub html_escape( $class, $text ) {
        my $out = defined $text ? "$text" : '';
        $out =~ s/&/&amp;/g;
        $out =~ s/</&lt;/g;
        $out =~ s/>/&gt;/g;
        $out =~ s/"/&quot;/g;
        return $out;
    }

    method render_html( $title = 'Documentation' ) {
        my @out = (
            '<!DOCTYPE html>',
            '<html>', '<head>',
            '<meta charset="utf-8">',
            '<title>' . $self->html_escape($title) . '</title>',
            '</head>', '<body>', '<h1>' . $self->html_escape($title) . '</h1>', ''
        );
        for my $block (@$blocks) {
            my $directive = $block->directive;
            my $text      = $block->text;
            next if $directive eq 'cut' || $directive eq 'end' || $directive eq 'comment';
            if ( $directive =~ /^head(\d+)$/ ) {
                my $level = $1;
                my ( $heading, @rest ) = split /\n/, $text, 2;
                push @out, "<h$level>" . $self->html_escape($heading) . "</h$level>", '';
                if (@rest) {
                    my $rest = join "\n", @rest;
                    my $html = $self->html_escape($rest);
                    $html =~ s/\r?\n/<br>\n/g;
                    push @out, "<p>$html</p>", '';
                }
            }
            elsif ( $directive eq 'code' || $block->kind eq 'code' || $block->config->flag('code') ) {
                my $lang = $block->config->get('lang') // '';
                my $attr = $lang ne '' ? ' class="language-' . $self->html_escape($lang) . '"' : '';
                push @out, "<pre><code$attr>", $self->html_escape($text), '</code></pre>', '';
            }
            elsif ( $directive eq 'data' || $block->kind eq 'data' ) {
                my $name = $block->config->get('name') // $block->argument // '';
                push @out, '<section class="pod-data" data-name="' . $self->html_escape($name) . '">', '<pre>', $self->html_escape($text), '</pre>',
                    '</section>', '';
            }
            elsif ( $directive eq 'meta' || $block->kind eq 'meta' ) {

                # Meta blocks are inert documentation until an explicit gate interprets them.
                push @out, '<!-- pod meta -->', '';
            }
            elsif ( $text ne '' ) {
                my $html = $self->html_escape($text);
                $html =~ s/\r?\n/<br>\n/g;
                push @out, "<p>$html</p>", '';
            }
        }
        push @out, '</body>', '</html>';
        return join "\n", @out, '';
    }

    method render_text( $title = 'Documentation' ) {
        my @out = ( $title, '=' x length($title), '' );
        for my $block (@$blocks) {
            my $directive = $block->directive;
            my $text      = $block->text;
            next if $directive eq 'cut' || $directive eq 'end' || $directive eq 'comment';
            if ( $directive =~ /^head(\d+)$/ ) {
                my ( $heading, @rest ) = split /\n/, $text, 2;
                push @out, $heading, '-' x length($heading), '';
                push @out, @rest, '' if @rest;
            }
            elsif ( $directive eq 'code' || $block->kind eq 'code' || $block->config->flag('code') ) {
                push @out, map { '    ' . $_ } split /\n/, $text;
                push @out, '';
            }
            elsif ( $directive eq 'data' || $block->kind eq 'data' ) {
                my $name = $block->config->get('name') // $block->argument // '';
                push @out, "[data: $name]", '', map { '    ' . $_ } split /\n/, $text;
                push @out, '';
            }
            elsif ( $directive eq 'meta' || $block->kind eq 'meta' ) {
                push @out, '[meta]', '';
            }
            elsif ( $text ne '' ) {
                push @out, $text, '';
            }
        }
        pop @out while @out && $out[-1] eq '';
        return join "\n", @out, '';
    }
};
class Brocken::Katsuro::Pod v0.0.1 {
    my %DECLARATORS = map { $_ => 1 } qw[sub method func function class role field constant const];

    # The first meta pass deliberately accepts only inert scalar hints. Nothing here resolves a path, loads a module,
    # or changes lowering; the values are available for build/tooling queries only after an explicit :meta opt-in.
    my %META_VALUE = (
        target   => qr/\A[A-Za-z0-9_.+-]+(?:-[A-Za-z0-9_.+-]+)*\z/,
        abi      => qr/\A[A-Za-z_][A-Za-z0-9_.+-]*\z/,
        link     => qr/\A[A-Za-z_][A-Za-z0-9_:.-]*\z/,
        import   => qr/\A[A-Za-z_][A-Za-z0-9_:.-]*\z/,
        doc      => qr/\A[A-Za-z_][A-Za-z0-9_:+-]*\z/,
        category => qr/\A[A-Za-z_][A-Za-z0-9_:+-]*\z/,
        lang     => qr/\A[A-Za-z_][A-Za-z0-9_:+-]*\z/,
        renderer => qr/\A[A-Za-z_][A-Za-z0-9_:+-]*\z/
    );

    sub parse_config( $class, $text ) {
        my @entries;
        my $len = length( $text // '' );
        my $pos = 0;
        while ( $pos < $len ) {
            $pos++ while $pos < $len && substr( $text, $pos, 1 ) =~ /\s/;
            last if $pos >= $len;
            last unless substr( $text, $pos, 1 ) eq ':';
            $pos++;
            my $negated = 0;
            if ( substr( $text, $pos, 1 ) eq '!' ) {
                $negated = 1;
                $pos++;
            }
            my $key;
            if ( substr( $text, $pos ) =~ /^([A-Za-z_][\w:-]*)/ ) {
                $key = $1;
                $pos += length($key);
            }
            else {
                last;
            }
            my $value;
            my $ch = substr( $text, $pos, 1 );
            if ( defined $ch && $ch eq '<' ) {
                my $end = index( $text, '>', $pos + 1 );
                last if $end < 0;
                $value = substr( $text, $pos + 1, $end - $pos - 1 );
                $pos   = $end + 1;
            }
            elsif ( defined $ch && $ch eq '(' ) {
                my $end = index( $text, ')', $pos + 1 );
                last if $end < 0;
                $value = substr( $text, $pos + 1, $end - $pos - 1 );
                $value =~ s/^['"]|['"]$//g;
                $pos = $end + 1;
            }
            elsif ( defined $ch && $ch eq '[' ) {
                my $end = index( $text, ']', $pos + 1 );
                last if $end < 0;
                $value = [ grep {length} split /\s*,\s*/, substr( $text, $pos + 1, $end - $pos - 1 ) ];
                $pos   = $end + 1;
            }
            push @entries, { key => $key, value => $value, negated => $negated };
        }
        return Brocken::Katsuro::Pod::Config->new( entries => \@entries );
    }

    # Meta annotations may be written on the =begin line or as colon-prefixed body lines. Both forms go through the
    # same inert config parser; ordinary prose inside a meta block is still opaque text.
    sub config_text_for_token( $class, $token ) {
        my $text = $token->{config} // '';
        return $text unless ( $token->{directive} // '' ) eq 'meta' || ( $token->{name} // '' ) eq 'meta';
        for my $line ( split /\r?\n/, $token->{body} // '' ) {
            $text .= ' ' . $line if $line =~ /^\s*:/;
        }
        return $text;
    }

    sub validate_meta_block( $class, $block ) {
        for my $entry ( @{ $block->config->entries } ) {
            my $key     = $entry->{key};
            my $where   = ( $block->file // '(eval)' ) . ' line ' . ( $block->line // 0 );
            my $pattern = $META_VALUE{$key} or Carp::croak("Unsupported Pod6 meta config ':$key' at $where");
            Carp::croak("Pod6 meta config ':$key' cannot be negated at $where") if $entry->{negated};
            my $value = $entry->{value};
            Carp::croak("Pod6 meta config ':$key' needs a single scalar value at $where") if ref $value || !defined $value || $value eq '';
            Carp::croak("Invalid value '$value' for Pod6 meta config ':$key' at $where") unless $value =~ $pattern;
        }
        return;
    }

    sub block_from_token( $class, $token ) {
        my $directive = $token->{directive} // 'para';
        my $name      = $token->{name}      // $directive;
        my $config    = $class->parse_config( $class->config_text_for_token($token) );
        my $kind      = 'named';
        $kind = 'code'    if $directive eq 'code'    || $config->flag('code') || $config->get('lang');
        $kind = 'comment' if $directive eq 'comment' || $directive eq 'for' && $name eq 'comment';
        $kind = 'data'    if $directive eq 'data'    || $name eq 'data';
        $kind = 'meta'    if $directive eq 'meta'    || $name eq 'meta';
        $kind = 'para'    if $directive eq 'for' && $kind eq 'named';
        return Brocken::Katsuro::Pod::Block->new(
            file      => $token->{file} // '',
            line      => $token->{line} // 0,
            col       => $token->{col}  // 0,
            name      => $name,
            directive => $directive,
            kind      => $kind,
            config    => $config,
            body      => $token->{body}     // '',
            raw       => $token->{value}    // '',
            argument  => $token->{argument} // ''
        );
    }

    sub symbol_for_block( $class, $block ) {
        return undef unless $block->directive eq 'for' || $DECLARATORS{ $block->name };
        return undef unless $DECLARATORS{ $block->name };
        my $target = $block->argument;
        if ( $target eq '' ) {
            ($target) = split /\r?\n/, $block->text, 2;
        }
        $target =~ s/^\s+|\s+$//g;
        return undef unless $target =~ /^[A-Za-z_][\w:]*(?:::[A-Za-z_][\w:]*)*$/;
        return $target;
    }

    sub build_document( $class, $items, %opts ) {
        my $meta_gate = $opts{meta_gate} // 0;
        my ( @blocks, @data_blocks, %by_symbol, %by_data, %meta );
        for my $item (@$items) {
            my $block;
            if ( ref($item) eq 'HASH' ) {
                next unless $item->{type} eq 'POD';
                $block = $class->block_from_token($item);
            }
            else {
                # The parser passes live Block objects so declarator attachment can qualify their symbols in place.
                $block = $item;
            }
            push @blocks, $block;
            if ( $block->kind eq 'data' ) {
                my $name = $block->config->get('name') // $block->argument;
                $by_data{$name} = $block if defined $name && $name ne '';
                push @data_blocks, $block;
            }
            if ( $block->kind eq 'meta' && $meta_gate ) {
                $class->validate_meta_block($block);
                for my $entry ( @{ $block->config->entries } ) {
                    push @{ $meta{ $entry->{key} } }, $entry->{value};
                }
            }

            # The parser may already have qualified a declarator symbol with its class/package. Keep that spelling so
            # `pod_for('Class::method')` and the node's `.WHY` agree.
            my $symbol = $block->symbol // $class->symbol_for_block($block);
            if ( defined $symbol ) {
                $block->set_symbol($symbol);
                $by_symbol{$symbol} = $block;
            }
        }
        return Brocken::Katsuro::Pod::Document->new(
            file        => @$items ? ( ref( $items->[0] ) eq 'HASH' ? ( $items->[0]{file} // '' ) : $items->[0]->file ) : '',
            blocks      => \@blocks,
            data_blocks => \@data_blocks,
            by_symbol   => \%by_symbol,
            by_data     => \%by_data,
            meta_index  => \%meta,
            meta_gate   => $meta_gate
        );
    }
};
1;
