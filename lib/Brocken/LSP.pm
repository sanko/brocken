use v5.42;
use strict;
use warnings;

package Brocken::LSP;

use JSON::PP ();
use Brocken::Tooling qw[hover diagnostics];

my $JSON = JSON::PP->new->canonical->utf8;

sub new ( $class, %args ) {
    return bless {
        in        => $args{in}  // \*STDIN,
        out       => $args{out} // \*STDOUT,
        documents => {},
        shutdown  => 0,
        exit      => 0,
    }, $class;
}

sub should_exit ($self) { $self->{exit} ? 1 : 0 }

sub _response ( $id, $result ) {
    return { jsonrpc => '2.0', id => $id, result => $result };
}

sub _error ( $id, $code, $message ) {
    return {
        jsonrpc => '2.0',
        id      => $id,
        error   => { code => $code, message => $message },
    };
}

sub _notification ( $method, $params ) {
    return { jsonrpc => '2.0', method => $method, params => $params };
}

sub _uri_to_filename ($uri) {
    my $filename = $uri;
    $filename =~ s/^file:\/\///;
    $filename =~ s{^/([A-Za-z]:)}{$1};
    $filename =~ s{^/}{};
    $filename =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    return length($filename) ? $filename : '(eval)';
}

sub _document_text ( $self, $uri ) {
    my $document = $self->{documents}{$uri};
    return defined $document ? $document->{text} : undef;
}

sub _diagnostics_notification ( $self, $uri, $text ) {
    my $filename = _uri_to_filename($uri);
    my $diagnostics;
    my $ok = eval { $diagnostics = diagnostics( $text, $filename ); 1 };
    if ( !$ok ) {
        $diagnostics = [{
            severity => 1,
            source   => 'brocken',
            message  => $@,
            range    => {
                start => { line => 0, character => 0 },
                end   => { line => 0, character => 0 },
            },
        }];
    }
    return _notification( 'textDocument/publishDiagnostics', {
        uri         => $uri,
        diagnostics => $diagnostics,
    } );
}

sub handle_message ( $self, $message ) {
    if ( ref($message) ne 'HASH' || $message->{__error} ) {
        return [ _notification( 'window/showMessage', {
            type    => 1,
            message => 'Invalid JSON-RPC message',
        } ) ];
    }

    my $method  = $message->{method};
    my $params  = $message->{params} // {};
    my $has_id  = exists $message->{id};
    my $id      = $message->{id};

    return [] unless defined $method;

    if ( $method eq 'initialize' ) {
        return [ _response( $id, {
            capabilities => {
                hoverProvider        => JSON::PP::true,
                textDocumentSync     => 1,
                publishDiagnostics   => JSON::PP::true,
            },
            serverInfo => { name => 'bkn', version => '0.0.1' },
        } ) ];
    }
    if ( $method eq 'initialized' ) {
        return [];
    }
    if ( $method eq 'shutdown' ) {
        $self->{shutdown} = 1;
        return [ _response( $id, undef ) ];
    }
    if ( $method eq 'exit' ) {
        $self->{exit} = 1;
        return [];
    }

    if ( $method eq 'textDocument/didOpen' ) {
        my $document = $params->{textDocument} // {};
        my $uri  = $document->{uri};
        my $text = $document->{text};
        return [] unless defined $uri && defined $text;
        $self->{documents}{$uri} = {
            text      => $text,
            version   => $document->{version} // 0,
            languageId => $document->{languageId} // 'brocken',
        };
        return [ $self->_diagnostics_notification( $uri, $text ) ];
    }

    if ( $method eq 'textDocument/didChange' ) {
        my $document = $params->{textDocument} // {};
        my $uri = $document->{uri};
        return [] unless defined $uri;
        my $changes = $params->{contentChanges} // [];
        my $text;
        for my $change (@$changes) {
            $text = $change->{text} if ref($change) eq 'HASH' && exists $change->{text};
        }
        return [] unless defined $text;
        $self->{documents}{$uri} = {
            %{ $self->{documents}{$uri} // {} },
            text    => $text,
            version => $document->{version} // ( ( $self->{documents}{$uri}{version} // 0 ) + 1 ),
        };
        return [ $self->_diagnostics_notification( $uri, $text ) ];
    }

    if ( $method eq 'textDocument/didClose' ) {
        my $document = $params->{textDocument} // {};
        my $uri = $document->{uri};
        return [] unless defined $uri;
        delete $self->{documents}{$uri};
        return [ _notification( 'textDocument/publishDiagnostics', {
            uri => $uri, diagnostics => [],
        } ) ];
    }

    if ( $method eq 'textDocument/hover' ) {
        my $document = $params->{textDocument} // {};
        my $uri      = $document->{uri};
        my $position = $params->{position} // {};
        my $text = defined $uri ? $self->_document_text($uri) : undef;
        my $result;
        if ( defined $text ) {
            $result = hover(
                $text,
                _uri_to_filename($uri),
                $position->{line}      // 0,
                $position->{character} // 0,
            );
        }
        return [ _response( $id, $result ) ];
    }

    return $has_id
        ? [ _error( $id, -32601, "Method not found: $method" ) ]
        : [];
}

sub read_message ($self) {
    my $fh = $self->{in};
    my $content_length;
    while ( defined( my $line = <$fh> ) ) {
        $line =~ s/\r?\n\z//;
        last if $line eq '';
        $content_length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
    }
    return undef unless defined $content_length;

    my $body = '';
    while ( length($body) < $content_length ) {
        my $chunk = '';
        my $read = read( $fh, $chunk, $content_length - length($body) );
        return undef unless defined $read;
        last if $read == 0;
        $body .= $chunk;
    }
    return undef unless length($body) == $content_length;

    my $message = eval { $JSON->decode($body) };
    return { __error => $@ // 'invalid JSON' } if $@;
    return $message;
}

sub write_message ( $self, $message ) {
    my $payload = $JSON->encode($message);
    my $fh = $self->{out};
    print {$fh} 'Content-Length: ' . length($payload) . "\r\n\r\n" . $payload;
    return length($payload);
}

sub run ($self) {
    binmode( $self->{in},  ':raw' );
    binmode( $self->{out}, ':raw' );
    while ( !$self->should_exit ) {
        my $message = $self->read_message();
        last unless defined $message;
        for my $response ( @{ $self->handle_message($message) } ) {
            $self->write_message($response);
        }
    }
    return 1;
}

1;

__END__

=head1 NAME

Brocken::LSP - minimal stdio JSON-RPC layer for Brocken editor tooling

=head1 DESCRIPTION

This module implements Content-Length framing and the narrow method set needed for Pod6 hover and compiler
diagnostics. Language behavior is delegated to L<Brocken::Tooling>; the protocol layer holds only open document text
and parses JSON-RPC messages.
