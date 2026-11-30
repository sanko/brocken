use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use File::Basename qw[dirname];
use File::Spec     ();
use File::Temp     qw[tempdir];
use Brocken::Katsuro::Formatter;

sub format_source ( $source, $filename = '(test)' ) {
    return Brocken::Katsuro::Formatter->new( source => $source, filename => $filename )->format();
}
subtest 'canonical indentation, spacing, and K&R braces' => sub {
    my $source = <<'BROCKEN';
sub f(i64 $n){my $x=$n+1;if($x>2){say('big');}else{say('small');}return $x;}
exit   f(1)   ;
BROCKEN
    my $expected = <<'BROCKEN';
sub f(i64 $n) {
    my $x = $n + 1;
    if ($x > 2) {
        say('big');
    } else {
        say('small');
    }
    return $x;
}
exit f(1);
BROCKEN
    my $formatted = format_source($source);
    is $formatted,                $expected,  'messy source is pretty-printed canonically';
    is format_source($formatted), $formatted, 'formatter output is idempotent';
};
subtest 'mutex declarations and lock statements get canonical spacing' => sub {
    my $source = <<'BROCKEN';
use feature 'brocken_shared_threads';
my mutex $mu=Brocken::mutex_create();
my condvar $cv=Brocken::condvar_create();
my rwlock $rw=Brocken::rwlock_create();
my barrier $bar=Brocken::barrier_create(3);
lock($mu){my i64 $x=1;Brocken::condvar_wait($cv,$mu);}
read_lock($rw){my i64 $r=1;}
write_lock($rw){my i64 $w=2;}
Brocken::barrier_wait($bar);
BROCKEN
    my $expected = <<'BROCKEN';
use feature 'brocken_shared_threads';
my mutex $mu = Brocken::mutex_create();
my condvar $cv = Brocken::condvar_create();
my rwlock $rw = Brocken::rwlock_create();
my barrier $bar = Brocken::barrier_create(3);
lock ($mu) {
    my i64 $x = 1;
    Brocken::condvar_wait($cv, $mu);
}
read_lock ($rw) {
    my i64 $r = 1;
}
write_lock ($rw) {
    my i64 $w = 2;
}
Brocken::barrier_wait($bar);
BROCKEN
    my $formatted = format_source($source);
    is $formatted,                $expected,  'mutex, condvar, rwlock, barrier, and scoped locks are formatted canonically';
    is format_source($formatted), $formatted, 'barrier, rwlock, and lock formatting is idempotent';
};
subtest 'strings, comments, and quote-like literals stay opaque' => sub {
    my $source = <<'BROCKEN';
#   keep this # and its spacing
my $a='x;{y}';my $b=q{raw   body};my @w=qw(one   two);say($a,$b); # trailing   comment
exit 0;
BROCKEN
    my $formatted = format_source($source);
    like $formatted, qr/^#   keep this # and its spacing$/m, 'leading comment is preserved verbatim';
    like $formatted, qr/^my \$a = 'x;\{y\}';$/m,             'single-quoted braces and semicolons are untouched';
    like $formatted, qr/my \$b = q\{raw   body\};/m,         'quote-like raw body keeps its whitespace';
    like $formatted, qr/my \@w = qw\(one   two\);/m,         'qw list keeps its whitespace';
    like $formatted, qr/; # trailing   comment$/m,           'trailing comment gets one separating space';
    is format_source($formatted), $formatted, 'opaque literals remain idempotent';
};
subtest 'POD and data regions are copied byte for byte' => sub {
    my $source    = "=head1 TITLE\nbody   \n\n=cut\nsub greet(String \$who){say(\$who);}\n__DATA__\nraw   \n";
    my $formatted = format_source($source);
    like $formatted, qr/\A=head1 TITLE\nbody   \n\n=cut\n/, 'POD prefix is unchanged';
    like $formatted, qr/^sub greet\(String \$who\) \{$/m,   'code after POD is formatted';
    like $formatted, qr/^    say\(\$who\);$/m,              'code body is indented';
    like $formatted, qr/__DATA__\nraw   \n\z/,              'data tail is unchanged';
    is format_source($formatted), $formatted, 'POD/data formatting is idempotent';
};
subtest 'parse gate refuses invalid source' => sub {
    my $ok = eval { format_source("sub {\n"); 1 };
    ok !$ok, 'unparseable source is rejected';
    like $@, qr/Expected subroutine name after 'sub'/, 'compiler diagnostic is preserved';
};
subtest 'bkn fmt uses the parser-backed formatter' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = File::Spec->catfile( $dir, 'fmt.brocken' );
    open my $fh, '>', $file or die "Cannot write $file: $!\n";
    print {$fh} <<'BROCKEN';
sub f(i64 $n){my $x=$n+1;return $x;}
exit f(1);
BROCKEN
    close $fh;
    my $lib   = File::Spec->catdir( dirname(__FILE__), '..', '..', 'blib', 'lib' );
    my $bkn   = File::Spec->catfile( dirname(__FILE__), '..', '..', 'bin', 'bkn' );
    my $check = capture( $^X, '-I', $lib, $bkn, 'fmt', '--check', $file );
    is $check->{exit}, 1, '--check exits nonzero when formatting would change';
    like $check->{stdout}, qr/would be formatted/, '--check reports the file';
    my $diff = capture( $^X, '-I', $lib, $bkn, 'fmt', '--diff', $file );
    is $diff->{exit}, 0, '--diff succeeds';
    like $diff->{stdout}, qr/^--- \Q$file\E$/m,         '--diff prints an old-file header';
    like $diff->{stdout}, qr/^\+sub f\(i64 \$n\) \{$/m, '--diff shows canonical output';
    open my $in, '<', $file or die "Cannot read $file: $!\n";
    my $formatted = do { local $/; <$in> };
    close $in;
    is $formatted, <<'BROCKEN', 'bkn fmt wrote the formatted file';
sub f(i64 $n) {
    my $x = $n + 1;
    return $x;
}
exit f(1);
BROCKEN
    my $clean = capture( $^X, '-I', $lib, $bkn, 'fmt', '--check', $file );
    is $clean->{exit},   0,  '--check exits clean on formatted source';
    is $clean->{stdout}, '', '--check is quiet when nothing changes';
};

sub capture (@command) {
    open my $fh, '-|', @command or die "Cannot run @command: $!\n";
    my $stdout = do { local $/; <$fh> };
    close $fh;
    my $status = $? >> 8;
    return { stdout => $stdout, exit => $status };
}
subtest 'once and permit declarations and scopes get canonical spacing' => sub {
    my $source = <<'BROCKEN';
use feature 'brocken_shared_threads';
my once $o=Brocken::once_create();
my semaphore $s=Brocken::semaphore_create(1);
once($o){my i64 $x=1;Brocken::once_finish($o,1);}
permit($s){my i64 $y=2;Brocken::semaphore_post($s);}
BROCKEN
    my $expected = <<'BROCKEN';
use feature 'brocken_shared_threads';
my once $o = Brocken::once_create();
my semaphore $s = Brocken::semaphore_create(1);
once ($o) {
    my i64 $x = 1;
    Brocken::once_finish($o, 1);
}
permit ($s) {
    my i64 $y = 2;
    Brocken::semaphore_post($s);
}
BROCKEN
    my $formatted = format_source($source);
    is $formatted,                $expected,  'once, semaphore, and permit are formatted canonically';
    is format_source($formatted), $formatted, 'once and permit formatting is idempotent';
};
done_testing;
