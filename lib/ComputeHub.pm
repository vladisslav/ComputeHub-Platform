package ComputeHub;
use v5.42;
use Mojo::Base 'Mojolicious';

use ComputeHub::Config;
use ComputeHub::Controller::Resources;
use ComputeHub::Database;
use ComputeHub::HTTP::DatabaseAdmission;
use ComputeHub::HTTP::DatabaseExecutor;
use ComputeHub::Service::Lifecycle;
use ComputeHub::Service::Resources;
use ComputeHub::Service::Work;
use Mojo::JSON qw(to_json);
use Mojo::Promise;
use Mojo::Util qw(steady_time);
use Scalar::Util qw(weaken);

has database => sub ($self) {
    return ComputeHub::Database->new(settings => ComputeHub::Config::load_database(\%ENV, $self->mode));
};
has resource_service => sub ($self) {
    return ComputeHub::Service::Resources->new(database => $self->database);
};
has lifecycle_service => sub ($self) {
    return ComputeHub::Service::Lifecycle->new(database => $self->database);
};
has lifecycle_work => sub ($self) {
    return ComputeHub::Service::Work->new(database => $self->database);
};
# Keep callbacks weakly linked to the app. Each executor retains its child-local
# pool across requests and the admission scheduler belongs to the HTTP worker.
has database_executor => sub ($self) {
    weaken($self);
    my $work = sub ($service, $operation, $args) {
        my $started = steady_time;
        my $checkout = {};
        local $ComputeHub::Service::Database::observe_checkout = sub ($timing) { $checkout = $timing };
        my $result = $self->_run_http_service($service, $operation, $args);
        return $result unless ref $result eq 'HASH';
        return {%$result, _database_timing => {%$checkout, executor_pid => $$,
            operation_seconds => steady_time - $started - ($checkout->{checkout_seconds} // 0)}};
    };
    return ComputeHub::HTTP::DatabaseAdmission->new(
        executors => [map { ComputeHub::HTTP::DatabaseExecutor->new(work => $work) } 1 .. 2],
        observe => sub ($tx, $event) {
            $self->log->info({event => 'http.database', pid => $$, %$event,
                request_id => $tx->req->request_id}) if $self && $tx;
        },
    );
};

# Resolve one validated service call to the existing response envelope. Only
# test mode runs injected services inline, where database configuration is off.
# Production writes use the flag to reconcile a lost executor response.
sub execute_resource_p ($self, $service, $operation, $args, $writes, $tx = undef) {
    if ($self->mode eq 'test') {
        my $response = eval { $self->_run_http_service($service, $operation, $args) };
        return Mojo::Promise->resolve(ref $response eq 'HASH' ? $response : {error => 'internal_error'});
    }
    return $self->database_executor->execute_p($service, $operation, $args, $writes, $tx);
}

sub _run_http_service ($self, $service_name, $operation, $args) {
    my $service = eval { $self->$service_name } or return {error => 'db_unavailable'};
    return $service->$operation(@$args);
}

sub startup ($self) {
    my $settings = ComputeHub::Config::load_application(\%ENV, $self->mode);
    $self->secrets([$settings->{mojo_secret}]) if defined $settings->{mojo_secret};
    push @{$self->commands->namespaces}, 'ComputeHub::Command';

    $self->log->level('info')->format(sub ($time, $level, @messages) {
        my $fields = @messages == 1 && ref($messages[0]) eq 'HASH'
            ? $messages[0] : {event => 'framework.message'};
        return to_json({time => $time, level => $level, %$fields}) . "\n";
    });
    $self->hook(before_dispatch => sub ($c) {
        my $started = steady_time;
        $c->res->headers->header('X-Request-ID' => $c->req->request_id);
        $c->tx->once(finish => sub ($tx) {
            # Templates keep identifiers and query strings out of route classes.
            my $method = $tx->req->method;
            $method = 'OTHER' unless $method =~ /\A(?:GET|HEAD|POST|PATCH|DELETE)\z/;
            my $endpoint = $c->match->endpoint;
            my $route = $method . ' ' . (defined $endpoint ? $endpoint->to_string : 'unmatched');
            $c->app->log->info({event => 'http.completed', pid => $$, route => $route,
                status => $tx->res->code // 0, duration_seconds => steady_time - $started,
                request_id => $tx->req->request_id});
        });
    });
    $self->helper('reply.exception' => sub ($c, @) {
        $c->app->log->error({event => 'http.error', request_id => $c->req->request_id});
        return $c->render(status => 500, json => {error => 'internal_error'});
    });
    $self->helper('reply.not_found' => sub ($c, @) {
        return $c->render(status => 404, json => {error => 'not_found'});
    });

    $self->get('/health/live')->to(cb => sub ($c) {
        return $c->render(status => 200, json => {status => 'ok'});
    });
    $self->get('/health/ready')->to(cb => sub ($c) {
        $c->render_later;
        return Mojo::Promise->resolve->then(sub { $c->app->database->ready_p })->then(
            sub ($ready = 0) { _render_readiness($c, $ready) },
            sub { _render_readiness($c, 0) },
        );
    });

    my $metrics = $self->routes->under('/metrics')->to(cb => sub ($c) {
        return ComputeHub::Controller::Resources::authenticate($c, $settings->{api_token});
    });
    $metrics->get('/')->to('metrics#snapshot');

    my $api = $self->routes->under('/v1')->to(cb => sub ($c) {
        return ComputeHub::Controller::Resources::authenticate($c, $settings->{api_token});
    });
    $api->post('/nodes')->to('resources#register_node');
    $api->get('/nodes')->to('resources#list_nodes');
    $api->get('/nodes/#id')->to('resources#get_node');
    $api->patch('/nodes/#id')->to('resources#set_availability');
    $api->post('/reservations')->to('resources#create_reservation');
    $api->get('/reservations')->to('resources#list_reservations');
    $api->get('/reservations/#id')->to('resources#get_reservation');
    $api->delete('/reservations/#id')->to('resources#release_reservation');
    $api->post('/instances')->to('resources#provision_instance');
    $api->get('/instances')->to('resources#list_instances');
    $api->get('/instances/#id')->to('resources#get_instance');
    $api->post('/instances/#id/actions')->to('resources#instance_action');
    $api->delete('/instances/#id')->to('resources#delete_instance');
    $api->get('/operations/#id')->to('resources#get_operation');
}

sub _render_readiness ($c, $ready) {
    my $status = $ready ? 'ok' : 'unavailable';
    $c->app->log->info({event => 'health.ready', request_id => $c->req->request_id, status => $status});
    return $c->render(status => $ready ? 200 : 503, json => {status => $status});
}

1;
