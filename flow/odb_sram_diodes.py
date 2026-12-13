# Copied from kdp1965/ihp-um-janestreet-prism (Apache-2.0), adapted for explicit scalar diode names.
# One antenna diode on every signal input pin of every hard macro whose master
# name starts with --macro-prefix (the IHP SRAMs).  Their LEF carries no
# antenna data, so OpenROAD's rule-based check cannot see the nets that drive
# them; the heuristic inserter used to cover them by accident.  Placement is
# the LibreLane inserter's macro rule (the nearest row point to the pin) and
# is legalised by the composite step's detailed placement.
import re

import click
import odb

from reader import click_odb   # LibreLane's odbpy directory is on the path for OdbpyStep scripts
from diodes import DiodeInserter


class MacroPinDiodes(DiodeInserter):
    def __init__(self, reader, macro_prefix, **kwargs):
        super().__init__(reader, **kwargs)
        self.macro_prefix = macro_prefix

    def execute(self):
        self.count = 0
        for inst in list(self.block.getInsts()):
            master = inst.getMaster()
            if not master.isBlock() or not master.getName().startswith(self.macro_prefix):
                continue
            bank = re.search(r"g_bank\[([0-9]+)\]", inst.getConstName().replace("\\", ""))
            if not bank:
                raise RuntimeError(f"Cannot identify the SRAM bank for {inst.getConstName()}")
            bank = bank[1]
            n = 0
            for it in inst.getITerms():
                if not it.isInputSignal():
                    continue
                net = it.getNet()
                if net is None or net.isSpecial():
                    continue
                # Use legal scalar names. An unescaped trailing [bit] in an
                # OpenDB instance name loses its SPEF match on read-back.
                pin = it.getMTerm().getConstName()
                original = f"ANTENNA_{inst.getConstName()}_{pin}"
                key = re.sub(r"\[(\d+)\]$", r"_\1", pin)
                alias = f"ANTENNA_sram_{bank}_{key}"
                if self.block.findInst(original) or self.block.findInst(alias):
                    raise RuntimeError(f"Duplicate SRAM protection at {original}")
                self.insert_diode(net, it, None)
                diode = self.block.findInst(original)
                if not diode or not diode.rename(alias):
                    raise RuntimeError(f"Cannot name the protection at {original}")
                if diode.findITerm(self.diode_pin).getNet() != net:
                    raise RuntimeError(f"Disconnected protection at {alias}")

                n += 1
            self.count += n
            print(f"[INFO] {inst.getName()}: diodes on {n} input pins")


@click.command()
@click.option("-c", "--diode-cell", required=True, help="diode cell name")
@click.option("-p", "--diode-pin", required=True, help="diode cell pin")
@click.option("--macro-prefix", default="RM_IHPSG13", help="master name prefix of the macros to protect")
@click_odb
def sram_diodes(reader, diode_cell, diode_pin, macro_prefix):
    di = MacroPinDiodes(reader, macro_prefix, diode_cell=diode_cell, diode_pin=diode_pin,
                        side_strategy="source", threshold_microns=0, port_protect_polarities=[], verbose=False)
    di.execute()
    print(f"[INFO] inserted {di.count} diodes on {macro_prefix}* input pins")


if __name__ == "__main__":
    sram_diodes()
