# t/core.t

use strict;
use warnings;
use Test::More;
use FindBin;

# Load packages from the single-file script without executing it
require "$FindBin::Bin/../rl.pl";

{

    package FakeIO;
    use strict;
    use warnings;

    sub new {
        my ( $class, %opt ) = @_;
        return bless {
            events  => $opt{events} || [],
            sent    => [],
            out     => '',
            history => [],
        }, $class;
    }

    sub next_event {
        my ($self) = @_;
        return shift @{ $self->{events} };
    }

    sub send_to_child {
        my ( $self, $bytes ) = @_;
        push @{ $self->{sent} }, $bytes;
        return 1;
    }

    sub write_output {
        my ( $self, $bytes ) = @_;
        $self->{out} .= $bytes if defined $bytes;
        return 1;
    }

    sub add_history {
        my ( $self, $line ) = @_;
        push @{ $self->{history} }, $line if defined $line;
        return 1;
    }

    sub sent { $_[0]->{sent} }
    sub out  { $_[0]->{out} }
    sub hist { $_[0]->{history} }
}

# --- Test 1: line events are sent to child with newline and recorded to history ---
{
    my $io = FakeIO->new(
        events => [
            { type => 'line',       line   => 'hello' },
            { type => 'line',       line   => 'world' },
            { type => 'child_exit', status => 0 },
        ]
    );

    RL::Core->run($io);

    is_deeply(
        $io->sent,
        [ "hello\n", "world\n" ],
        "core sends lines with newline"
    );
    is_deeply( $io->hist, [ 'hello', 'world' ], "core records history lines" );
}

# --- Test 2: PTY output is forwarded to output sink unchanged ---
{
    my $io = FakeIO->new(
        events => [
            { type => 'pty',        data   => "prompt> " },
            { type => 'pty',        data   => "result\n" },
            { type => 'child_exit', status => 0 },
        ]
    );

    RL::Core->run($io);

    is( $io->out, "prompt> result\n", "core forwards PTY output" );
}

# --- Test 3: Unknown events are ignored; loop ends on child_exit ---
{
    my $io = FakeIO->new(
        events => [
            { type => 'wat',        x      => 1 },
            { type => 'line',       line   => 'x' },
            { type => 'child_exit', status => 0 },
            { type => 'line',       line   => 'y' }, # should never be processed
        ]
    );

    RL::Core->run($io);

    is_deeply( $io->sent, ["x\n"],
        "core ignores unknown event and stops at child_exit" );
}

# --- Test 4: EOF (undef line) sends \x04 to child ---
{
    my $io = FakeIO->new(
        events => [
            { type => 'line',       line   => undef },
            { type => 'child_exit', status => 0 },
        ]
    );

    RL::Core->run($io);

    is_deeply( $io->sent, ["\x04"], "core sends 0x04 on EOF" );
}

# --- Test 5: child_exit status is returned to caller ---
{
    my $status = 7 << 8;
    my $io = FakeIO->new(
        events => [
            { type => 'child_exit', status => $status },
        ]
    );

    is( RL::Core->run($io), $status, "core returns child wait status" );
}

done_testing();
