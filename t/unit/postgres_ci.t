use v5.42;
use Cwd qw(abs_path getcwd);
use File::Temp qw(tempdir tempfile);
use IPC::Open3 qw(open3);
use Test2::V0;
use lib 't/lib';
use ComputeHub::Test::PostgresCI qw(check_tap run_test_file);

my @cases = (
    ['passing trailing plan', "ok 1 - a check\n1..1\n", 1, 0, []],
    ['partial skip', "1..2\nok 1\nok 2 # SKIP unavailable case\n", 1, 1, []],
    ['failed assertion', "1..1\nnot ok 1 - synthetic diagnostic\n", 1, 0, ['failed assertions']],
    ['short plan', "1..2\nok 1\n", 1, 0, ['invalid TAP']],
    ['invalid TAP mixed with valid checks', "ok 1\nbroken TAP with synthetic diagnostic\n1..1\n",
        1, 0, ['invalid TAP']],
    ['empty output', '', 0, 0, ['invalid TAP', 'zero executed checks']],
    ['no assertions', "# diagnostic only\n", 0, 0, ['invalid TAP', 'zero executed checks']],
    ['all assertions skipped', "1..2\nok 1 # SKIP first\nok 2 # SKIP second\n", 0, 2,
        ['zero executed checks']],
    ['skip_all', "1..0 # SKIP synthetic diagnostic\n", 0, 0, ['skip_all']],
    ['bailout', "ok 1\n1..1\nBail out! synthetic diagnostic\n", 1, 0, ['bailout']],
    ['Test2 subtest counts only as one check', "ok 1 - subtest {\n    ok 1\n    1..1\n}\n1..1\n", 1, 0, []],
    ['unterminated Test2 subtest', "ok 1 - subtest {\n    ok 1\n    1..1\n1..1\n", 1, 0, ['invalid TAP']],
    ['invalid nested Test2 plan', "ok 1 - nested {\n    ok 1\n    1..2\n}\n1..1\n", 1, 0, ['invalid TAP']],
    ['a passing wrapper cannot hide a failed subtest', "ok 1 - nested {\n    not ok 1\n    1..1\n}\n1..1\n",
        1, 0, ['failed assertions']],
    ['Test2 TODO subtest with a deeper buffered test', <<'TAP', 1, 0, []],
ok 1 - nested { # TODO pending
    not ok 1 - expected failure # TODO
    ok 2 - deeper { #
        ok 1 #
        1..1
    }
    1..2
}
1..1
TAP
    ['a TODO wrapper accounts for its nested failure', "not ok 1 - nested { # TODO pending\n    not ok 1\n    1..1\n}\n1..1\n",
        1, 0, []],
    ['a brace inside a TODO reason is not a subtest opener', "not ok 1 - pending # TODO literal {\n1..1\n", 1, 0, []],
    ['TAP 13 subtest counts only as one check', "TAP version 13\n# Subtest: nested\n    1..1\n    ok 1\nok 1 - nested\n1..1\n",
        1, 0, []],
    ['invalid standard subtest plan', "TAP version 13\n# Subtest: nested\n    1..1\n    ok 2\nok 1 - nested\n1..1\n",
        1, 0, ['invalid TAP']],
    ['invalid token inside a standard subtest',
        "# Subtest: nested\n    ok 1\n    malformed inner token\n    1..1\nok 1 - nested\n1..1\n", 1, 0, ['invalid TAP']],
    ['recursive standard subtest with YAML diagnostics and a top-level skip', <<'TAP', 1, 1, []],
TAP version 13
# Subtest: outer
    # Subtest: inner
        ok 1
          ---
          example: diagnostic
          ...
        1..1
    ok 1 - inner
    1..1
ok 1 - outer
ok 2 # SKIP optional
1..2
TAP
    ['a nested bailout fails the file', "ok 1 - nested {\n    ok 1\n    1..1\n    Bail out! nested reason\n}\n1..1\n",
        1, 0, ['bailout']],
);

for my $case (@cases) {
    my ($name, $tap, $executed, $skipped, $problems) = @$case;
    is check_tap($tap), {executed => $executed, skipped => $skipped, problems => $problems}, $name;
}

