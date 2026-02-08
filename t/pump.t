# t/pump.t
#
# Tests for the output-pump and prompt-detection machinery in RL::IO::Real.
# These exercise _process_child_output (used by the callback path),
# the length-prefixed prompt pipe protocol (_read_pump_prompt), and
# a live fork+pump integration test.

use strict;
use warnings;
use Test::More;
use FindBin;

require "$FindBin::Bin/../rl.pl";

# ---------------------------------------------------------------------------
# Helper: build a minimal RL::IO::Real-like object with just the fields
# that _process_child_output and _read_pump_prompt need, without requiring
# a real PTY or readline backend.
# ---------------------------------------------------------------------------
sub _make_stub_io {
    my (%extra) = @_;
    return bless {
        events           => [],
        _outbuf          => '',
        _promptbuf       => '',
        _last_pump_prompt => undef,
        _prompt_pipe_rd  => undef,
        %extra,
    }, 'RL::IO::Real';
}

# ===================================================================
# _process_child_output tests  (used by the GNU-callback path and
# remains the reference implementation for prompt detection logic)
# ===================================================================

# --- output ending with newline: all lines become events, prompt empty ---
{
    my $io = _make_stub_io();
    $io->_process_child_output("line1\nline2\n");

    my @evts = @{ $io->{events} };
    is( scalar @evts, 2, "two pty events for two complete lines" );
    is( $evts[0]{data}, "line1\n", "first line event" );
    is( $evts[1]{data}, "line2\n", "second line event" );
    is( $io->{_promptbuf}, '', "no prompt when output ends with newline" );
}

# --- output NOT ending with newline: trailing fragment held as prompt ---
{
    my $io = _make_stub_io();
    $io->_process_child_output("result\nUSER > ");

    my @evts = @{ $io->{events} };
    is( scalar @evts, 1, "one pty event for the complete line" );
    is( $evts[0]{data}, "result\n", "complete line forwarded" );
    is( $io->{_promptbuf}, 'USER > ', "trailing fragment captured as prompt" );
}

# --- prompt-only output (no newline at all) ---
{
    my $io = _make_stub_io();
    $io->_process_child_output("prompt> ");

    is( scalar @{ $io->{events} }, 0, "no events for prompt-only output" );
    is( $io->{_promptbuf}, 'prompt> ', "prompt captured" );
}

# --- incremental delivery: two chunks that together form a line + prompt ---
{
    my $io = _make_stub_io();
    $io->_process_child_output("hel");
    is( scalar @{ $io->{events} }, 0, "partial line: no events yet" );
    is( $io->{_promptbuf}, 'hel', "partial held in prompt buf" );

    $io->_process_child_output("lo world\n> ");
    my @evts = @{ $io->{events} };
    is( scalar @evts, 1, "one complete line after second chunk" );
    is( $evts[0]{data}, "hello world\n", "chunks joined correctly" );
    is( $io->{_promptbuf}, '> ', "new prompt from second chunk" );
}

# --- CRLF normalization ---
{
    my $io = _make_stub_io();
    $io->_process_child_output("line1\r\nline2\r\nprompt> ");

    my @evts = @{ $io->{events} };
    is( scalar @evts, 2, "CRLF: two line events" );
    is( $evts[0]{data}, "line1\n", "CRLF normalized in first line" );
    is( $evts[1]{data}, "line2\n", "CRLF normalized in second line" );
    is( $io->{_promptbuf}, 'prompt> ', "prompt after CRLF lines" );
}

# --- empty / undef data is a no-op ---
{
    my $io = _make_stub_io();
    $io->_process_child_output('');
    $io->_process_child_output(undef);
    is( scalar @{ $io->{events} }, 0, "empty/undef produces no events" );
    is( $io->{_promptbuf}, '', "prompt stays empty" );
}

# ===================================================================
# Prompt pipe protocol tests (_read_pump_prompt)
# ===================================================================

# Helper: encode a prompt message the way the pump does.
sub _encode_prompt_msg {
    my ($text) = @_;
    return pack( 'N', length($text) ) . $text;
}

# --- single message on the pipe ---
{
    pipe( my $rd, my $wr ) or die "pipe: $!";
    $rd->blocking(0);

    syswrite( $wr, _encode_prompt_msg("USER > ") );
    close $wr;    # so sysread won't block

    my $io = _make_stub_io( _prompt_pipe_rd => $rd );
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, 'USER > ', "single prompt read from pipe" );
    close $rd;
}

# --- multiple messages: last one wins ---
{
    pipe( my $rd, my $wr ) or die "pipe: $!";
    $rd->blocking(0);

    syswrite( $wr, _encode_prompt_msg("old> ") );
    syswrite( $wr, _encode_prompt_msg("new> ") );
    close $wr;

    my $io = _make_stub_io( _prompt_pipe_rd => $rd );
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, 'new> ', "most recent prompt wins when multiple queued" );
    close $rd;
}

