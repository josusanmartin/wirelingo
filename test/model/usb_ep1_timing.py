"""Prove the EP1 firmware's response timing and SETUP continuations."""

from functools import cache
from typing import NamedTuple

from pe import isa, timing


SETUP_FLAG = 1 << 4
ALLOWED = {isa.OP_JMP, isa.OP_CALL, isa.OP_FLAG, isa.OP_MOV, isa.OP_WAIT,
           isa.OP_LDI, isa.OP_ALU, isa.OP_IN, isa.OP_OUT}
NONBLOCKING = ALLOWED - {isa.OP_WAIT, isa.OP_IN, isa.OP_OUT}


class FlowError(ValueError):
    pass


class State(NamedTuple):
    pc: int
    flags: int
    link: int | None


def is_ret(decoded):
    op, _, fields = decoded
    return (op == isa.OP_MOV and isa.bits(fields, 18, 15) == isa.PC
            and isa.bits(fields, 14, 13) == isa.M_NONE and isa.bits(fields, 12, 9) == isa.LR)


class SetupFlow:
    """An over-approximation with exact flags and one live SETUP continuation.

    Start from hardware reset, with the USB core as the sole flag writer.
    Take both outcomes of each conditional branch except a flag test.
    Include every path that can proceed when a wait or line operation completes.
    """

    def __init__(self, program):
        self.program = program
        self.decoded = [isa.fields(word) for word in program.words]
        self.idle = program.labels["idle"]
        self.echo = program.labels["echo"]
        self.handshake = program.labels["handshake"] + 4
        self.returns = {self.seq(pc) for pc, (op, _, _) in enumerate(self.decoded)
                        if pc not in program.data and op == isa.OP_CALL}
        self.ret_instructions = {pc for pc, decoded in enumerate(self.decoded)
                                 if pc not in program.data and is_ret(decoded)}
        if (program.origin != 0 or program.side_count or program.side_opt
                or program.config.get("clkdiv", (1, 0)) != (1, 0)):
            raise FlowError("requires the cached core-0 image at a one-clock divider, without side set")
        op, _, fields = self.decoded[self.handshake]
        if op != isa.OP_OUT or isa.bits(fields, 18, 15) != isa.LINE or isa.bits(fields, 4, 0) != 16:
            raise FlowError("expected the 16-bit handshake queue operation")
        op, _, fields = self.decoded[self.seq(self.handshake)]
        if (op != isa.OP_JMP or isa.bits(fields, 18, 15) != isa.C_NF
                or 1 << (isa.bits(fields, 14, 10) & 7) != SETUP_FLAG or fields & 0x3ff != self.echo):
            raise FlowError("expected the handshake to distinguish SETUP from an ordinary echo")

    def seq(self, pc):
        return self.program.wrap_bottom if pc == self.program.wrap_top else pc + 1

    def next_states(self, state):
        pc, flags, link = state
        if not 0 <= pc < len(self.decoded) or pc in self.program.data:
            raise FlowError(f"execution outside firmware instructions at word {pc}")
        op, _, fields = self.decoded[pc]
        seq = self.seq(pc)

        def at(target, next_flags=flags, next_link=link):
            # Idle starts another packet. A RET before a fresh CALL is
            # invalid even though the hardware's old LR bits still exist.
            return State(target, next_flags, None if target == self.idle else next_link)

        if op not in ALLOWED:
            raise FlowError(f"unsupported opcode at word {pc}")
        if op in (isa.OP_JMP, isa.OP_CALL):
            cond, test, target = isa.bits(fields, 18, 15), isa.bits(fields, 14, 10), fields & 0x3ff
            if cond in (isa.C_F, isa.C_NF):
                taken = bool(flags & (1 << (test & 7))) == (cond == isa.C_F)
                if not taken:
                    return (at(seq),)
                can_fall = False
            else:
                can_fall = cond != isa.C_ALWAYS or test == isa.XC_NT
            if op == isa.OP_CALL and link is not None:
                raise FlowError(f"nested CALL at word {pc} would overwrite link {link}")
            jump = at(target, next_link=seq if op == isa.OP_CALL else link)
            return (jump, at(seq)) if can_fall else (jump,)
        if op == isa.OP_FLAG:
            mask = 1 << (fields & 7)
            if fields & isa.FLAG_TOG:
                flags ^= mask
            elif fields & (1 << 18):
                flags &= ~mask
            else:
                flags |= mask
        if op == isa.OP_MOV:
            dst, form = isa.bits(fields, 18, 15), isa.bits(fields, 14, 13)
            if form != isa.M_TBL and dst == isa.PC:
                if pc not in self.ret_instructions or link is None:
                    raise FlowError(f"RET without a live SETUP link or computed jump at word {pc}")
                return (at(link, next_link=None),)
            if form != isa.M_TBL and dst in (isa.LR, isa.FLAGS):
                raise FlowError(f"unmodelled state write at word {pc}")
        if op == isa.OP_WAIT and isa.bits(fields, 18, 16) in (isa.W_FLAG0, isa.W_FLAG1) and fields & 0x80:
            raise FlowError(f"WAIT can clear a flag at word {pc}")
        if op == isa.OP_OUT and isa.bits(fields, 18, 15) == isa.PC:
            raise FlowError(f"computed jump at word {pc}")
        return (at(seq, flags),)

    def accepted_setups(self):
        pending = [State(0, 0, None)]
        seen = set()
        acknowledged = set()
        while pending:
            state = pending.pop()
            if state in seen:
                continue
            seen.add(state)
            successors = self.next_states(state)
            if state.pc == self.handshake and state.flags & SETUP_FLAG:
                if state.link is None:
                    raise FlowError("SETUP handshake without a live continuation")
                acknowledged.add(state)
            pending.extend(successors)
        if not acknowledged or {state.link for state in acknowledged} != self.returns:
            raise FlowError("the SETUP handshake must cover every CALL continuation")
        return acknowledged

    def bounds(self):
        """Clock bounds from completing the SETUP ACK queue write to entering echo."""
        active = set()

        @cache
        def remaining(state):
            if state.pc == self.echo:
                if state.link is not None or state.flags & SETUP_FLAG:
                    raise FlowError("SETUP reached echo before dispatch completed")
                return 0, 0
            if state in active:
                raise FlowError(f"loop before echo at word {state.pc}")
            successors = self.next_states(state)
            op, delay, fields = self.decoded[state.pc]
            if op not in NONBLOCKING or (op == isa.OP_MOV and isa.bits(fields, 14, 13) == isa.M_TBL):
                raise FlowError(f"possible stall before echo at word {state.pc}")
            active.add(state)
            limits = [remaining(target) for target in successors]
            active.remove(state)
            ticks = 1 + delay
            return ticks + min(lo for lo, _ in limits), ticks + max(hi for _, hi in limits)

        limits = {}
        queue_to_next = 1 + self.decoded[self.handshake][1]
        for state in self.accepted_setups():
            following, = self.next_states(state)
            lo, hi = remaining(following)
            previous = limits.get(state.link, (lo, hi))
            limits[state.link] = (min(previous[0], lo), max(previous[1], hi))
        return {link: (lo + queue_to_next, hi + queue_to_next)
                for link, (lo, hi) in sorted(limits.items())}