subtest 'required case evidence comes from a completed top-level subtest' => sub {
    my @examples = (
        ['passing subtest', "ok 1 - tracked {\n    ok 1\n    1..1\n}\n1..1\n", 1],
        ['ordinary assertion with the same name', "ok 1 - tracked\n1..1\n", 0],
        ['skipped checks inside the subtest', "ok 1 - tracked {\n    ok 1 # SKIP synthetic\n    1..1\n}\n1..1\n", 0],
        ['TODO case', "ok 1 - tracked { # TODO synthetic\n    ok 1\n    1..1\n}\n1..1\n", 0],
        ['malformed case', "ok 1 - tracked {\n    ok 1\n    1..2\n}\n1..1\n", 0],
        ['failing case', "not ok 1 - tracked {\n    not ok 1\n    1..1\n}\n1..1\n", 0],
        ['tracked name nested inside another subtest',
            "ok 1 - outer {\n    ok 1 - tracked {\n        ok 1\n        1..1\n    }\n    1..1\n}\n1..1\n", 0],
    );
    for my $example (@examples) {
        my ($name, $tap, $passed) = @$example;
        my $result = check_tap($tap, ['tracked']);
        is $result->{cases}, {tracked => $passed}, "evaluates $name";
    }
};

sub write_fixture ($path, $source) {
    open my $fixture, '>', $path or die "Cannot create the synthetic TAP fixture: $!";
    print {$fixture} $source;
    close $fixture or die "Cannot close the synthetic TAP fixture: $!";
}

