package ComputeHub::Test::PostgresCI;

use v5.42;
use Exporter 'import';
use File::Spec;
use POSIX qw(_exit WEXITSTATUS WIFEXITED WIFSIGNALED WTERMSIG);
use TAP::Parser;

our @EXPORT_OK = qw(check_tap run_test_file);

my $buffered_subtest_open = qr/[ \t]\{(?:[ \t]+#[ \t]*)?[ \t]*\z/;

=head1 NAME

ComputeHub::Test::PostgresCI - classify required PostgreSQL test results

=head1 FUNCTIONS

=head2 check_tap($tap, $required_cases = [])

Return a hashref with the C<executed> and C<skipped> top-level counts and
an arrayref of fixed C<problems>. Nested TAP is validated without adding
its assertions to the outer counts. If given required subtest names,
C<cases> maps only those names to 1 for verified passes or 0 otherwise.
TAP descriptions and diagnostics can contain sensitive data and are
excluded from the result.

=cut

sub check_tap ($tap, $required_cases = []) {
    my %cases = map { $_ => undef } @$required_cases;
    my ($parser, $invalid, $bailout, $failed) = _parse_tap($tap, 12, \%cases);
    my $skipped = $parser->skipped;
    my $executed = $parser->tests_run - $skipped;
    my @problems;
    push @problems, 'invalid TAP' if $invalid;
    push @problems, 'bailout' if $bailout;
    push @problems, 'failed assertions' if $failed;
    if ($parser->skip_all) {
        push @problems, 'skip_all';
    }
    elsif (!$executed) {
        push @problems, 'zero executed checks';
    }
    my $result = {executed => $executed, skipped => $skipped, problems => \@problems};
    if (%cases) {
        $result->{cases} = {map { $_ => (!$invalid && !$bailout && $cases{$_} ? 1 : 0) } @$required_cases};
    }
    return $result;
}

sub _parse_tap ($tap, $inherited_version, $cases = undef) {
    # A nested stream may omit its TAP version. Inherit the enclosing
    # grammar so TAP 13 YAML and other version-specific tokens still parse.
    if ($inherited_version >= 13 && $tap !~ /\ATAP[ \t]+version[ \t]+\d+/i) {
        $tap = "TAP version $inherited_version\n$tap";
    }
    my $parser = TAP::Parser->new({tap => "$tap\n"});
    my ($subtest, $invalid, $bailout, $failed);

    while (my $result = $parser->next) {
        my $line = $result->raw;
        if ($subtest && $line =~ /\A {4}/) {
            # Strip one level so the core parser can check the nested plan.
            # A single YAML token may span several indented lines.
            $line =~ s/^ {4}//mg;
            push @{$subtest->{lines}}, $line;
            next;
        }
        next if $result->is_unknown && $line =~ /\A\s*\z/;

        if ($subtest) {
            # Test2 puts the wrapper before the body and closes it with a
            # brace. Standard indented TAP puts its wrapper after the body.
            my $braced = $subtest->{wrapper};
            my $wrapper = $braced ? ($line eq '}' ? $braced : undef) : ($result->is_test ? $result : undef);
            if ($wrapper) {
                my ($inner_parser, $inner_invalid, $inner_bailout, $inner_failed) =
                    _parse_tap(join("\n", @{$subtest->{lines}}), $parser->version);
                $invalid ||= $inner_invalid;
                $bailout ||= $inner_bailout;
                # TODO applies to the wrapper's outcome, but cannot
                # excuse a malformed stream or an explicit bailout.
                $failed ||= $inner_failed && !$wrapper->has_todo;
                if ($cases && %$cases) {
                    my $name = $wrapper->description // '';
                    $name =~ s/\A-[ \t]+//;
                    $name =~ s/$buffered_subtest_open// if $braced;
                    if (exists $cases->{$name}) {
                        # A matching title on an ordinary assertion is not
                        # evidence. Require one complete, executed subtest.
                        my $passed = !defined($cases->{$name}) && $wrapper->is_actual_ok
                            && !$wrapper->has_skip && !$wrapper->has_todo
                            && !$inner_invalid && !$inner_bailout && !$inner_failed
                            && $inner_parser->tests_run > $inner_parser->skipped;
                        $cases->{$name} = $passed ? 1 : 0;
                    }
                }
            }
            else {
                $invalid = 1;
            }
            undef $subtest;
            next if $braced && $wrapper;
        }

        if ($result->is_test && ($result->description // '') =~ $buffered_subtest_open) {
            # The parsed description excludes TODO/SKIP directives. A
            # literal brace in a directive's reason cannot start a body.
            $subtest = {wrapper => $result, lines => []};
        }
        elsif ($result->is_comment && $line =~ /\A# Subtest:/) {
            $subtest = {lines => []};
        }
        $invalid ||= $result->is_unknown;
        $bailout ||= $result->is_bailout;
    }

    $invalid ||= $subtest || !$parser->is_good_plan || $parser->parse_errors;
    $failed ||= $parser->failed;
    return ($parser, $invalid, $bailout, $failed);
}

=head2 run_test_file($path, $required_cases = [])

Run the given C<.t> file with the current interpreter and C<-Ilib> from
the repository root. Wait for the child and return the C<check_tap>
result, including requested case evidence when TAP could be parsed, with
any process failures appended. Only the child's stdout is
parsed. Its stderr and raw TAP stay out of the caller's logs. Inherited
instrumentation should use quiet output, for example Devel::Cover with
C<-silent,1>, to keep the stdout stream valid TAP.

=cut

sub run_test_file ($path, $required_cases = []) {
    return {executed => 0, skipped => 0, problems => ['missing test file']} unless -f $path;

    my $pid = open my $child, '-|';
    return {executed => 0, skipped => 0, problems => ['could not start child']} unless defined $pid;
    if ($pid == 0) {
        # _exit avoids running anything inherited from the parent's Perl
        # process on setup failure. Exec starts a separate interpreter.
        open STDERR, '>', File::Spec->devnull or _exit(127);
        exec {$^X} $^X, '-Ilib', $path or _exit(127);
    }

    my ($tap, $read_failed);
    {
        local $/;
        local $! = 0;
        $tap = <$child>;
        $read_failed = $!;
    }
    my $closed = close $child;
    my $status = $?;

    # Some malformed input raises an exception in the parser. Its error
    # may contain raw TAP, so report only the fixed failure category.
    my $result = eval { check_tap($tap // '', $required_cases) }
        // {executed => 0, skipped => 0, problems => ['invalid TAP']};
    if (WIFEXITED($status) && WEXITSTATUS($status) != 0) {
        push @{$result->{problems}}, 'child exit ' . WEXITSTATUS($status);
    }
    elsif ($status != -1 && WIFSIGNALED($status)) {
        push @{$result->{problems}}, 'child signal ' . WTERMSIG($status);
    }
    elsif (!$closed || $status != 0) {
        push @{$result->{problems}}, 'could not wait for child';
    }
    push @{$result->{problems}}, 'could not read child TAP' if $read_failed;
    return $result;
}

1;
