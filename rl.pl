#!/usr/bin/env perl

# rl - a basic rlwrap-like PTY+readline wrapper in Perl
#
# Single-file distribution containing all packages.
#
# Usage:
#   rl [--backend auto|gnu|perl5] [--history-file PATH] [--no-history] -- command [args...]
#
# Notes:
# - Uses a PTY so the wrapped program thinks it's on a real terminal.
# - Prefers Term::ReadLine::Gnu (best UX). Falls back to Term::ReadLine::Perl5.
# - If we have a callback-capable backend (Gnu), we interleave child output and user editing
#   in one process (better UX).
# - Otherwise, we fork an output pump process which forwards child output to STDOUT while
#   the parent does blocking readline; output may occasionally garble the edit line.

use strict;
use warnings;
use feature        qw(say);
use Getopt::Long   qw(GetOptionsFromArray);
use File::Basename qw(basename);
use File::Spec;
use POSIX      qw(setsid WNOHANG);
use IO::Handle ();

# =========================
# RL::Core (testable core)
# =========================
package RL::Core;
use strict;
use warnings;

# Protocol for $io object:
#   my $ev = $io->next_event();  # hashref or undef
# events:
#   { type => 'line', line => $str }         # line from user (no trailing "\n")
#   { type => 'pty',  data => $bytes }       # bytes from child
#   { type => 'child_exit', status => $st }  # wait status
#
# and IO methods:
#   $io->send_to_child($bytes)
#   $io->write_output($bytes)
#   $io->add_history($line)

sub run {
    my ( $class, $io ) = @_;
    my $running = 1;
    my $status;

    while ($running) {
        my $ev = $io->next_event();
        next
          if !
          defined $ev
          ; # allow IO to be "polling"; tests can still terminate via child_exit

        my $t = $ev->{type} // '';
        if ( $t eq 'pty' ) {
            my $d = $ev->{data};
            $io->write_output($d) if defined $d && length($d);
        }
        elsif ( $t eq 'line' ) {
            my $line = $ev->{line};

            # Ctrl-D / EOF is represented by undef line in some drivers.
            if ( !defined $line ) {
                # Send the EOF character (typically Ctrl-D / 0x04) to the PTY.
                # In canonical mode, this will trigger an EOF on the child's STDIN.
                $io->send_to_child("\x04");
                next;
            }
            $io->add_history($line);
            $io->send_to_child( $line . "\n" );
        }
        elsif ( $t eq 'child_exit' ) {
            $status = $ev->{status};
            $running = 0;
        }
        else {
            # unknown event - ignore
        }
    }

    return $status // 0;
}

1;

# =========================
# RL::PTY (real PTY runner)
# =========================
package RL::PTY;
use strict;
use warnings;
use IO::Pty;
use IO::Select;
use POSIX qw(setsid dup2 WNOHANG);
use Fcntl qw(F_SETFD FD_CLOEXEC);

sub new {
    my ($class) = @_;
    my $pty     = IO::Pty->new();
    my $slave   = $pty->slave();
    $pty->autoflush(1);
    $slave->autoflush(1);

    return bless {
        pty   => $pty,
        slave => $slave,
        pid   => undef,
    }, $class;
}

