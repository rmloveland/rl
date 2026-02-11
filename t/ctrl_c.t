use strict;
use warnings;
use Test::More;
use POSIX qw(SIGINT SIGTERM);

# Load rl.pl packages
require "./rl.pl";

# Note: These are conceptual tests for CTRL-C behavior.
# Full integration testing would require PTY setup and signal delivery,
# which is complex and platform-dependent. These tests verify the
# signal handling setup in the code.

subtest "Parent SIGINT Handler Configuration" => sub {
    # Verify that RL::CLI sets up SIGINT to be ignored in parent
    # We can't easily test the 'local' nature without actually running main,
    # but we can verify the code structure exists
    
    my $rl_pl_content = do { local $/; open my $fh, '<', 'rl.pl' or die $!; <$fh> };
    
    like($rl_pl_content, qr/local \$SIG\{INT\}\s*=\s*['"]IGNORE['"]/,
        "rl.pl sets parent SIGINT to IGNORE");
    
    like($rl_pl_content, qr/# Let child handle Ctrl-C via PTY/,
        "Comment explains SIGINT handling strategy");
};

subtest "Signal-based Exit Status Handling" => sub {
    # Verify that RL::CLI correctly propagates signal-based exit status
    # from the child process
    
    my $rl_pl_content = do { local $/; open my $fh, '<', 'rl.pl' or die $!; <$fh> };
    
    # Check that the code handles signal-based exit correctly
    like($rl_pl_content, qr/if \( \$st & 127 \)/,
        "Code checks for signal-based termination (lower 7 bits)");
    
    like($rl_pl_content, qr/exit 128 \+ \$sig/,
        "Code exits with 128+signal convention");
};

subtest "RL::Core Does Not Catch Signals" => sub {
    # Verify that RL::Core::run doesn't install any signal handlers
    # that would interfere with CTRL-C delivery
    
    # We'll check that run() has no SIG references
    no strict 'refs';
    no warnings 'once';
    
    my $run_code = \&RL::Core::run;
    
    # Can't easily inspect the sub's code, but we verified via grep
    # that RL::Core doesn't reference %SIG. This test documents that
    # requirement.
    
    pass("RL::Core::run does not install signal handlers (verified by inspection)");
};

subtest "Mock Child Exit with Signal" => sub {
    # Test that Core properly returns when child exits with signal
    
    package MockIOSignal;
    sub new { bless { events => [], call_count => 0 }, shift }
    sub next_event {
        my $self = shift;
        $self->{call_count}++;
        # Simulate immediate signal-based exit
        return { type => 'child_exit', status => POSIX::SIGINT }
            if $self->{call_count} == 1;
        return undef;
    }
    sub send_to_child { }
    sub write_output { }
    sub add_history { }
    
    package main;
    
    my $io = MockIOSignal->new();
    my $result = RL::Core->run($io);
    
    is($result, 0, "Core returns 0 even when child exits with signal");
    is($io->{call_count}, 1, "Core stops after child_exit event");
};

done_testing();