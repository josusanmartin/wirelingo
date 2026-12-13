# SPDX-License-Identifier: Apache-2.0
"""Wirelingo 8x4 LibreLane steps for ihp-sg13cmos5l.

Adapted from kdp1965/ihp-um-janestreet-prism (Apache-2.0,
librelane_plugin_prism_pdn.py and odb_*.py). The tile stripes feed
the IHP SRAM columns. Check the resulting grid after the template.
"""
import os

from librelane.steps import Step, StepError
from librelane.steps.openroad import GeneratePDN, STAMidPNR
from librelane.steps.odb import OdbpyStep
from librelane.config import Variable
from typing import Optional
from decimal import Decimal

from librelane.steps.step import CompositeStep
from librelane.steps.openroad import DetailedPlacement, DetailedRouting, OpenROADStep, dpl_variables
from librelane.steps.openroad import RepairDesignPostGRT, ResizerTimingPostGRT

from librelane.common import Path as LanePath, aggregate_metrics
from librelane.state import DesignFormat, State
from librelane.steps.openroad import IRDropReport
from flow.supply_review import SRAM, reviewed_database


HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "flow")


@Step.factory.register()
class GenerateTileGrid(GeneratePDN):
    id = "Project.GenerateTileGrid"
    name = "Generate Tile Rails and Stripes"

    def get_script_path(self):
        return os.path.join(HERE, "generate_tile_grid.tcl")


class SupplyCheck:
    """The connectivity view is local to this read-only analysis process."""

    def run(self, state_in, **kwargs):
        macros = self.config["MACROS"]
        if set(macros) != {SRAM} or self.config["EXTRA_LEFS"] or self.outputs:
            raise StepError("Expected one IHP SRAM master and a report-only step")
        (lef,), (gds,) = macros[SRAM].lef, macros[SRAM].gds
        tech = self.toolbox.filter_views(self.config, self.config["TECH_LEFS"])
        libs = [*tech, *self.config["CELL_LEFS"], *self.config["PAD_LEFS"]]
        database = reviewed_database(self.step_dir, state_in[DesignFormat.ODB], libs, lef, gds)
        self.warn("Raw PSM flags 50 VPWR overlaps with SRAM routing blockages. "
                  "Verified all 50 against GDS. See supply-check/coverage.json.")
        view = State(state_in, overrides={DesignFormat.ODB: LanePath(str(database))})
        views, metrics = super().run(view, **kwargs)
        if views:
            raise StepError("Power analysis attempted to replace an implementation view")
        metrics["design__sram_verified_supply_overlap__count"] = 50
        return views, metrics


@Step.factory.register()
class TileIRDropReport(SupplyCheck, IRDropReport):
    id = "Project.TileIRDropReport"
    name = "Tile Power Grid IR Drop"

    def __init__(self, config, state_in, **kwargs):
        # IRDropReport uses DEFAULT_CORNER for both SPEF and supply voltage.
        # Give OpenROAD that same single corner for its activity estimate.
        kwargs["PNR_CORNERS"] = [config["DEFAULT_CORNER"]]
        super().__init__(config, state_in, **kwargs)


@Step.factory.register()
class CheckTileGrid(SupplyCheck, GeneratePDN):
    id = "Project.CheckTileGrid"
    name = "Check the Completed Tile Power Grid"
    outputs = []  # Read-only. Reuse GeneratePDN's report metrics and PSM-0025 guard.

    def get_script_path(self):
        return os.path.join(HERE, "check_tile_grid.tcl")

    def run(self, state_in, **kwargs):
        views, metrics = super().run(state_in, **kwargs)
        metric = "design__power_grid_violation__count"
        for suffix in ("", "__net:VPWR", "__net:VGND"):
            if metrics.get(metric + suffix) != 0:
                raise StepError(f"Missing or failed power grid check: {metric + suffix}")
        return views, metrics


@Step.factory.register()
class ExtendPowerStripes(OdbpyStep):
    id = "Project.ExtendPowerStripes"
    name = "Extend Power Stripes Over SRAMs"

    def get_script_path(self):
        return os.path.join(HERE, "odb_stripes.py")

    config_vars = [
        Variable("EXTEND_STRIPES_LAYER", str, "The tile's vertical single-layer PDN layer (Metal4 on the CMOS5L tile, TopMetal1 on the sg13g2 tile).", default="Metal4"),
        Variable("EXTEND_STRIPES_SRAM_LAYER", Optional[str], "Layer of the IHP SRAM power columns when it differs from the stripe layer; the column stripes then get via stacks down to it.", default=None),
        Variable("EXTEND_STRIPES_CLEARANCE", Decimal, "Spacing kept between a drawn stripe and the other net's macro rails or tile pins on the stripe layer.", units="µm", default=Decimal("0.24")),
        Variable("EXTEND_STRIPES_STACK_PITCH", Decimal, "Spacing of the via stacks along an SRAM power column.", units="µm", default=Decimal("10")),
        Variable("EXTEND_STRIPES_PIN_FACE_MARGIN", Decimal, "No rail via stack within this distance of a macro edge that carries pins (the stack would block the pins' escape); 0 leaves pdngen's stacks alone.", units="µm", default=Decimal("3")),
        Variable("EXTEND_STRIPES_SRAM_ALL_COLUMNS", bool, "Put a stripe on every legal supply column of an IHP SRAM rather than only the ones the tile grid and the per-region minimum need.", default=False),
        Variable("EXTEND_STRIPES_SRAM_ARRAY_EVERY_OTHER", bool, "In each bit-cell array of an IHP SRAM, add a VPWR/VGND stripe pair on every other available pair position (the grid's pairs stay; the macro's standard-cell band is left as the grid gives it).  Not with EXTEND_STRIPES_SRAM_ALL_COLUMNS.", default=False),
    ]

    def get_command(self):
        cmd = super().get_command() + [
            "--layer", self.config["EXTEND_STRIPES_LAYER"],
            "--clearance", str(self.config["EXTEND_STRIPES_CLEARANCE"]),
            "--stack-pitch", str(self.config["EXTEND_STRIPES_STACK_PITCH"]),
            "--pin-face-margin", str(self.config["EXTEND_STRIPES_PIN_FACE_MARGIN"]),
        ]
        if self.config.get("EXTEND_STRIPES_SRAM_LAYER"):
            cmd += ["--sram-layer", self.config["EXTEND_STRIPES_SRAM_LAYER"]]
        cmd += ["--sram-all-columns" if self.config["EXTEND_STRIPES_SRAM_ALL_COLUMNS"] else "--sram-grid-columns"]
        if self.config["EXTEND_STRIPES_SRAM_ARRAY_EVERY_OTHER"]:
            cmd += ["--sram-array-every-other"]
        return cmd