sub spawn {
    my ( $self, $cmd_aryref ) = @_;
    die "spawn expects arrayref"
      if ref($cmd_aryref) ne 'ARRAY' || !@$cmd_aryref;

    my ( $cmd, @args ) = @$cmd_aryref;

    my $pid = fork();
    die "fork failed: $!" unless defined $pid;

    if ( $pid == 0 ) {

  # Child process: make PTY slave the controlling terminal and hook stdio to it.
  # Important: do this after fork.
  # best-effort; ok if it fails on some platforms
        eval { setsid(); 1 };

        # make_slave_controlling_terminal must be called in child
        $self->{pty}->make_slave_controlling_terminal();

        my $slave = $self->{slave};

        # Duplicate slave fd to STDIN/STDOUT/STDERR
        dup2( fileno($slave), 0 ) or die "dup2 stdin: $!";
        dup2( fileno($slave), 1 ) or die "dup2 stdout: $!";
        dup2( fileno($slave), 2 ) or die "dup2 stderr: $!";

     # Disable echo on the PTY slave so the user's line doesn't get echoed back
     # by the PTY line discipline (readline already echoes locally).
     # Use IO::Stty to avoid pulling in POSIX::Termios and its dependency chain.
        eval {
            require IO::Stty;
            IO::Stty::stty( \*STDIN, '-echo' );
            1;
        } or do {

            # best-effort; ignore if unavailable/fails
        };

        # Close fds we no longer need
        $self->{pty}->close();
        $slave->close();

        exec {$cmd} $cmd, @args;
        die "exec failed for $cmd: $!";
    }

    # Parent
    $self->{pid} = $pid;

# Parent should close its copy of the slave (IO::Pty docs recommend close_slave in parent).
# But we keep a slave handle for winsize cloning; close_slave closes the internal ref in $pty,
# not necessarily the $slave handle. We'll avoid using $pty->close_slave and instead keep $slave
# open solely for clone_winsize_from.
# Close-on-exec safety:
    eval { $self->{slave}->fcntl( F_SETFD, FD_CLOEXEC ) };

    return $pid;
}

sub pid { $_[0]->{pid} }

sub master_fh { $_[0]->{pty} }

sub slave_fh { $_[0]->{slave} }

sub write_master {
    my ( $self, $bytes ) = @_;
    return 0 if !defined $bytes;
    my $fh  = $self->{pty};
    my $len = length($bytes);
    my $off = 0;
    while ( $off < $len ) {
        my $w = syswrite( $fh, $bytes, $len - $off, $off );
        return 0 if !defined $w;
        $off += $w;
    }
    return 1;
}

sub read_master {
    my ( $self, $max ) = @_;
    $max ||= 8192;
    my $buf = '';
    my $r   = sysread( $self->{pty}, $buf, $max );
    return ( undef, "sysread failed: $!" ) if !defined $r;
    return ( '',    'eof' )                if $r == 0;
    return ( $buf,  undef );
}

sub try_wait {
    my ($self) = @_;
    return undef if !defined $self->{pid};
    my $p = waitpid( $self->{pid}, WNOHANG );
    return undef if $p == 0;
    return $?;    # wait status
}

sub clone_winsize_from_stdin {
    my ($self) = @_;

    # Best-effort; if this fails, it's not fatal.
    eval {
        $self->{slave}->clone_winsize_from( \*STDIN );
        1;
    } or do {

        # ignore
    };
}

1;

# =========================
# RL::Readline backends
# =========================
package RL::Readline::Base;
use strict;
use warnings;

sub supports_callback { 0 }

sub set_prompt {
    my ( $self, $prompt ) = @_;
    $self->{prompt} = $prompt;
}

sub new { die "abstract" }

sub prompt { $_[0]->{prompt} }

sub read_line_blocking { die "abstract" }

sub install_callback { die "no callback" }

sub read_char_callback { die "no callback" }

sub take_completed_lines {
    my ($self) = @_;
    my @out = @{ $self->{completed} || [] };
    $self->{completed} = [];
    return @out;
}

sub add_history_line {
    my ( $self, $line ) = @_;
    return if !defined $line || $line !~ /\S/;
    my $term = $self->{term};
    if ( $term && $term->can('addhistory') ) {    # some backends
        eval { $term->addhistory($line) };
    }
    elsif ( $term && $term->can('add_history') ) {    # Term::ReadLine::Perl5
        eval { $term->add_history($line) };
    }
    else {
        eval { $term->AddHistory($line) } if $term && $term->can('AddHistory');
    }
}

sub load_history_file {
    my ( $self, $path ) = @_;
    return 1 if !$path || !-e $path;
    my $term = $self->{term};
    my $feat = eval { $term->Features } || {};
    if (   $term
        && $term->can('ReadHistory')
        && ( $feat->{readHistory} || $feat->{ReadHistory} ) )
    {
        eval { $term->ReadHistory($path); 1 } or return 0;
        return 1;
    }

    # Fallback: simple line-by-line read into history
    open my $fh, '<', $path or return 0;
    while ( my $l = <$fh> ) {
        chomp $l;
        $self->add_history_line($l);
    }
    close $fh;
    return 1;
}

