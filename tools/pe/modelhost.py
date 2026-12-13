"""Run firmware on the cycle-accurate model with pin-level peripherals.

The model is lockstep-verified against the RTL (test/test_lockstep.py), so this
is a fast way to develop and test firmware; test/test.py then confirms on RTL.

    mh = ModelHost()
    mh.apply(host.load_program(0, prog, ...)); mh.start(1)
    mh.run(1000, lambda cyc, outs: ...)      # callback sees outputs, returns inputs
"""
from . import sim
from .host import start_writes


class ModelHost:
    def __init__(self, bank_words=256, fifo_depth=8, ncores=sim.NCORES, nbanks=4):  # 8 = the IHP tapeout's FIFO depth
        self.chip = sim.Chip(bank_words=bank_words, fifo_depth=fifo_depth, ncores=ncores, nbanks=nbanks)
        self.ui = 0      # ui_in[4:0]
        self.uio = 0     # value external devices drive on uio (where they drive)
        self.ext_oe = 0  # uio bits driven externally
        self.pull_up = 0

    # -- host bus
    def write(self, addr, data):
        self.chip.step(self.ui, self.bus_uio(), we=True, addr=addr, wdata=data)

    def snap(self, addr):
        """Capture read data for addr, as the SPI port does at the start of a word."""
        v = self.chip.read(addr)
        self.chip.step(self.ui, self.bus_uio(), addr=addr, snap=True)
        return v

    def commit(self, addr):
        """End of a read word: its side effect (a FIFO pop, if the word was real)."""
        self.chip.step(self.ui, self.bus_uio(), addr=addr, commit=True)

    def cancel(self):
        """End of a read transaction: unsent snapshots are dropped."""
        self.chip.step(self.ui, self.bus_uio(), cancel=True)

    def read(self, addr, pop=False):
        """A one-word read transaction (pop: let it complete, popping a FIFO word)."""
        v = self.snap(addr)
        if pop:
            self.commit(addr)
        self.cancel()
        return v

    def apply(self, writes):
        for a, d in writes:
            self.write(a, d)

    def start(self, mask):
        # Back-to-back writes must keep the enable bits taking effect this edge.
        pending = self.chip.ctrl_pend
        enabled = self.chip.enable if pending is None else pending & 15
        self.apply(start_writes(mask, enabled_before=enabled))

    def push(self, core, word):
        self.write(sim.core_reg(core, sim.C_FIFO), word)

    def iter_rx(self, core):
        """Pop at most the readable words present at the start of this drain.

        Each read clocks the producer. A joined RXF is a TX stage, invisible
        to host reads, and a fast RX producer can refill a queue forever.
        """
        c = self.chip.cores[core]
        if c.fjoin:
            return
        for _ in range(len(c.rxf)):
            if not c.rxf:  # a pending CTRL clear may have emptied the queue
                break
            yield self.read(sim.core_reg(core, sim.C_FIFO), pop=True)

    def pop_all(self, core):
        return list(self.iter_rx(core))

    def tx_level(self, core):
        return len(self.chip.cores[core].txf)

    def now_us(self):
        """USB reference service clock (48 MHz). No wall-clock timing in tests."""
        return self.chip.cycle / 48

    # -- pins
    def bus_uio(self):
        """Resolved uio bus (wired-AND of chip and external drivers, pull-ups)."""
        _, out, oe = self.chip.outputs()
        v = 0
        for i in range(8):
            c, e = (oe >> i) & 1, (self.ext_oe >> i) & 1
            if c and e:
                b = (out >> i) & 1 & (self.uio >> i) & 1
            elif c:
                b = (out >> i) & 1
            elif e:
                b = (self.uio >> i) & 1
            else:
                b = (self.pull_up >> i) & 1
            v |= b << i
        return v

    def step(self, n=1):
        for _ in range(n):
            self.chip.step(self.ui, self.bus_uio())

    def run(self, n, fn=None):
        """Step n cycles; fn(cycle, chip) may update self.ui/uio/ext_oe before each step."""
        for i in range(n):
            if fn:
                if fn(i, self) is False:
                    return i
            self.chip.step(self.ui, self.bus_uio())
        return n
