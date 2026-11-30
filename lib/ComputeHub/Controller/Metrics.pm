package ComputeHub::Controller::Metrics;
use v5.42;
use Mojo::Base 'Mojolicious::Controller';

use Mojo::Promise;
use Mojo::Util qw(steady_time);

sub snapshot ($c) {
    my $started = steady_time;
    $c->render_later;
    return Mojo::Promise->resolve->then(sub { $c->app->lifecycle_work->metrics_p($started) })->then(
        sub ($data = undef) { _render_snapshot($c, $data) },
        sub (@) { _render_snapshot($c, undef) },
    );
}

sub _render_snapshot ($c, $data) {
    my @lines = _gauge('metrics_snapshot_available', undef, $data ? 1 : 0);
    my $state = 'unknown';
    if ($data) {
        for my $name (qw(pending_deliveries blocked_deliveries oldest_due_seconds expired_worker_leases)) {
            push @lines, _gauge("lifecycle_$name", undef, $data->{$name});
        }
        my $workers = $data->{workers};
        $state = $workers ? $workers->{state} : 'uninitialized';
        if ($workers) {
            push @lines, _gauge('lifecycle_worker_registrations', 'state',
                [recent => $workers->{recent_heartbeats}], [stale => $workers->{stale_heartbeats}]);
        }

        my $operations = 'computehub_lifecycle_operations';
        push @lines, "# TYPE $operations gauge";
        foreach my $row (@{$data->{operations}}) {
            my ($action, $status, $code, $count) = @$row{qw(action status code count)};
            push @lines, qq{${operations}{action="$action",status="$status",code="$code"} $count};
        }
        my @jobs = map { [$_->{state}, $_->{count}] } @{$data->{jobs}};
        push @lines, _gauge('lifecycle_queue_jobs', 'state', @jobs);
    }
    push @lines, _gauge('lifecycle_worker_state', 'state', [$state => 1]);
    $c->res->headers->content_type('text/plain; version=0.0.4; charset=utf-8');
    $c->res->headers->cache_control('no-store');
    return $c->render(status => $data ? 200 : 503, data => join("\n", @lines, ''));
}

sub _gauge ($name, $label, @values) {
    $name = "computehub_$name";
    my $type = "# TYPE $name gauge";
    return ($type, "$name $values[0]") unless defined $label;
    return ($type, map { qq{${name}{$label="$_->[0]"} $_->[1]} } @values);
}

1;

=head1 NAME

ComputeHub::Controller::Metrics - protected Prometheus diagnostics

=head1 METHODS

=head2 snapshot($controller)

Handle the authenticated metrics route. Defer rendering and return a promise
that renders a read-only Prometheus snapshot with HTTP 200, or an availability
gauge and HTTP 503 when diagnostics fail or exceed the shared deadline.
The deadline starts before dispatch. Rendering can finish before the timed-out
diagnostic child is reaped.

=cut