sub runner_output ($dir) {
    my $root = getcwd();
    my $runner = abs_path('script/test_postgres_ci');
    my $errors = tempfile();
    chdir $dir or die "Cannot enter the synthetic checkout: $!";
    # A file for stderr lets the runner finish even if it emits more than a
    # pipe can buffer while stdout is being read.
    my $pid = open3(undef, my $output, '>&' . fileno($errors), $^X, $runner);
    chdir $root or die "Cannot return to the checkout: $!";
    local $/;
    my $summary = <$output> // '';
    waitpid($pid, 0) == $pid or die "Cannot wait for the PostgreSQL CI runner: $!";
    my $status = $?;
    seek($errors, 0, 0) or die "Cannot read the synthetic runner stderr: $!";
    return ($status, $summary, scalar(<$errors>) // '');
}

my $dir = tempdir(CLEANUP => 1);
is run_test_file("$dir/missing.t"), {executed => 0, skipped => 0, problems => ['missing test file']},
    'a missing required file fails';

my $file = "$dir/child with spaces.t";
write_fixture($file, <<'PERL');
die "expected application library path\n" unless grep { $_ eq 'lib' } @INC;
print "1..1\nok 1 - synthetic stdout payload\n";
print STDERR "synthetic stderr payload\n";
exit 7;
PERL
is run_test_file($file), {executed => 1, skipped => 0, problems => ['child exit 7']},
    'passing-looking TAP cannot disguise a nonzero process exit';

write_fixture($file, <<'PERL');
$| = 1;
print "1..1\nok 1\n";
kill TERM => $$ or die "could not send synthetic signal\n";
PERL
is run_test_file($file), {executed => 1, skipped => 0, problems => ['child signal 15']},
    'passing-looking TAP cannot disguise termination by a signal';

subtest 'the CI command reports the fixed required lane' => sub {
    mkdir("$dir/t") && mkdir("$dir/t/integration") or die "Cannot create the synthetic checkout: $!";
    my %tracked = (
        migrations => ['one pending or running operation per instance'],
        lifecycle => ['an expired claim is rejected before its fence is replaced',
            'recovery reconciles a receipt from an in-flight simulator transaction'],
    );
    for my $name (qw(migrations resources lifecycle lifecycle_minion)) {
        my @tap = ('ok 1 - synthetic-secret-passing-stdout', 'ok 2 # SKIP synthetic-secret-skip-reason');
        my $count = 2;
        for my $case (@{$tracked{$name} // []}) {
            push @tap, 'ok ' . ++$count . " - $case {", '    ok 1 - synthetic-secret-inner', '    1..1', '}';
        }
        push @tap, "1..$count";
        write_fixture("$dir/t/integration/$name.t", "print <<'TAP';\n" . join("\n", @tap) . "\nTAP\n"
            . 'print STDERR "synthetic-secret-passing-stderr\n";');
    }

    my ($status, $summary, $stderr) = runner_output($dir);
    is $status, 0, 'the job passes when all four files execute passing checks';
    unlike $summary . $stderr, qr/synthetic-secret-/, 'passing child payloads stay out of both streams';
    is $summary, <<'SUMMARY', 'reports only the fixed cases, paths, counts and optional opt-ins';
PASS t/integration/migrations.t (executed=2, skipped=1)
  PASS one pending or running operation per instance
PASS t/integration/resources.t (executed=1, skipped=1)
PASS t/integration/lifecycle.t (executed=3, skipped=1)
  PASS an expired claim is rejected before its fence is replaced
  PASS recovery reconciles a receipt from an in-flight simulator transaction
PASS t/integration/lifecycle_minion.t (executed=1, skipped=1)
Optional drills omitted from the required run
  t/integration/lifecycle_process.t (COMPUTEHUB_RUN_PROCESS_TESTS=1)
  t/integration/postgres_faults.t (COMPUTEHUB_RUN_PG_FAULT_TESTS=1)
  t/integration/lifecycle_load.t (COMPUTEHUB_RUN_LOAD_TESTS=1)
  t/integration/lifecycle_reload.t (COMPUTEHUB_RUN_LOAD_TESTS=1)
SUMMARY

    write_fixture("$dir/t/integration/lifecycle.t", <<'PERL');
print "1..2\nok 1 - passing unrelated check\nok 2 - an expired claim is rejected before its fence is replaced # SKIP synthetic-secret-skipped-case\n";
PERL
    write_fixture("$dir/t/integration/migrations.t", 'print "1..1\nok 1 - passing unrelated check\n";');
    ($status, $summary, $stderr) = runner_output($dir);
    ok $status != 0, 'missing or skipped regressions fail the job even with other passing checks';
    like $summary, qr/^FAIL t\/integration\/migrations\.t \(executed=1, skipped=0\) - required case did not pass$/m,
        'a file with passing TAP still fails if its regression is missing';
    like $summary, qr/^  FAIL one pending or running operation per instance$/m, 'reports a missing case with its fixed label';
    like $summary, qr/^FAIL t\/integration\/lifecycle\.t \(executed=1, skipped=1\) - required case did not pass$/m,
        'a file with passing TAP still fails if its regression is skipped';
    like $summary, qr/^  FAIL an expired claim is rejected before its fence is replaced$/m,
        'reports a skipped case with its fixed label';
    unlike $summary . $stderr, qr/synthetic-secret-/, 'a marker in a case skip reason stays out of both streams';

    write_fixture("$dir/t/integration/migrations.t", 'print "1..0 # SKIP synthetic reason\n";');
    ($status, $summary, $stderr) = runner_output($dir);
    ok $status != 0, 'a wholly skipped file makes the job fail';
    like $summary, qr/^FAIL t\/integration\/migrations\.t \(executed=0, skipped=0\) - skip_all, required case did not pass$/m,
        'the job explains which required file did not run';
    like $summary, qr/^PASS t\/integration\/lifecycle_minion\.t /m, 'continues through the other required files';

    write_fixture("$dir/t/integration/migrations.t", <<'PERL');
print "1..1\nnot ok 1 - synthetic-secret-failure-stdout\nsynthetic-secret-malformed-tap\n";
print STDERR "synthetic-secret-failure-stderr\n";
PERL
    ($status, $summary, $stderr) = runner_output($dir);
    ok $status != 0, 'malformed failing TAP makes the job fail';
    like $summary, qr/^FAIL t\/integration\/migrations\.t \(executed=1, skipped=0\) - invalid TAP, failed assertions, required case did not pass$/m,
        'the failure summary retains only fixed failure categories';
    unlike $summary . $stderr, qr/synthetic-secret-/, 'failing child payloads stay out of both streams';
};

done_testing;