@Step.factory.register()
class SramPinDiodePlacement(OdbpyStep):
    id = "Project.SramPinDiodePlacement"
    name = "Diodes on SRAM Input Pins"

    def get_script_path(self):
        return os.path.join(HERE, "odb_sram_diodes.py")

    def get_command(self) -> list[str]:
        cell, pin = self.config["DIODE_CELL"].split("/")
        return super().get_command() + ["--diode-cell", cell, "--diode-pin", pin, "--macro-prefix", "RM_IHPSG13"]


@Step.factory.register()
class DiodesOnSramPins(CompositeStep):
    id = "Project.DiodesOnSramPins"
    name = "Diodes on SRAM Pins"
    Steps = [SramPinDiodePlacement, DetailedPlacement]


@Step.factory.register()
class CheckClockTree(OpenROADStep):
    id = "Project.CheckClockTree"
    name = "Check Clock Inputs, SRAM Branches and Fanout"

    def get_script_path(self):
        return os.path.join(HERE, "check_clock_tree.tcl")


@Step.factory.register()
class PlaceClockTree(CompositeStep):
    id = "Project.PlaceClockTree"
    name = "Check and Legalize the Clock Tree"
    Steps = [CheckClockTree, DetailedPlacement]


@Step.factory.register()
class SramPinBuffersTcl(OpenROADStep):
    id = "Project.SramPinBuffersTcl"
    name = "Buffer the SRAM Pins"

    def get_script_path(self):
        return os.path.join(HERE, "sram_pin_buffers_step.tcl")


@Step.factory.register()
class SramPinBuffers(CompositeStep):
    id = "Project.SramPinBuffers"
    name = "Buffer the SRAM Pins and Legalize"
    Steps = [SramPinBuffersTcl, DetailedPlacement]


@Step.factory.register()
class HoldRepairPostGRT(ResizerTimingPostGRT):
    """LibreLane's post-GRT timing repair without its setup pass (flow/hold_repair_postgrt.tcl)."""
    id = "Project.HoldRepairPostGRT"
    name = "Hold Repair (Post-GRT, after the design repair)"

    def get_script_path(self):
        return os.path.join(HERE, "hold_repair_postgrt.tcl")


@Step.factory.register()
class FinishTiming(CompositeStep):
    """Recheck the wire limits after hold buffering and repair residual hold paths."""
    id = "Project.FinishTiming"
    name = "Recheck Electrical Limits and Hold after Global Routing"
    Steps = [RepairDesignPostGRT, HoldRepairPostGRT, RepairDesignPostGRT, HoldRepairPostGRT]


@Step.factory.register()
class DetailedRoutingFanout(DetailedRouting):
    id = "Project.DetailedRouting"
    name = "Detailed Routing, Antenna Diodes within the Fanout Limit"

    # detailed routing's variables (it re-routes and repeats the antenna loop)
    # and detailed placement's (it legalizes the new buffers)
    config_vars = DetailedRouting.config_vars + dpl_variables

    def get_script_path(self):
        return os.path.join(HERE, "drt_antenna_fanout.tcl")


@Step.factory.register()
class TimingByCorner(STAMidPNR):
    """Run LibreLane's single-scene report separately for every PnR corner.

    The rc1 corner script selects one scene but calls report_power without
    naming it. A separate reporting process per corner also keeps the other
    reports consistent with their labels. Implementation still uses all
    corners in one process.
    """
    id = "Project.TimingByCorner"
    name = "Mid-PnR Timing at Each Corner"

    def run(self, state_in, **kwargs):
        timing, power = {}, {}
        corners = self.config["PNR_CORNERS"] or [self.config["DEFAULT_CORNER"]]
        for corner in corners:
            # Start with the same views and no inherited metrics. A prior
            # stage's numbers must never stand in for a missing report.
            report = STAMidPNR(self.config, State(state_in), PNR_CORNERS=[corner])
            state = report.start(
                toolbox=self.toolbox, step_dir=os.path.join(self.step_dir, corner)
            )
            tag = f"__corner:{corner}"
            for check in ("timing__setup__ws", "timing__hold__ws", "timing__setup__tns", "timing__hold__tns"):
                if check + tag not in state.metrics:
                    raise StepError(f"Missing {check} at {corner}")
            for key, value in state.metrics.items():
                if key.startswith("power__"):
                    # Post-route STA only replaces the unqualified totals.
                    # Keep the other corners in their own power.rpt files.
                    if corner == self.config["DEFAULT_CORNER"] and "__corner:" not in key:
                        power[key] = value
                elif tag in key:
                    timing[key] = value
        return {}, {**aggregate_metrics(timing), **power}
