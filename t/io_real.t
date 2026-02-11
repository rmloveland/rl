use strict;
use warnings;
use Test::More;

# We require rl.pl to get the packages, but we'll mock the dependencies.
require "./rl.pl";

# Mock PTY
package MockPTY;
sub new { bless {}, shift }
sub master_fh { return \*STDOUT } # doesn't matter much for unit testing _process_child_output
sub try_wait { undef }

# Mock Readline
package MockRL;
sub new {
    my ($class, %args) = @_;
    return bless {
        supports_cb => $args{supports_cb} // 0,
        prompts     => [],
    }, $class;
}
sub supports_callback { $_[0]->{supports_cb} }
sub install_callback   { }
sub uninstall_callback { }
sub load_history_file  { }
sub save_history_file  { }
sub set_prompt {
    my ($self, $p) = @_;
    push @{$self->{prompts}}, $p;
}

package main;

subtest "Prompt Detection and Event Generation" => sub {
    my $rl = MockRL->new(supports_cb => 1);
    my $pty = MockPTY->new();
    my $io = RL::IO::Real->new(
        pty => $pty,
        rl  => $rl,
        no_history => 1,
    );

    # Simulate child output with a prompt
    $io->_process_child_output("Hello\nWorld> ");

    is(scalar @{$io->{events}}, 1, "One event generated");
    is($io->{events}->[0]{type}, 'pty', "Event type is pty");
    is($io->{events}->[0]{data}, "Hello\n", "Event data is the complete line");
    is($io->{_promptbuf}, "World> ", "Prompt buffer captured trailing fragment");
    is_deeply($rl->{prompts}, ["World> "], "set_prompt called on backend");

    # Append more output to the prompt
    $io->{events} = [];
    $io->_process_child_output("still prompt");
    is(scalar @{$io->{events}}, 0, "No new events for continued prompt");
    is($io->{_promptbuf}, "World> still prompt", "Prompt buffer updated");
    is($rl->{prompts}->[-1], "World> still prompt", "set_prompt called again");

    # Finish the line
    $io->_process_child_output("\nNext: ");
    is(scalar @{$io->{events}}, 1, "New event after newline");
    is($io->{events}->[0]{data}, "World> still prompt\n", "Previous prompt became a full line");
    is($io->{_promptbuf}, "Next: ", "New prompt captured");
};

subtest "Carriage Return Handling (No Normalization to LF)" => sub {
    my $rl = MockRL->new(supports_cb => 1);
    my $pty = MockPTY->new();
    my $io = RL::IO::Real->new(
        pty => $pty,
        rl  => $rl,
        no_history => 1,
    );

    # Test that \r is preserved in the prompt/output and not turned into \n
    # (which would trigger premature line completion)
    $io->_process_child_output("Progress: 50%\r");
    is(scalar @{$io->{events}}, 0, "No event generated for \r");
    is($io->{_promptbuf}, "Progress: 50%\r", "Prompt buffer contains \r");
    
    $io->_process_child_output("Progress: 100%\nDone\n");
    is(scalar @{$io->{events}}, 2, "Two lines generated");
    is($io->{events}->[0]{data}, "Progress: 50%\rProgress: 100%\n", "First line preserved \r");
    is($io->{events}->[1]{data}, "Done\n", "Second line correct");
};

done_testing();