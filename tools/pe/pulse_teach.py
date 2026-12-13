"""Compile one two-wire pulse exchange from Wirelingo logic-analyzer FIFO words."""

import argparse
from dataclasses import dataclass
from heapq import merge
from pathlib import Path

from . import asm, la


@dataclass(frozen=True)
class Exchange:
    request: tuple[int, ...]
    turnaround: int
    reply: tuple[int, ...]

    @classmethod
    def from_capture(cls, words):
        capture = la.decode_records(words, 3)
        if not capture.exact or capture.pulses:
            raise ValueError("capture contains a gap or unresolved pulse")
        if not capture.edges or capture.edges[0][1] or capture.edges[-1][1]:
            raise ValueError("both channels must start and finish low")
        request = la.channel_edges(capture, 0)[1:]
        reply = la.channel_edges(capture, 1)[1:]
        if not request or not reply or request[-1][0] >= reply[0][0]:
            raise ValueError("expected one complete request followed by a separate reply")
        # Each FIFO record, including an idle heartbeat, restarts the WAIT loop.
        # At rearm an earlier edge can already be pending. At timeout a change
        # sampled by MOV one tick later has the same counter as a last-tick edge.
        changes = ((t, True) for t, _ in capture.edges[1:])
        idles = ((t, False) for t in capture.idles)
        wait_start = la.START
        for tick, changed in merge(changes, idles):
            if changed and tick - wait_start in (0, 0xFFFF):
                raise ValueError("ambiguous edge at capture WAIT rearm or timeout")
            wait_start = tick + la.LOOP

        def widths(edges):
            return tuple(b[0] - a[0] for a, b in zip(edges, edges[1:]))

        return cls(widths(request), reply[0][0] - request[-1][0], widths(reply))

    def quiet_ticks(self, tolerance):
        # In-frame low intervals cannot rearm a rejected partial request.
        return max((16, *(width + tolerance for width in self.request[1::2]))) + 4

    def request_gap_ticks(self, tolerance=2):
        """Conservative low time from the last request fall to a fresh request."""
        quiet = self.quiet_ticks(tolerance)
        # A truncated request can still be waiting for a rise; a complete
        # request can still have its entire turnaround and reply ahead. Both
        # paths then need the idle qualifier. Allow 24 clocks for sampling,
        # interval checks, timeout branches and entry into the next WAIT.
        return max(quiet, self.turnaround + sum(self.reply)) + quiet + 24

    def assembly(self, tolerance=2, request_pin=16, reply_pin=8):
        if not len(self.request) % 2 or not len(self.reply) % 2:
            raise ValueError("each channel needs complete high pulses and a final falling edge")
        if tolerance < 0 or any(width - tolerance < 16 or width + tolerance > 65520
                                for width in self.request):
            raise ValueError("request windows must fit within 16..65520 ticks")
        if not 16 <= self.turnaround <= 65535:
            raise ValueError("turnaround must fit within 16..65535 ticks")
        if any(not 7 <= width <= 65535 for width in self.reply):
            raise ValueError("reply intervals must fit within 7..65535 ticks")
        if not (isinstance(request_pin, int) and not isinstance(request_pin, bool) and (0 <= request_pin <= 7 or 16 <= request_pin <= 20)):
            raise ValueError(f"request_pin must be a pad input (0..7 or 16..20), got {request_pin!r}")
        if not (isinstance(reply_pin, int) and not isinstance(reply_pin, bool) and 0 <= reply_pin <= 14):
            raise ValueError(f"reply_pin must be a pad output (0..14), got {reply_pin!r}")
        if request_pin == reply_pin:
            raise ValueError(f"request_pin and reply_pin must differ (both {request_pin})")

        lines = [".program taught_pulse", f".define REQUEST {request_pin}", f".define REPLY {reply_pin}",
                 "    pin REPLY, lo", "idle:", "    wait 0 pin REQUEST",
                 f"    ldi r3, {self.quiet_ticks(tolerance) - 1}",
                 "    wait 1 pin REQUEST timeout r3", "    jmp !t, idle",
                 "    wait 1 pin REQUEST", "    mov r0, ticks"]
        previous, current = "r0", "r1"
        for index, width in enumerate(self.request):
            upper = width + tolerance
            lines.extend([f"    ldi r3, {upper}",
                          f"    wait {index % 2} pin REQUEST timeout r3",
                          f"    mov {current}, ticks", "    jmp t, idle",
                          f"    mov r2, {current}", f"    sub r2, {previous}",
                          f"    cmp r2, {width - tolerance}", "    jmp c, idle",
                          f"    cmp r2, {upper + 1}", "    jmp !c, idle"])
            previous, current = current, previous

        # The final falling edge completes WAIT on tick T. Its comparisons finish
        # at T+8. The guard WAIT starts at T+10, times out after r3+1 attempts,
        # and the first output PIN executes at T+12+r3.
        lines.extend([f"    ldi r3, {self.turnaround - 12}",
                      "    wait 1 pin REQUEST timeout r3", "    jmp !t, idle"])
        for index, width in enumerate(self.reply):
            pin = "    pin REPLY, " + ("lo" if index % 2 else "hi")
            if width <= 256:
                lines.append(f"{pin} [{width - 1}]")
            else:
                lines.extend([pin, f"    ldi r3, {width - 3}", f"hold_{index}:",
                              f"    jmp r3--, hold_{index}"])
        lines.extend(["    pin REPLY, lo", "    jmp idle"])
        source = "\n".join(lines) + "\n"
        if len(asm.assemble(source).words) > 256:
            raise ValueError("taught exchange does not fit a 256-word bank")
        return source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path, help="one hexadecimal FIFO word per line")
    parser.add_argument("--tolerance", type=int, default=2, help="allowed request error in core ticks per interval")
    parser.add_argument("--request-pin", type=int, default=16, help="input pad number for REQUEST (default 16 = ui0)")
    parser.add_argument("--reply-pin", type=int, default=8, help="output pad number for REPLY (default 8 = uo0)")
    args = parser.parse_args()
    try:
        words = (int(word, 16) for word in args.capture.read_text().split())
        print(Exchange.from_capture(words).assembly(args.tolerance, request_pin=args.request_pin,
                                                    reply_pin=args.reply_pin), end="")
    except (ValueError, OSError) as error:
        parser.exit(1, f"could not teach exchange: {error}\n")


if __name__ == "__main__":
    main()
