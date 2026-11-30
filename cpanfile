requires 'perl', '5.042000';
requires 'Mojolicious', '9.54';
requires 'Mojo::Pg', '5.01';
requires 'Minion', '12.0';

on test => sub {
    requires 'DBI';
    requires 'Test2::V0', '1.302226';
    requires 'Devel::Cover', '== 1.52';
    requires 'Perl::Critic', '== 1.156';
};
