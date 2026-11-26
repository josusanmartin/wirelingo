"""Shared by the blind test round 2 model tests: the 48 MHz time base and a
hook that runs the far end on every clock the model steps."""

F_CLK = 48e6
CLK_NS = 1e9 / F_CLK


def couple(mh, before):
    """Call before() ahead of every clock the model steps, host bus cycles
    included (a FIFO read takes clocks too, and the far end must not miss
    them). before() may set mh.ui, mh.uio and mh.ext_oe for that clock."""
    step = mh.chip.step

    def stepped(ui_in=0, uio_in=0, **kw):
        before()
        return step(mh.ui, mh.bus_uio(), **kw)

    mh.chip.step = stepped


def now_ns(mh):
    return mh.chip.cycle * CLK_NS
