package ComputeHub::Command::lifecycle_recover;
use v5.42;
use Mojo::Base 'Mojolicious::Command';

has description => 'Rearm one pending lifecycle operation with blocked delivery';
has usage => "Usage: APPLICATION lifecycle_recover --operation UUID\n";

sub run ($self, @args) {
    die "Specify --operation and a valid operation UUID.\n" unless @args == 2 && $args[0] eq '--operation'
        && $args[1] =~ /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i;
    my $id = lc $args[1];
    my $result = eval { $self->app->lifecycle_work->rearm($id) };
    die "Lifecycle recovery failed.\n" unless $result;
    my $error = $result->{error} // '';
    die "Lifecycle operation not found.\n" if $error eq 'not_found';
    die "The operation does not have a blocked pending delivery.\n" if $error eq 'delivery_not_blocked';
    die "Recovery outcome is unknown. Check lifecycle_status before retrying.\n" if $error eq 'write_outcome_unknown';
    die "Lifecycle recovery failed.\n" if length $error;
    say "Lifecycle delivery rearmed for $id.";
}

1;

=head1 NAME

ComputeHub::Command::lifecycle_recover - rearm a blocked pending delivery

=head1 METHODS

=head2 run(@args)

Validate C<--operation UUID> and request the guarded rearm transaction.
Print confirmation or raise a sanitized error. If commit cannot be
confirmed, consult C<lifecycle_status> before retrying.

=cut
