use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

# Historical Perl source often begins with pragmas that Brocken does not need but must not reject. These cases pin the
# full parse/compile/run path, not just the token stream. The pragmas are recorded by the parser and produce no AST.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'use VERSION and no-op pragmas compile and run' => sub {
    native_case( <<'BROCKEN', 42, 'v5.42, 5.004, strict, and warnings are consumed' );
use v5.42;
use 5.004;
use strict;
use warnings;
my i64 $x = 42;
no strict;
no warnings;
exit $x;
BROCKEN
};

subtest 'Brocken features still work alongside compatibility pragmas' => sub {
    native_case( <<'BROCKEN', 7, 'use feature and no feature keep their meaning' );
use v5.4;
use strict;
use feature 'brocken_native_types';
my i128 $x = 7;
my i64 $y = $x;
exit $y;
BROCKEN
};

done_testing;