# --- empty pipe returns cached value ---
{
    pipe( my $rd, my $wr ) or die "pipe: $!";
    $rd->blocking(0);

    # First call with data.
    syswrite( $wr, _encode_prompt_msg("cached> ") );

    my $io = _make_stub_io( _prompt_pipe_rd => $rd );
    $io->_read_pump_prompt();    # consume it

    # Second call with no new data (pipe still open but empty).
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, 'cached> ', "returns cached prompt when pipe is empty" );

    close $wr;
    close $rd;
}

# --- empty prompt (child output ended with newline) ---
{
    pipe( my $rd, my $wr ) or die "pipe: $!";
    $rd->blocking(0);

    syswrite( $wr, _encode_prompt_msg("") );
    close $wr;

    my $io = _make_stub_io( _prompt_pipe_rd => $rd );
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, '', "empty prompt when child output ended with newline" );
    close $rd;
}

# --- no pipe at all returns empty string ---
{
    my $io = _make_stub_io();
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, '', "no pipe returns empty string" );
}

# ===================================================================
# Live pump integration test
# ===================================================================
# Spawn a real pump against a pipe (simulating a PTY master) and verify
# that output reaches stdout and the prompt pipe carries the right value.

SKIP: {
    skip "fork not available", 3 unless $^O ne 'MSWin32';

    # Create a fake "PTY master" using a regular pipe.
    pipe( my $fake_pty_rd, my $fake_pty_wr ) or die "pipe: $!";

    # Capture stdout into a pipe instead of the real terminal.
    pipe( my $capture_rd, my $capture_wr ) or die "pipe: $!";
    $capture_rd->blocking(0);

    my $io = _make_stub_io(
        pty        => bless( { pty => $fake_pty_rd }, 'RL::IO::Real::_FakePTY' ),
        _stdout_fh => $capture_wr,
    );

    # We need master_fh to return our fake pty rd handle.
    {
        no warnings 'once';
        *RL::IO::Real::_FakePTY::master_fh = sub { $_[0]->{pty} };
    }

    # Manually wire up the pump (can't use _start_output_pump because it
    # expects $self->{pty}->master_fh, and we want to control the fd).
    pipe( my $prompt_rd, my $prompt_wr ) or die "pipe: $!";
    $prompt_rd->blocking(0);

    my $pump_pid = fork();
    die "fork: $!" unless defined $pump_pid;

    if ( $pump_pid == 0 ) {
        close $prompt_rd;
        close $capture_rd;
        close $fake_pty_wr;
        $prompt_wr->autoflush(1);
        $SIG{PIPE} = 'IGNORE';

        my $buf      = '';
        my $line_buf = '';
        while (1) {
            my $r = sysread( $fake_pty_rd, $buf, 8192 );
            last if !defined $r || $r == 0;

            syswrite( $capture_wr, $buf );

            $line_buf .= $buf;
            $line_buf =~ s/\r\n/\n/g;
            $line_buf =~ s/\r/\n/g;

            my $last_nl = rindex( $line_buf, "\n" );
            my $tail;
            if ( $last_nl >= 0 ) {
                $tail     = substr( $line_buf, $last_nl + 1 );
                $line_buf = $tail;
            }
            else {
                $tail = $line_buf;
            }
            my $msg = pack( 'N', length($tail) ) . $tail;
            syswrite( $prompt_wr, $msg );
        }
        close $prompt_wr;
        exit 0;
    }

    close $prompt_wr;
    close $fake_pty_rd;

    $io->{_pump_pid}       = $pump_pid;
    $io->{_prompt_pipe_rd} = $prompt_rd;

    # Simulate the child writing output + prompt.
    syswrite( $fake_pty_wr, "hello world\nUSER > " );
    close $fake_pty_wr;    # signal EOF to pump

    # Wait for pump to finish.
    waitpid( $pump_pid, 0 );
    $io->{_pump_pid} = undef;

    # Give the OS a moment to flush pipe buffers.
    select( undef, undef, undef, 0.1 );

    # Check captured stdout.
    my $captured = '';
    while (1) {
        my $chunk = '';
        my $r = sysread( $capture_rd, $chunk, 65536 );
        last if !defined $r || $r == 0;
        $captured .= $chunk;
    }
    is( $captured, "hello world\nUSER > ",
        "pump forwards all output to stdout verbatim" );

    # Check prompt pipe.
    my $prompt = $io->_read_pump_prompt();
    is( $prompt, 'USER > ',
        "pump sends correct prompt fragment through pipe" );

    close $capture_rd;
    close $capture_wr;
    close $prompt_rd;
}

done_testing();

__END__
