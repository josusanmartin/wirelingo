#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"

if ! command -v lake >/dev/null 2>&1 && [ -x "$HOME/.elan/bin/lake" ]; then
  export PATH="$HOME/.elan/bin:$PATH"
fi

lake build
lake build Wirelingo.RtlGating Wirelingo.RxAutopush Wirelingo.Pareto

python3 audit_axioms.py --source Wirelingo/Wait.lean --audit Audit.lean
python3 audit_axioms.py --source Wirelingo/Event.lean --audit EventAudit.lean
python3 audit_axioms.py --source Wirelingo/Gating.lean --audit GatingAudit.lean
python3 audit_axioms.py --source Wirelingo/RtlGating.lean --audit RtlGatingAudit.lean
python3 audit_axioms.py --source Wirelingo/SideSet.lean --audit SideSetAudit.lean
python3 audit_axioms.py --source Wirelingo/PinOwnership.lean --audit PinOwnershipAudit.lean
python3 audit_axioms.py --source Wirelingo/RxAutopush.lean --audit RxAutopushAudit.lean
python3 audit_axioms.py --source Wirelingo/DeadlineCert.lean --audit DeadlineCertAudit.lean
python3 audit_axioms.py --source Wirelingo/UartTx.lean --audit UartTxAudit.lean
python3 audit_axioms.py --source Wirelingo/PulseTeachCert.lean --audit PulseTeachCertAudit.lean
python3 audit_axioms.py --source Wirelingo/Pareto.lean --audit ParetoAudit.lean

python3 check_model.py
python3 check_negative_controls.py
python3 check_uart_tx.py
python3 check_pulse_teach.py
python3 check_protocols.py
python3 check_wlcc_cert.py
