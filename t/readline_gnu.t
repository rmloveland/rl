use strict;
use warnings;
use Test::More;
use FindBin;

require "$FindBin::Bin/../rl.pl";

{
    package MockGnuTerm;
    use strict;
    use warnings;

    sub new {
        return bless {
            install_calls       => 0,
            remove_calls        => 0,
            rl_set_prompt_calls => 0,
            on_new_line_calls   => 0,
            redisplay_calls     => 0,
            current_prompt      => undef,
            cb                  => undef,
        }, shift;
    }

    sub callback_handler_install {
        my ( $self, $prompt, $cb ) = @_;
        $self->{install_calls}++;
        $self->{current_prompt} = $prompt;
        $self->{cb}             = $cb;
        return 1;
    }

    sub callback_handler_remove {
        my ($self) = @_;
        $self->{remove_calls}++;
        $self->{cb} = undef;
        return 1;
    }

    sub rl_set_prompt {
        my ( $self, $prompt ) = @_;
        $self->{rl_set_prompt_calls}++;
        $self->{current_prompt} = $prompt;
        return 1;
    }

    sub rl_on_new_line {
        my ($self) = @_;
        $self->{on_new_line_calls}++;
        return 1;
    }

    sub rl_redisplay {
        my ($self) = @_;
        $self->{redisplay_calls}++;
        return 1;
    }
}

{
    package MockGnuTermDropsEnterOnReinstall;
    use strict;
    use warnings;

    sub new {
        return bless {
            install_calls => 0,
            cb            => undef,
            queued_keys   => [],
            dropped_once  => 0,
        }, shift;
    }

    sub queue_keys {
        my ( $self, @keys ) = @_;
        push @{ $self->{queued_keys} }, @keys;
        return 1;
    }

    sub callback_handler_install {
        my ( $self, $prompt, $cb ) = @_;
        $self->{install_calls}++;
        $self->{cb} = $cb;
        return 1;
    }

    sub callback_read_char {
        my ($self) = @_;
        return 1 if !@{ $self->{queued_keys} };

        # Simulate the observed failure mode: once callbacks are repeatedly
        # reinstalled during prompt churn, a pending Enter can get dropped.
        if ( $self->{install_calls} > 1 && !$self->{dropped_once} ) {
            shift @{ $self->{queued_keys} };
            $self->{dropped_once} = 1;
            return 1;
        }

        my $line = shift @{ $self->{queued_keys} };
        $self->{cb}->($line) if $self->{cb};
        return 1;
    }

    sub rl_set_prompt { 1 }
    sub rl_on_new_line { 1 }
    sub rl_redisplay { 1 }
}

subtest "GNU callback prompt updates do not reinstall handler" => sub {
    my $term = MockGnuTerm->new();
    my $rl = bless {
        term      => $term,
        prompt    => 'old> ',
        completed => [],
    }, 'RL::Readline::Gnu';

    $rl->install_callback();
    $rl->install_callback();
    is( $term->{install_calls}, 1, "callback handler installed once" );
    ok( $rl->{_callback_installed}, "callback marked as installed" );

    $rl->set_prompt('new> ');
    is( $term->{install_calls}, 1, "set_prompt does not reinstall callback" );
    is( $term->{rl_set_prompt_calls}, 1, "set_prompt updates active prompt" );
    is( $term->{current_prompt}, 'new> ', "new prompt propagated to term" );
    is( $term->{on_new_line_calls}, 1, "set_prompt requests redisplay" );
    is( $term->{redisplay_calls}, 1, "set_prompt redraws prompt" );

    $term->{cb}->('');
    is_deeply( [ $rl->take_completed_lines() ], [''],
        "empty line completion still reaches queue" );

    $rl->uninstall_callback();
    ok( !$rl->{_callback_installed}, "callback marked as uninstalled" );
    is( $term->{remove_calls}, 1, "callback handler removed once" );
};

subtest "Regression: Enter survives prompt churn in callback mode" => sub {
    my $term = MockGnuTermDropsEnterOnReinstall->new();
    my $rl = bless {
        term      => $term,
        prompt    => 'old> ',
        completed => [],
    }, 'RL::Readline::Gnu';

    $rl->install_callback();
    $term->queue_keys('');

    # Repeated prompt updates are common while child output is flowing.
    $rl->set_prompt('mid> ');
    $rl->set_prompt('new> ');

    # One Enter should yield one completed empty line.
    $rl->read_char_callback();
    is_deeply(
        [ $rl->take_completed_lines() ],
        [''],
        "Enter yields an empty line after prompt updates"
    );
    is( $term->{install_calls}, 1, "prompt churn did not reinstall callback" );
};

done_testing();
