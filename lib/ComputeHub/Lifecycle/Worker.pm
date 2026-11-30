package ComputeHub::Lifecycle::Worker;
use v5.42;
use Mojo::Base -base;

has 'work';
has 'provider';

sub perform ($self, $id, $generation) {
    my $claimed = $self->work->claim_job($id, $generation);
    return $claimed if $claimed->{error};
    my $claim = $claimed->{data} or return {};

    my $response = eval { $self->provider->apply($claim) };
    my $result = $response ? $response->{data} : undef;
    return $self->work->finish_job($claim, $result // {kind => 'unknown'});
}

1;

=head1 NAME

ComputeHub::Lifecycle::Worker - execute one fenced lifecycle delivery

=head1 METHODS

=head2 perform($id, $generation)

Claim the delivered operation, invoke the provider with the fenced claim, and
settle the result. Claim, simulator effect and finalization have separate
transaction boundaries. Missing provider results are treated as unknown.
Return the work service result, or an empty hash when the job cannot claim
the operation.

=cut
