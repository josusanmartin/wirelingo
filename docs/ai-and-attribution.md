# AI-Use Disclosure & Attribution

## Authorship & AI Assistance Disclosure

In accordance with the Jane Street Protocol Emulator / Tiny Tapeout ASIC competition guidelines, this project transparently discloses the use of AI coding and verification assistants during development:

- **Project creator & author:** Josu San Martin (repository owner, architecture direction, final design selection, physical/verification steering, and all public release decisions).
- **AI tools used:** Large-language-model coding agents (Anthropic Claude / OpenAI Codex / Google Gemini Antigravity) assisted iteratively across RTL exploration, `v0.4` timing-closure iterations, Python/OCaml tooling and browser Studio UI, SymbiYosys formal harnesses, Lean 4 proof engineering, documentation curation, and automated test generation.
- **Verification discipline:** Every quantitative claim in this repository is backed by deterministic, reproducible, open-source tool execution (Icarus Verilog + cocotb, Yosys + Slang + SymbiYosys + Bitwuzla/Boolector, Lean 4.28 kernel + LRAT checker, LibreLane `3.1.0rc1` / OpenROAD / OpenSTA / KLayout / Netgen, and Tiny Tapeout precheck) rather than unverified LLM assertions. Negative controls and mutation suites are run alongside positive proofs so broken checkers fail loudly.

## License & Third-Party Attributions

Wirelingo is licensed under the **Apache License 2.0** (see [`LICENSE`](../LICENSE)).

This design builds on and targets the following open-source silicon and verification ecosystems:

- **Tiny Tapeout** (`ttihp27a`, `tt-gds-action`, `tt-support-tools`) — shuttle harness, precheck, and packaging workflow.
- **IHP Open PDK** (`ihp-sg13cmos5l`, commit `e73adb4045731ddec21634146d536380057f6a26`) — 130 nm CMOS5L standard cells and `RM_IHPSG13_1P_256x32_c2_bm_bist` SRAM macro.
- **LibreLane `3.1.0rc1`**, **OpenROAD**, **OpenSTA**, **Yosys**, **Slang**, **KLayout**, **Netgen**, **Magic**, **Icarus Verilog**, **cocotb** — open-source RTL-to-GDS, signoff, and simulation stack.
- **SymbiYosys**, **Bitwuzla**, **Boolector**, **Yices**, **CaDiCaL**, **Lean 4.28** — formal verification and theorem-proving stack.
- **OCaml** & **`js_of_ocaml`** — independent reference assembler, cycle simulator, `wlcc` DSL compiler, and offline browser Studio runtime.
- **Raspberry Pi RP2040 PIO** — architectural inspiration for deterministic side-set/delay bit-banging cores (Wirelingo is an independent clean-room ISA and RTL design).
