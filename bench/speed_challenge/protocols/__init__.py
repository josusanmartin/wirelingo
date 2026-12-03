"""Registry of all Wirelingo Speed Challenge protocol challengers."""
from collections import OrderedDict

from . import tier1_rmii, tier2_200m, tier3_400m, tier4_600m, tier5_1g

REGISTRY: dict[str, dict] = OrderedDict()

for mod in (tier1_rmii, tier2_200m, tier3_400m, tier4_600m, tier5_1g):
    for spec in mod.CHALLENGERS:
        assert spec["id"] not in REGISTRY, f"duplicate challenger id: {spec['id']}"
        REGISTRY[spec["id"]] = spec