class EndpointTiming(timing.Checker):
    """Use the checked SETUP links when joining different packet paths."""

    def __init__(self, program, source, sidecar):
        self.flow = SetupFlow(program)
        self.setup_bounds = self.flow.bounds()
        # At full speed the 16 queued ACK bits take 64 clocks, before EOP.
        if max(hi for _, hi in self.setup_bounds.values()) > 64:
            raise FlowError("SETUP continuation can outlast the queued ACK")
        self.return_links = frozenset(("ret", link) for link in self.setup_bounds)
        ann = timing.parse_annotations(sidecar, ann=timing.parse_annotations(source))
        super().__init__(program, ann, source=source)

    def _check_calls(self):
        # SetupFlow checked each live continuation before the generic timing
        # pass. The generic call scan follows abandoned paths across idle.
        return []

    def step(self, pc, state):
        if pc in self.flow.ret_instructions and state.lr is None:
            # A joined abstract state can lose the link. Enumerate every
            # destination proved reachable in the autonomous firmware.
            state = state._replace(lr=self.return_links)
        return super().step(pc, state)


def measured_intervals(tracer, flow):
    """(return address, cycles) pairs, measured from the model's instructions."""
    flags_at = {cycle: flags for cycle, _, _, flags in tracer.cycles}
    instances = tracer.instances()
    handshake = link = None
    for index, (pc, _, enter, _, done, _) in enumerate(instances):
        if pc == flow.handshake and done is not None and flags_at[done] & SETUP_FLAG:
            assert handshake is None, "the preceding SETUP never reached echo"
            handshake = done
        elif handshake is not None and pc in flow.ret_instructions:
            assert link is None and done is not None
            link = instances[index + 1][0]
        elif handshake is not None and pc == flow.echo:
            assert link is not None
            yield link, enter - handshake
            handshake = link = None
    assert handshake is None, "the trace ended during SETUP dispatch"
