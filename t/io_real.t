use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);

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
        lines       => $args{lines} || [],
    }, $class;
}
sub supports_callback { $_[0]->{supports_cb} }
sub install_callback   { }
sub uninstall_callback { }
sub load_history_file  { }
sub save_history_file  { }
sub read_line_blocking { shift @{ $_[0]->{lines} } }
sub add_history_line   { }
sub set_prompt {
    my ($self, $p) = @_;
    push @{$self->{prompts}}, $p;
}

package main;

sub _mode {
    my ($path) = @_;
    return ( stat($path) )[2] & 07777;
}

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

subtest "Blocking mode: Enter yields an empty line event" => sub {
    my $rl = MockRL->new(
        supports_cb => 0,
        lines       => [''],
    );
    my $pty = MockPTY->new();
    my $out = '';
    open my $stdout, '>', \$out or die "open scalar fh: $!";

    my $io = RL::IO::Real->new(
        pty       => $pty,
        rl        => $rl,
        no_history => 1,
        stdout_fh => $stdout,
    );

    my $ev = $io->next_event();
    is( $ev->{type}, 'line', "returns line event in blocking mode" );
    ok( defined $ev->{line}, "line is defined for Enter" );
    is( $ev->{line}, '', "empty Enter preserved as empty string" );
};

subtest "Blocking mode: prompt churn still preserves Enter" => sub {
    my $rl = MockRL->new(
        supports_cb => 0,
        lines       => [''],
    );
    my $pty = MockPTY->new();
    my $out = '';
    open my $stdout, '>', \$out or die "open scalar fh: $!";

    pipe( my $rd, my $wr ) or die "pipe: $!";
    $rd->blocking(0);
    my $msg_old = pack( 'N', length('old> ') ) . 'old> ';
    my $msg_new = pack( 'N', length('new> ') ) . 'new> ';
    syswrite( $wr, $msg_old );
    syswrite( $wr, $msg_new );
    close $wr;

    my $io = RL::IO::Real->new(
        pty       => $pty,
        rl        => $rl,
        no_history => 1,
        stdout_fh => $stdout,
    );
    $io->{_prompt_pipe_rd} = $rd;

    my $ev = $io->next_event();
    is( $ev->{type}, 'line', "returns line event after prompt updates" );
    is( $ev->{line}, '', "Enter still becomes empty line" );
    is( $io->{rl}->{prompt}, 'new> ', "latest prompt chosen from pump stream" );

    close $rd;
};

subtest "default history directory is private" => sub {
    my $home = tempdir( CLEANUP => 1 );
    local $ENV{HOME} = $home;
    my $path = RL::CLI::_default_history_file( ['synergy'] );
    my $dir  = "$home/.rl";

    is( $path, "$dir/synergy.history", "default history path is under ~/.rl" );
    ok( -d $dir, "history directory created" );
    is( _mode($dir), 0700, "history directory mode is 0700" );
};

subtest "add_history creates private history file" => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $path = "$dir/test.history";
    my $rl   = MockRL->new();
    my $pty  = MockPTY->new();

    my $io = RL::IO::Real->new(
        pty          => $pty,
        rl           => $rl,
        history_file => $path,
    );

    $io->add_history("secret-ish command");

    ok( -f $path, "history file created" );
    is( _mode($path), 0600, "history file mode is 0600" );
};

done_testing();