sub save_history_file {
    my ( $self, $path ) = @_;
    return 1 if !$path;
    my $term = $self->{term};
    my $feat = eval { $term->Features } || {};
    if (   $term
        && $term->can('WriteHistory')
        && ( $feat->{writeHistory} || $feat->{WriteHistory} ) )
    {
        eval { $term->WriteHistory($path); 1 } or return 0;
        eval { chmod 0600, $path };
        return 1;
    }

    # Fallback: append-only; best-effort (caller may also do append-per-line)
    return 1;
}

sub enable_filename_completion_best_effort {
    my ($self) = @_;

    # Backends differ; try common hooks. If unsupported, silently do nothing.
    my $term = $self->{term} or return;

    my $attribs = eval { $term->Attribs } || {};
    return if ref($attribs) ne 'HASH';

  # Many GNU-readline compatible interfaces accept attempted_completion_function
  # returning an arrayref of matches.
    $attribs->{attempted_completion_function} = sub {
        my ( $text, $line, $start, $end ) = @_;
        $text //= '';
        my $prefix = $text;

        # Expand ~
        if ( $prefix =~ /^~([^\/]*)/ ) {
            my $u = $1;
            if ( $u eq '' ) {
                my $home = $ENV{HOME} || '';
                $prefix =~ s/^~/$home/ if $home ne '';
            }

            # ~user expansion omitted for simplicity
        }

        # If no directory part, glob in cwd; otherwise glob with that prefix
        my @m = glob( $prefix . '*' );

        # Return only basenames if user didn't type a slash
        if ( $text !~ m{/} ) {
            @m = map { ( my $b = $_ ) =~ s{.*/}{}r } @m;
        }

        # De-dup
        my %seen;
        @m = grep { !$seen{$_}++ } @m;

        return \@m;
    };
}

1;

package RL::Readline::Gnu;
use strict;
use warnings;

sub supports_callback { 1 }

