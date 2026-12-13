#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"

if ! command -v lake >/dev/null 2>&1 && [ -x "$HOME/.elan/bin/lake" ]; then
  export PATH="$HOME/.elan/bin:$PATH"
fi

lake build
lake build Wirelingo.RtlGating Wirelingo.RxAutopush Wirelingo.Pareto
lake build Wirelingo.RtlExtracted Wirelingo.RtlBridge Wirelingo.RtlTraceProofs Wirelingo.RtlUartTx
lake build Wirelingo.RtlFifoExtracted Wirelingo.RtlFifoBridge
lake build Wirelingo.PulseTeachFull pulse_full_cert_check
lake build Wirelingo.RtlFullCoreExtracted Wirelingo.RtlFullIsa
lake build Wirelingo.RtlPulseTeachFull
lake build Wirelingo.RtlPeriphExtracted Wirelingo.RtlTopImemBridge Wirelingo.RtlHostportBridge Wirelingo.RtlLineBridge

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
python3 audit_axioms.py --source Wirelingo/RtlBridge.lean --audit RtlBridgeAudit.lean \
  --namespace Wirelingo.RtlBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlTraceProofs.lean --audit RtlTraceAudit.lean \
  --namespace Wirelingo.RtlBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlUartTx.lean --audit RtlUartTxAudit.lean \
  --namespace Wirelingo.RtlBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlFifoBridge.lean --audit RtlFifoBridgeAudit.lean \
  --namespace Wirelingo.RtlFifoBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/PulseTeachFull.lean --audit PulseTeachFullAudit.lean \
  --namespace Wirelingo.PulseTeachFull
python3 audit_axioms.py --source Wirelingo/RtlFullIsa.lean --audit RtlFullIsaAudit.lean \
  --namespace Wirelingo.RtlFullIsa --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlPulseTeachFull.lean --audit RtlPulseTeachFullAudit.lean \
  --namespace Wirelingo.RtlPulseTeachFull --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlTopImemBridge.lean --audit RtlTopImemAudit.lean \
  --namespace Wirelingo.RtlTopImemBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlHostportBridge.lean --audit RtlHostportAudit.lean \
  --namespace Wirelingo.RtlHostportBridge --allow-bv-decide
python3 audit_axioms.py --source Wirelingo/RtlLineBridge.lean --audit RtlLineAudit.lean \
  --namespace Wirelingo.RtlLineBridge --allow-bv-decide

python3 check_model.py
python3 check_negative_controls.py
python3 check_uart_tx.py
python3 check_pulse_teach.py
python3 check_pulse_teach_full.py
python3 check_protocols.py
python3 check_demo_certs.py
python3 check_wlcc_cert.py

if command -v yosys >/dev/null 2>&1 && command -v bitwuzla >/dev/null 2>&1 && command -v boolector >/dev/null 2>&1; then
  python3 check_rtl_bridge_smt.py
  python3 check_fifo_bridge_smt.py
  python3 check_full_isa_smt.py
  python3 extract_periph_lean.py --check
  python3 check_periph_bridge_smt.py
  python3 check_frontend_equiv.py
  if [ "${RUN_RTL_BRIDGE_NEG:-0}" = "1" ]; then
    python3 check_rtl_bridge_neg.py
    python3 check_full_isa_neg.py
    python3 check_periph_bridge_neg.py
  fi
elif [ "${REQUIRE_RTL_BRIDGE_SMT:-0}" = "1" ]; then
  echo "ERROR: yosys, bitwuzla, and boolector are required when REQUIRE_RTL_BRIDGE_SMT=1" >&2
  exit 1
else
  echo "NOTE: skipping SV->Lean SMT bridge & frontend checks (yosys/bitwuzla/boolector not on PATH; set REQUIRE_RTL_BRIDGE_SMT=1 to require)"
fi
