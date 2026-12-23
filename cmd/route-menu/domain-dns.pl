#!/usr/bin/perl
# SPDX-License-Identifier: BSD-3-Clause
# Loopback-only, non-recursive DNS for the configured zones. The network watcher feeds
# an IPv4 address or "-" if lookup failed; EOF restarts the whole launch job.
use strict;
use warnings;
use IO::Select;
use IO::Socket::INET;
use Socket qw(AF_INET inet_pton);

my ($zones, $port) = @ARGV;
my @zones = split / /, $zones;
my %bind = (LocalAddr => '127.0.0.1', LocalPort => $port);
my $udp = IO::Socket::INET->new(%bind, Proto => 'udp') or die "UDP bind: $!";
my $tcp = IO::Socket::INET->new(%bind, Proto => 'tcp', Listen => 16, ReuseAddr => 1)
    or die "TCP bind: $!";
my $address;

sub reply {
    my ($packet) = @_;
    return if length($packet) < 17;
    my ($id, $flags, $questions) = unpack('nnn', $packet);
    return if ($flags & 0xf800) || $questions != 1;

    # The first question has no prior names to reference. Reject compression
    # pointers, oversized labels, embedded dots and truncated questions.
    my $pos = 12;
    my @labels;
    while (1) {
        return if $pos >= length($packet) || $pos >= 12 + 255;
        my $size = ord(substr($packet, $pos++, 1));
        last unless $size;
        return if $size > 63 || $pos + $size > length($packet);
        my $label = substr($packet, $pos, $size);
        return if index($label, '.') >= 0;
        push @labels, lc($label);
        $pos += $size;
    }
    return if $pos + 4 > length($packet);
    my ($type, $class) = unpack('nn', substr($packet, $pos, 4));
    my $question = substr($packet, 12, $pos + 4 - 12);
    my $name = join('.', @labels);
    my $inside = $class == 1 && grep { $name eq $_ || $name =~ /\.\Q$_\E\z/ } @zones;
    my $status = 0x8000 | ($flags & 0x0100) | (!$inside ? 5 : defined($address) ? 0x0400 : 2);
    # Return NOERROR with no data for AAAA, HTTPS, etc. Never forward queries.
    my $answer = $inside && defined($address) && ($type == 1 || $type == 255)
        ? pack('nnnNn', 0xc00c, 1, 1, 5, 4) . $address : '';
    return pack('nnnnnn', $id, $status, 1, length($answer) ? 1 : 0, 0, 0)
        . $question . $answer;
}

my $read = IO::Select->new(\*STDIN);
my (%pending, %deadline);
my $updates = '';
$SIG{PIPE} = 'IGNORE';
while (1) {
    for my $socket ($read->can_read(keys(%pending) ? 1 : undef)) {
        if (fileno($socket) == fileno(STDIN)) {
            sysread(STDIN, my $data, 1024) or exit 1;
            $updates .= $data;
            while ($updates =~ s/^([^\n]*)\n//) {
                if ($1 eq '-') {
                    undef $address;
                } else {
                    $address = inet_pton(AF_INET, $1) or die "Invalid watcher address";
                }
            }
            $read->add($udp, $tcp);
        } elsif ($socket == $udp) {
            my $peer = recv($udp, my $packet, 4096, 0);
            next unless defined $peer;
            my $result = reply($packet);
            send($udp, $result, 0, $peer) if defined $result;
        } elsif ($socket == $tcp) {
            my $client = $tcp->accept() or next;
            next if keys(%pending) >= 16;
            $read->add($client);
            $pending{$client} = '';
            $deadline{$client} = time + 3;
        } else {
            # DNS over TCP prefixes each message with a two-byte length.
            if (sysread($socket, my $chunk, 4098)) {
                $pending{$socket} .= $chunk;
                my $buffer = $pending{$socket};
                next if length($buffer) < 2;
                my $length = unpack('n', $buffer);
                if ($length <= 4096) {
                    next if length($buffer) < 2 + $length;
                    my $result = reply(substr($buffer, 2, $length));
                    syswrite($socket, pack('n', length($result)) . $result) if defined $result;
                }
            }
            $deadline{$socket} = 0;
        }
    }
    for my $socket ($read->handles) {
        next unless exists $deadline{$socket} && $deadline{$socket} <= time;
        $read->remove($socket);
        delete $pending{$socket};
        delete $deadline{$socket};
        close $socket;
    }
}