sub new {
    my ( $class, %opt ) = @_;

    require Term::ReadLine;
    require Term::ReadLine::Gnu;

    my $term = Term::ReadLine->new('rl');
    my $self = bless {
        term      => $term,
        prompt    => ( $opt{prompt} // '' ),
        completed => [],
    }, $class;

    $self->enable_filename_completion_best_effort();

    return $self;
}

sub read_line_blocking {
    my ($self) = @_;
    return $self->{term}->readline( $self->{prompt} );
}

sub install_callback {
    my ($self) = @_;
    return if $self->{_callback_installed};
    my $term = $self->{term};

    $term->callback_handler_install(
        $self->{prompt} // '',
        sub {
            my ($line) = @_;

            # readline returns undef on EOF
            push @{ $self->{completed} }, $line;
        }
    );
    $self->{_callback_installed} = 1;
}

sub set_prompt {
    my ( $self, $prompt ) = @_;
    $self->{prompt} = $prompt;
    my $term = $self->{term};

    # In callback mode, update the active prompt without reinstalling the
    # callback handler. Reinstalling repeatedly can lose line-completion events.
    if ( $self->{_callback_installed} && $term->can('rl_set_prompt') ) {
        eval { $term->rl_set_prompt( $self->{prompt} // '' ); 1 };
    }

    # Force readline to redisplay the prompt immediately
    eval {
        $term->rl_on_new_line();
        $term->rl_redisplay();
    };
}

sub read_char_callback {
    my ($self) = @_;
    $self->{term}->callback_read_char();
}

sub uninstall_callback {
    my ($self) = @_;
    eval { $self->{term}->callback_handler_remove() };
    $self->{_callback_installed} = 0;
}

sub take_completed_lines { RL::Readline::Base::take_completed_lines(@_) }
sub add_history_line  { RL::Readline::Base::add_history_line(@_) }
sub load_history_file { RL::Readline::Base::load_history_file(@_) }
sub save_history_file { RL::Readline::Base::save_history_file(@_) }

sub enable_filename_completion_best_effort {
    RL::Readline::Base::enable_filename_completion_best_effort(@_);
}

1;

package RL::Readline::Perl5;
use strict;
use warnings;

sub new {
    my ( $class, %opt ) = @_;

    require Term::ReadLine::Perl5;
    my $term = Term::ReadLine::Perl5->new('rl');

    my $self = bless {
        term      => $term,
        prompt    => ( $opt{prompt} // '' ),
        completed => [],
    }, $class;

    $self->enable_filename_completion_best_effort();

    return $self;
}

sub read_line_blocking {
    my ($self) = @_;

# Term::ReadLine::Perl5 can emit extremely noisy internal warnings under `use warnings`,
# e.g. "Negative repeat count does nothing ..." for ordinary typing. Filter just that.
    local $SIG{__WARN__} = sub {
        my ($msg) = @_;
        return if defined($msg) && $msg =~ /Negative repeat count does nothing/;
        warn $msg;
    };
    return $self->{term}->readline( $self->{prompt} );
}

sub add_history_line  { RL::Readline::Base::add_history_line(@_) }
sub load_history_file { RL::Readline::Base::load_history_file(@_) }
sub save_history_file { RL::Readline::Base::save_history_file(@_) }

sub enable_filename_completion_best_effort {
    RL::Readline::Base::enable_filename_completion_best_effort(@_);
}

1;

package RL::Readline;
use strict;
use warnings;

sub new_auto {
    my ( $class, %opt ) = @_;
    my $which = $opt{backend} // 'auto';

    if ( $which eq 'gnu' || $which eq 'auto' ) {
        my $ok = eval { require Term::ReadLine::Gnu; 1 };
        return RL::Readline::Gnu->new(%opt)             if $ok;
        die "backend gnu requested but unavailable: $@" if $which eq 'gnu';
    }

    if ( $which eq 'perl5' || $which eq 'auto' ) {

# Term::ReadLine::Perl5 shells out to $ENV{SHELL} during init; ensure it exists.  [oai_citation:1‡cpancover.com](https://cpancover.com/latest/Term-ReadLine-Perl5-1.45/lib-Term-ReadLine-Perl5-pm.html)
        $ENV{SHELL} ||= '/bin/sh';
        my $ok = eval { require Term::ReadLine::Perl5; 1 };
        return RL::Readline::Perl5->new(%opt)             if $ok;
        die "backend perl5 requested but unavailable: $@" if $which eq 'perl5';
    }

    die
"No usable readline backend found. Try installing Term::ReadLine::Gnu or Term::ReadLine::Perl5";
}

1;

# =========================
# RL::IO::Real (core driver)
# =========================
package RL::IO::Real;
use strict;
use warnings;
use IO::Select;

sub new {
    my ( $class, %opt ) = @_;
    my $pty    = $opt{pty} or die "pty required";
    my $rl     = $opt{rl}  or die "readline required";
    my $hist   = $opt{history_file};      # may be undef
    my $nohist = $opt{no_history} // 0;

    my $self = bless {
        pty           => $pty,
        rl            => $rl,
        history_file  => $hist,
        no_history    => $nohist,
        events        => [],
        _stdout_fh    => $opt{stdout_fh} || \*STDOUT,
        _sel          => undef,
        _outbuf       => '',
        _promptbuf    => '',
        _use_callback =>
          ( $rl->can('supports_callback') && $rl->supports_callback ) ? 1 : 0,
    }, $class;

    # Load history
    if ( !$self->{no_history} && $self->{history_file} ) {
        $rl->load_history_file( $self->{history_file} );
    }

    return $self;
}

sub start {
    my ($self) = @_;
    $self->{_sel} = IO::Select->new();
    $self->{_sel}->add( $self->{pty}->master_fh );

    # Always watch STDIN so we can discard keystrokes while the child is busy
    # (prevents queued Enters from later becoming empty commands).
    $self->{_sel}->add( \*STDIN );
    if ( $self->{_use_callback} ) {
        $self->{rl}->install_callback();
    }
    else {
        # Blocking-readline mode: fork an output pump so child output flows
        # to the terminal even while we're stuck inside readline().
        $self->_start_output_pump();
    }
}

sub finish {
    my ($self) = @_;

    # Save history
    if ( !$self->{no_history} && $self->{history_file} ) {
        $self->{rl}->save_history_file( $self->{history_file} );
    }

    if ( $self->{_use_callback} && $self->{rl}->can('uninstall_callback') ) {
        $self->{rl}->uninstall_callback();
    }

    $self->_stop_output_pump();
}

sub _start_output_pump {
    my ($self) = @_;
    my $pty_master = $self->{pty}->master_fh;
    my $stdout_fh  = $self->{_stdout_fh};

    # Pipe for the pump to send prompt fragments back to the parent.
    # The pump writes the trailing (no-newline) fragment after each read,
    # length-prefixed so the parent can do non-blocking reads.
    pipe( my $prompt_rd, my $prompt_wr )
      or die "pipe failed: $!";
    $prompt_rd->blocking(0);

    my $pid = fork();
    die "fork (output pump) failed: $!" unless defined $pid;

    if ( $pid == 0 ) {
        # --- Output pump child process ---
        close $prompt_rd;
        $prompt_wr->autoflush(1);
        $SIG{HUP}  = sub { exit 0 };
        $SIG{TERM} = sub { exit 0 };
        $SIG{PIPE} = 'IGNORE';

        my $buf       = '';
        my $line_buf  = '';    # accumulates output for prompt detection
        while (1) {
            my $r = sysread( $pty_master, $buf, 8192 );
            last if !defined $r || $r == 0;

            # Forward to terminal immediately.
            my $off = 0;
            while ( $off < $r ) {
                my $w = syswrite( $stdout_fh, $buf, $r - $off, $off );
                last if !defined $w;
                $off += $w;
            }

            # Track the prompt: the trailing fragment after the last newline.
            $line_buf .= $buf;
            $line_buf =~ s/\r\n/\n/g;

            my $last_nl = rindex( $line_buf, "\n" );
            my $tail;
            if ( $last_nl >= 0 ) {
                $tail     = substr( $line_buf, $last_nl + 1 );
                $line_buf = $tail;    # keep only the tail
            }
            else {
                $tail = $line_buf;
            }

            # Send length-prefixed prompt to parent (best-effort, non-fatal).
            my $msg = pack( 'N', length($tail) ) . $tail;
            syswrite( $prompt_wr, $msg );
        }
        close $prompt_wr;
        exit 0;
    }

    # Parent
    close $prompt_wr;
    $self->{_pump_pid}       = $pid;
    $self->{_prompt_pipe_rd} = $prompt_rd;
}

# Read the latest prompt fragment from the pump pipe (non-blocking).
# The pump may have sent several updates; we want the most recent one.
sub _read_pump_prompt {
    my ($self) = @_;
    my $rd = $self->{_prompt_pipe_rd} or return '';

    my $raw = '';
    # Drain everything available on the pipe.
    while (1) {
        my $chunk = '';
        my $r = sysread( $rd, $chunk, 65536 );
        last if !defined $r || $r == 0;
        $raw .= $chunk;
    }
    return $self->{_last_pump_prompt} // '' if $raw eq '';

    # Parse length-prefixed messages; keep only the last one.
    my $prompt = '';
    my $pos    = 0;
    while ( $pos + 4 <= length($raw) ) {
        my $len = unpack( 'N', substr( $raw, $pos, 4 ) );
        $pos += 4;
        last if $pos + $len > length($raw);    # truncated message
        $prompt = substr( $raw, $pos, $len );
        $pos += $len;
    }
    $self->{_last_pump_prompt} = $prompt;
    return $prompt;
}

sub _stop_output_pump {
    my ($self) = @_;

    if ( my $rd = delete $self->{_prompt_pipe_rd} ) {
        close $rd;
    }

    my $pid = $self->{_pump_pid} or return;
    kill 'TERM', $pid;
    waitpid( $pid, 0 );
    $self->{_pump_pid} = undef;
}

sub _process_child_output {
    my ( $self, $data ) = @_;
    return if !defined $data || $data eq '';

    # Normalize CRLF to LF for prompt parsing.
    $data =~ s/\r\n/\n/g;

    $self->{_outbuf} .= $data;

    # Split into lines; keep trailing fragment (no newline) as prompt buffer.
    my @parts = split( /\n/, $self->{_outbuf}, -1 );
    my $tail  = pop @parts;    # may be '' if buffer ended with \n

    for my $line (@parts) {
        push @{ $self->{events} }, { type => 'pty', data => $line . "\n" };
    }

 # The tail is whatever the child printed without a terminating newline.
 # Treat it as the prompt and do NOT print it directly; readline will render it.
    my $new_prompt = $tail // '';
    if ( $new_prompt ne $self->{_promptbuf} ) {
        $self->{_promptbuf} = $new_prompt;
        if ( $self->{_use_callback} ) {
            $self->{rl}->set_prompt($new_prompt);
        }
    }

    # Reset outbuf to just the tail (not yet printed).
    $self->{_outbuf} = $self->{_promptbuf};
}

sub next_event {
    my ($self) = @_;

    # Drain queued events first
    if ( @{ $self->{events} } ) {
        return shift @{ $self->{events} };
    }

    # Check child exit
    my $st = $self->{pty}->try_wait();
    if ( defined $st ) {
        return { type => 'child_exit', status => $st };
    }

    if ( $self->{_use_callback} ) {
        # ----- Interleaved mode (GNU callback) -----
        # Read PTY output and stdin keypresses in one select loop.

        # First, drain any already-available PTY output.
        {
            my $pty_fh = $self->{pty}->master_fh;
            my @pty_ready = $self->{_sel}->can_read(0);
            for my $fh (@pty_ready) {
                next if $fh != $pty_fh;
                my ( $data, $err ) = $self->{pty}->read_master(8192);
                if ( defined $err && $err eq 'eof' ) {
                    return undef;
                }
                $self->_process_child_output($data)
                  if defined $data && length($data);
            }
            return shift @{ $self->{events} } if @{ $self->{events} };
        }

        # Wait briefly for either PTY output or stdin.
        my @ready = $self->{_sel}->can_read(0.1);
        for my $fh (@ready) {
            if ( $fh == $self->{pty}->master_fh ) {
                my ( $data, $err ) = $self->{pty}->read_master(8192);
                if ( defined $err && $err eq 'eof' ) { next; }
                $self->_process_child_output($data);
            }
            else {
                $self->{rl}->read_char_callback();
                for my $line ( $self->{rl}->take_completed_lines() ) {
                    push @{ $self->{events} },
                      { type => 'line', line => $line };
                }
            }
        }
        return shift @{ $self->{events} } if @{ $self->{events} };
        return undef;
    }

    # ----- Blocking readline mode (Perl5) with output pump -----
    # The forked pump process is continuously reading PTY master and writing
    # to STDOUT, so child output flows to the terminal in real time.
    # Before entering readline, grab the latest prompt fragment from the pump
    # so readline knows where the cursor is and won't overwrite the prompt.

    # Give the pump a moment to forward any pending output and send us the
    # prompt, so we don't enter readline before the prompt is on screen.
    select( undef, undef, undef, 0.05 );

    my $prompt = $self->_read_pump_prompt();

    # The pump already printed the prompt to the terminal.  Move the cursor
    # back to column 0 so that readline's own prompt-print overwrites the
    # same text rather than duplicating it.
    syswrite( $self->{_stdout_fh}, "\r" ) if length($prompt);

    $self->{rl}->{prompt} = $prompt;
    my $line = $self->{rl}->read_line_blocking();

    # After readline returns, check if child exited while we were blocked.
    my $st2 = $self->{pty}->try_wait();
    if ( defined $st2 && !defined $line ) {
        return { type => 'child_exit', status => $st2 };
    }

    return { type => 'line', line => $line };
}

sub send_to_child {
    my ( $self, $bytes ) = @_;
    return $self->{pty}->write_master($bytes);
}

sub write_output {
    my ( $self, $bytes ) = @_;
    my $fh = $self->{_stdout_fh};
    syswrite( $fh, $bytes ) if defined $bytes && length($bytes);
    return 1;
}

sub add_history {
    my ( $self, $line ) = @_;
    return if $self->{no_history};
    $self->{rl}->add_history_line($line);

 # In crashy scenarios, append-per-line is safer than write-on-exit for backends
 # that don't implement WriteHistory.
    my $path = $self->{history_file};
    return if !$path;
    return if !defined $line || $line !~ /\S/;

    # Best-effort append, ignore errors.
    if ( open my $fh, '>>', $path ) {
        chmod 0600, $path;
        print {$fh} $line, "\n";
        close $fh;
    }

    return 1;
}

1;

# =========================
# RL::CLI + main
# =========================
package RL::CLI;
use strict;
use warnings;
use File::Spec;
use File::Basename qw(basename);
use Getopt::Long   qw(GetOptionsFromArray);

sub _default_history_file {
    my ($cmd_aryref) = @_;
    my $cmd0         = $cmd_aryref->[0] // 'cmd';
    my $base         = basename($cmd0);
    $base =~ s/[^A-Za-z0-9._-]+/_/g;

    my $home = $ENV{HOME} || '.';
    my $dir  = File::Spec->catdir( $home, '.rl' );
    if ( !-d $dir ) {
        mkdir $dir, 0700;    # best-effort
    }
    chmod 0700, $dir if -d $dir;
    return File::Spec->catfile( $dir, "$base.history" );
}

sub _run_with_sigint_forwarding {
    my ( $class, $child_pid, $code, $send_signal ) = @_;
    die "callback required" if ref($code) ne 'CODE';
    $send_signal ||= sub {
        my ( $signal, $pid ) = @_;
        return kill $signal, $pid;
    };

    local $SIG{INT} = sub {
        $send_signal->( 'INT', $child_pid ) if $child_pid;
    };

    return $code->();
}

sub main {
    my ( $class, @argv ) = @_;

    my $backend = 'auto';
    my $history_file;
    my $no_history = 0;

    my $sep = -1;
    for ( my $i = 0 ; $i < @argv ; $i++ ) {
        if ( $argv[$i] eq '--' ) { $sep = $i; last; }
    }

    my @cmd;
    if ( $sep >= 0 ) {
        my @opt_argv = @argv[ 0 .. $sep - 1 ];
        @cmd = @argv[ $sep + 1 .. $#argv ];
        my $ok = GetOptionsFromArray(
            \@opt_argv,
            'backend=s'      => \$backend,
            'history-file=s' => \$history_file,
            'no-history!'    => \$no_history,
        );
        die "bad options\n" if !$ok;
    }
    else {
        # No '--' => treat everything as the command; no rl-options parsed.
        @cmd = @argv;
    }

    die
"usage:\n  rl command [args...]\n  rl [--backend auto|gnu|perl5] [--history-file PATH] [--no-history] -- command [args...]\n"
      if !@cmd;

    $history_file ||= _default_history_file( \@cmd );

    # PTY setup
    my $pty = RL::PTY->new();
    $pty->spawn( \@cmd );
    $pty->clone_winsize_from_stdin();

    local $SIG{WINCH} = sub { $pty->clone_winsize_from_stdin() };

    # Readline backend
    my $rl = RL::Readline->new_auto( backend => $backend, prompt => '' );

    # Driver for Core
    my $io = RL::IO::Real->new(
        pty          => $pty,
        rl           => $rl,
        history_file => $history_file,
        no_history   => $no_history,
        stdout_fh    => \*STDOUT,
    );
    $io->start();

    # Run the core loop. Forward Ctrl-C (SIGINT) from the wrapper to the
    # child process explicitly while the loop is active.
    # Rationale:
    # - With a PTY, the kernel normally delivers SIGINT to the foreground
    #   process group for us, but various readline backends / signal handlers
    #   can interfere.
    # - Instead of ignoring SIGINT entirely in the parent, we translate it
    #   into an explicit kill to the child PID. This avoids "eating" Ctrl-C
    #   while still keeping the wrapper itself from being terminated by it.
    my $st = RL::CLI->_run_with_sigint_forwarding(
        $pty->pid,
        sub {
            return RL::Core->run($io);
        }
    );

    $io->finish();

    # Propagate child's exit status as best we can
    $st = $pty->try_wait() if !defined $st;
    if ( defined $st ) {
        if ( $st & 127 ) {
            my $sig = ( $st & 127 );
            exit 128 + $sig;
        }
        exit( $st >> 8 );
    }
    exit 0;
}

1;

# Only run CLI when executed directly, not when required by tests.
unless (caller) {
    RL::CLI->main(@ARGV);
}

__END__

=pod

=encoding UTF-8

=head1 NAME

rl - basic rlwrap-like readline wrapper using a PTY

=head1 SYNOPSIS

  rl command [args...]

  rl [rl-options] -- command [args...]

Examples:

  rl synergy

  rl --backend perl5 -- synergy

  rl --backend gnu --history-file /tmp/synergy.hist -- synergy

=head1 DESCRIPTION

B<rl> is a small wrapper that runs an interactive program under a
pseudo-terminal (PTY) and provides readline-style input editing,
history, and filename completion.

The PTY is the key difference from a simple pipe wrapper: the wrapped
program believes it is connected to a real terminal, so it can print
prompts, behave interactively, and flush output as expected.

B<rl> is intended as a practical, lightweight replacement for C<rlwrap>
for common ASCII/line-oriented REPLs.

=head1 HOW IT WORKS

At a high level:

=over 4

=item *

B<rl> allocates a PTY and forks.

=item *

The child process attaches the PTY slave as its controlling terminal
and C<exec>s the target command.

=item *

The parent process reads output from the PTY master and writes it to
your terminal.

=item *

User input is read via a readline backend (GNU readline if available,
otherwise a pure-Perl implementation).

=item *

Any trailing output from the child that does not end with a newline is
treated as the program's prompt; B<rl> feeds that prompt to readline so
your input appears after it, rather than overwriting it.

=back

=head1 OPTIONS

Options are only parsed when you use C<-->.

  rl [options] -- command [args...]

=over 4

=item B<--backend> C<auto|gnu|perl5>

Select the readline backend.

=over 4

=item *

C<auto> (default): prefer GNU readline if available; otherwise fall
back to the pure-Perl backend.

=item *

C<gnu>: require C<Term::ReadLine::Gnu>.

=item *

C<perl5>: require C<Term::ReadLine::Perl5>.

=back

=item B<--history-file> I<PATH>

Path to a persistent history file. If not provided, B<rl> uses a default
under C<~/.rl/> named after the wrapped command. B<rl> creates the
default history directory with mode C<0700> and history files with mode
C<0600> on systems that support Unix file modes.

=item B<--no-history>

Disable persistent history (in-memory editing still works).

Use this for sessions where commands may contain passwords, API keys,
access tokens, or other secrets.

=back

=head1 FILES

=over 4

=item F<~/.rl/>

Default directory used for per-command history files. B<rl> attempts to
keep this directory private to the current user.

=back

=head1 HISTORY PRIVACY

B<rl> records non-empty input lines in a per-command history file by
default. This is convenient for ordinary REPL use, but it can preserve
sensitive text if you type passwords, API keys, access tokens, or other
secrets into the wrapped command.

Use C<--no-history> for sensitive sessions, or C<--history-file> to put
history somewhere command-specific. B<rl> attempts to create C<~/.rl/>
with mode C<0700> and history files with mode C<0600>, but filesystem
permissions are best-effort and do not replace avoiding history for
secret-bearing sessions.

=head1 EXIT STATUS

B<rl> attempts to return the wrapped program's exit status.

=head1 LIMITATIONS

=over 4

=item *

This is a "basic replacement" for C<rlwrap>, not a full clone. It does
not implement rlwrap's filtering, prompt regex features, or completion
word lists.

=item *

Some programs emit prompts and output in ways that are difficult to
distinguish purely by "no trailing newline". For typical line-oriented
REPLs this works well, but extremely chatty output may still redraw
awkwardly.

=item *

When using the pure-Perl readline backend, output interleaving is best-effort.

=back

=head1 REQUIREMENTS

=over 4

=item *

Perl 5

=item *

C<IO::Pty>

=item *

Either C<Term::ReadLine::Gnu> (recommended) or C<Term::ReadLine::Perl5>

=item *

C<IO::Stty> (used to disable PTY echo)

=back

=head1 AUTHOR

Rich (local tool) + ChatGPT assistance

=head1 LICENSE

Same terms as Perl itself.

=cut
