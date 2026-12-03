# Wirelingo: building an ASIC with AI agents, without chip-design experience

## In the author's words

I'm not a chip designer.

My background is in software and entrepreneurship, and before starting Wirelingo I had no experience designing an ASIC. I had never taken a chip through synthesis, place and route, timing closure, DRC, LVS, antenna checks, or any of the other steps between RTL and something that can actually be manufactured.

I started the project on September 30, 2026.

The unusual part is that I did not first spend months learning semiconductor design and then build the chip. I started building immediately, using frontier AI models and autonomous coding agents as the domain experts.

In practice, I let the agents lead. They propose architectures, write RTL, build verification infrastructure, investigate timing failures, work through physical-design problems, and review each other's work. I supervise the project, make the higher-level decisions, question assumptions, and decide what evidence I need before accepting that something works. Much of the time I am working on other projects while the agents continue pushing the design forward.

That makes Wirelingo partly an ASIC project and partly an experiment in a new way of doing engineering.

The interesting question for me is not whether an AI can generate Verilog. It obviously can.

The question is what happens when AI allows someone to operate far outside their existing field of expertise.

I cannot personally inspect thousands of gates and determine that the design is correct. I cannot rely on reading the RTL and saying that it looks reasonable. And asking another AI whether the first AI did a good job does not solve the problem either.

So the project quickly became about evidence.

Instead of trusting the implementation, I try to construct independent ways for it to fail: two implementations of the specification compared cycle by cycle, formal proofs, mutation testing, independent protocol decoders, FPGA execution, gate-level simulation, timing analysis, physical verification, and a separate AI agent whose job is to attack the assumptions made by the others.

That distinction has become the most interesting part of the project for me.

AI gives me access to expertise I do not personally have. But access to expertise is not the same thing as knowing that the answer is correct.

Wirelingo is my attempt to find out whether sufficiently strong verification can bridge that gap.

If it can, the larger implication is much more interesting than this particular chip: the limiting factor in highly technical engineering work may increasingly become not whether a person knows how to produce the implementation themselves, but whether they know how to specify the problem, direct capable agents, and construct enough independent evidence to know when the result can be trusted.

## How it was built

Three kinds of agent did the work, directed by one person.

* **Claude Code** (Anthropic), with Claude Opus 5.5 and, on 2026-11-15 and
  16 and again from 2026-11-25, Claude Fable 5.2: most of the engineering,
  in sessions and sub-agents that each work in their own git worktree.
* **Codex CLI** (OpenAI): `gpt-6-astra` directing five `gpt-6.1-sol` workers
  from 2026-10-11 to 2026-10-14 (Lean proofs, protocol firmware, flow
  tooling and release tests, documentation, and an expansion study), each in
  its own worktree; the 17 commits of theirs accepted for integration are on
  `main`. Then `gpt-6-astra` alone, on 2026-11-12 and 13 and on 2026-11-19
  (both below). Earlier Codex sessions, in the first week of October, did
  the review in [review.md](review.md) and are the "Codex" of the table
  below; the records kept here do not name the model they used.
* **An independent verifier**, a separate Claude Code session, from
  2026-11-02 ([how it works](verification-story.md#how-an-agents-claim-gets-checked)).

**How a piece of work moves.** One Claude Code session directs the others. A
task goes to an agent that works in its own git worktree, commits on a
branch and states its claims with what it measured. The verifier, which has
not seen that agent's reasoning, takes the commit in its own checkout,
reruns the tests, tries to break the claims and writes a report whose first
line is PASS or FAIL. A FAIL goes back for a fix and a new attack. A PASS is
merged. The author sets the goals and the scope, decides what the evidence
has to show, and reads the results. Not everything went through the
verifier: it started on 2026-11-02, it checks the batches sent to it, and
its reports after 078b are not yet published (below).

The rest of this page is the record behind that: what the agents did, what
the author did, and the evidence that stands between an agent's claim and
the GDS.[^first]

[^first]: This section once opened with "The author worked with Claude Opus
    5.5 and Astra." That sentence was written on 2026-10-06, before the Codex
    team above existed, and the records do not say what it referred to then.

From 2026-11-15 to 2026-11-16, the second design audit, part of the
orchestration, the last six commits of the 3-core 8x4 build's release
preparation (up to its shipping commit) and its first two evidence commits
were done with Claude Fable 5.2, in Claude Code, as the session that
reviewed that work reports; those eight commits' `Co-Authored-By` lines
name it. The commits
that record the release run's results name Claude Opus 5.5. From 2026-11-25
the follow-up to a fourth design audit (documentation, host tools and tests,
with no change to `src/`) was again done with Claude Fable 5.2, as those
commits' lines show. The rest of the
work is credited as this page says.

Eleven commits of 2026-11-12 and 2026-11-13 (UTC) carry a `Co-Authored-By`
line naming `GPT-6-Astra (Codex)`, the Codex model named above: a review of the 8x4 work as it stood, with its fixes. They
change the `usb_enum` and `usb_enum_ep1` firmware (configuration and the EP1
data toggle kept when a request is rejected); the formal core-safety check
and its mutants (every core index and FIFO depth of the 8x4 build);
`flow/signoff.py` (invalid and contradictory metrics refused); the assembler
and its OCaml port (pin directives that would wrap a field refused); the CI
test workflow (the blind-test, RMII and Ethernet RTL suites added);
[isa.md](isa.md) (the divider when INT is zero); model tests for these
changes; the MicroPython driver's firmware image; README.md, `info.yaml`,
the evidence index and fifteen other docs pages (this one among them); and an
evidence folder of their validation runs
([evidence/astra-review/](../evidence/astra-review/README.md)).
A Claude Opus 5.5 merge commit, `3debe08`, brought them in; its message names
the independent verifier's item 090, which is not published here.

Two commits of 2026-11-19, `630310a` and `da86084`, carry both a
`GPT-6-Astra (Codex)` and a `Claude Opus 5.5` line. They bring in a package
the Codex model wrote: the [live-reload](live-reload.md) and
[I2C snapshot](i2c-autonomous.md) demonstrations with their viewers and
replay scripts, among them the SENT receiver; the I2C controller's 100 and
400 kHz presets; `usb_enum_ep1` resending a kept report after a lost ACK;
and fixes to the Python and OCaml assemblers. The Claude session ported the
package in and merged its README additions by hand. A review found text in
the package that was wrong or unsupported, as the first commit's message
says, and the twelve Claude commits that follow, up to `2432c4e`, correct
it, among them the I2C presets' timing margins.

On 2026-11-25 and 26 the author gave two models the same instruction at the
same time, a full audit and then improvements, without showing either the
other's work: a Claude Fable 5.2 session in Claude Code, and a Codex session
(its status line named the model `GPT-6.2-Astra`). Nothing in `src/` changed.

* **The Claude session** started seven read-only audit agents (RTL,
  write-up, toolchain, physical flow and CI, the unpushed code, evidence,
  and the competition's rules), then builder agents, each in its own
  worktree with one slice of the findings: the write-up; the host tools and
  the demo-board driver; 10BASE-T in firmware at 48 MHz
  ([eth10-48.md](eth10-48.md)); 32 more RTL mutants; the FPGA bench scripts;
  the OCaml tools' parity with the changed Python ones; two sweeps of
  sentences the day's changes had made stale. The session itself ran the
  shuttle's precheck and two trial hardens on the build host
  ([release-evidence.md](release-evidence.md#what-differs-from-the-templates-workflow-and-why)),
  the gate-level runs of the post-freeze and blind-test modules, and the
  integration: every builder's commits were read, cherry-picked and tested
  together.
* **Four fresh Claude agents** ran the second blind test, four protocols
  each, under the conditions in [blind-test-2.md](blind-test-2.md). Their
  71 new files went in as they wrote them; the session added the index
  page and the gate-level run.
* **The Codex session's audit** found, among other things, that three UART
  receivers accepted a glitch as a start bit. A Claude agent reproduced each
  finding before porting the changes by content; those commits' messages say
  where they came from, and their trailers name Claude because Claude wrote
  the ported text. One change of the audit's, to a frozen flow script, was
  not ported.
* **Not yet done for this batch:** the independent verifier has not reviewed
  it. Until it has, the commits of these two days rest on the tests named in
  their messages and on the builders' and the session's own checks.

## Who did what

| Role | Who | What it did here |
|---|---|---|
| Direction and judgment | the author | goals and scope (protocols, tile size, initially two cores; three for the 8x4 target), what to cut, when to stop exploring, every spec change, hardware and accounts (FPGA board, licenses, build machines) |
| Engineering | Claude (Claude Code) | ISA spec, golden model, assembler, RTL, firmware, cocotb/formal/mutation tests, LibreLane flow, physical experiments, FPGA bring-up |
| Independent review | Codex | read the repo cold, reproduced bugs with tests and proposed fixes ([review.md](review.md)) |
| Parallel work | Claude sub-agents | self-contained tasks in their own git worktrees (FPGA bring-up, the reverse-engineering demo), reporting measured results back |
| Independent verification | a separate Claude Code session, from 2026-11-02 | took each builder's item cold in its own checkout, reran the tests, attacked the claims and wrote a PASS or FAIL report; items and reports 000 to 078b are in [evidence/verifier/](../evidence/verifier/README.md) ([verification-story.md](verification-story.md#how-an-agents-claim-gets-checked)) |

**The commit trailers, counted.** At `06f98a8` (the commit before this page's
last revision; `git log --format=%B | grep -i co-authored`), 848 of the 926
commits carry a `Co-Authored-By` line, and three of them carry two (the
package of 2026-11-19, above, and one documentation commit of 2026-11-25
that a Fable 5.2 agent rebuilt from an Opus 5.5 one):

| Trailer | Commits |
|---|---|
| `Claude Opus 5.5` | 595 |
| `Claude Opus 5.5 (1M context)` (the same model with a longer context window) | 106 |
| `Claude Fable 5.2` | 137 (8 of the release preparation of 2026-11-15 and 16, and 129 of 2026-11-25 and 26, above) |
| `GPT-6-Astra (Codex)` | 13 (11 of the review of 2026-11-12 and 13, and the 2 of 2026-11-19, above) |
| none | 78 |

The 78 without a trailer, by date: 20 of 2026-09-30 and 2026-10-01, the
project's opening two days, whose records do not name the agent; 8 of
2026-10-07, the earlier Codex sessions' release-tool fixes; 41 of 2026-10-11
to 2026-10-14, while the Codex team above worked; and
9 merge commits of 2026-11-02 and 03. Which of the 8 and the 41 each
session wrote rests on those sessions' handoff notes, which are records
outside this repository (the Codex sessions' release-tool handoff lists eight
commits; the team's final handoff lists 17 of the 41 as its accepted
delivery sequence and does not attribute the other 24 one by one); nothing
in the repository checks it. Every commit is authored and
committed under the author's GitHub identity, so the trailer is what records,
commit by commit, which model wrote it.

**This write-up.** The README and the pages in `docs/` were drafted and
revised by the agents, as their commits' trailers show; the author's own words
are the section "In the author's words" above. The author chose what the
write-up leads with and reviews the README. Since 2026-11-02 the independent
verifier agent has checked the batches sent to it against the records; its
items and reports 000 to 078b are in
[evidence/verifier/](../evidence/verifier/README.md), and the later reports
are not yet published.

## The rule: no claim without independent evidence

Agents write fluent, confident text, and they make mistakes. The ones that
matter here are confident: "the fix is done", "this meets timing", "exactly
equivalent". So nothing in this repository rests on an agent's word. Each
claim has to be checked by something that doesn't share the agent's
assumptions:

* **Two implementations of one spec.** [isa.md](isa.md) is normative. A
  cycle-accurate Python model and the RTL implement it separately, and
  constrained-random programs, pins and host traffic run on both, compared
  every cycle ([verification.md](verification.md) §2). This catches an
  implementation slip on either side, but it is weaker against a
  misunderstanding of the spec itself: the same agents wrote both, and two
  languages don't make two minds. The checks below that don't share the
  spec's assumptions are what cover that.
* **Formal proofs** for the parts where a random test can miss a corner: the
  FIFOs against reference queues, host-port bus safety, core invariants, the
  line unit's phase tracking.
* **Mutation testing** checks the checks. Injected bugs in the model, RTL,
  firmware and assembler must each make a named test fail
  (`test/mutants.py`, 34 of 34 killed in the 2026-10-05 record; it now
  defines 419, and GitHub's `mutants` job killed 367 of 367 at the prior
  `2c97c15` release commit and at `bc8882b` and `00cd1c6`, before 52 more were
  added). Tests that pass whatever the code
  does are worthless, and agents write those too.
* **Third-party oracles.** sigrok's protocol decoders, written by other
  people for logic analyzers, decode the waveforms of the UART, SPI, I2C,
  USB (low and full speed) and CAN tests, and of the post-freeze protocols
  where a decoder exists, and must agree with what each test expected. They share no code or assumptions with our device models, so a
  bug common to the firmware and its model still shows up.
* **Device models that see only pins.** Firmware is tested against
  independent models of a UART, an I2C EEPROM, a USB host and so on, not
  against the code that drives them.
* **Physical signoff by script.** `flow/signoff.py` applies Tiny Tapeout's
  criteria to the run's own reports, and Tiny Tapeout's precheck runs on the
  GDS. The gate-level netlist reruns the top-level tests.
* **Hardware.** The v0.2 two-core RTL runs on a Kria KV260 FPGA at 50 MHz
  (the release clock is 48 MHz):
  firmware loads, UART crosses real pins, and the quad host port moves
  193.6 Mbit/s, the figure simulation predicted ([fpga/kv260](../fpga/kv260/README.md)).
  Most firmware, the post-freeze protocols among it, and USB enumeration
  against a replayed host waveform also ran there, against the other core or
  the FPGA's pattern generator. This is the v0.2 RTL in FPGA fabric, not the
  IHP netlist or its pads. The 3-core v0.3 RTL that ships has one board run, a
  smoke test on 2026-11-10, made before the CRC retime of 2026-11-12.
* **A second agent as adversary.** Codex reviewed the work cold, and Claude
  reviewed Codex's fixes. Neither was trusted to grade its own work.

## What this caught

Each of these was written or approved by an agent, and caught by one of the
mechanisms above rather than by the agent that made it:

| What went wrong | Caught by |
|---|---|
| The assembler encoded `nop` with an old field layout | a firmware test on the model (USB bit count off) |
| A global reset during an SPI transaction left the host port mid-command (R3) | Codex's review, reproduced as a test |
| The timing constraints cut every SCK/clk path, so the crossings were never timed (R2) | Codex's review |
| A USB device accepted a DATA packet with a corrupt PID (R4) | Codex's review |
| Codex's own signoff gate demanded slow-corner timing Tiny Tapeout doesn't require, so no run could ever pass | Claude reviewing the review |
| Codex's reset fix was correct, but its netlists congested routing | physical experiments: a dozen place-and-route runs, then a different global-routing setting |
| The two-core USB firmware took its own ACK for the host's | the concurrent RTL service test, once an unrelated cleanup made the host software faster |
| Claude described the FPGA as running "exactly" and "at full speed" before either was measured | a second review of that explanation; the claims were then measured on the board |
| The assembler computed `/` exactly and truncated each half of a split delay, so bidirectional DShot ran one clock short per level at 50 MHz | the KV260 board: `la_capture` measured lows of 600 and 1220 ns and a 1640 ns bit; the cycle model then showed the same, and `/` became integer division |
| `ws2812` held a 0 bit high for 2 ticks, not the header's 3, so at 50 MHz some 0 bits were 240 ns, outside WS2812B's T0H window | the cycle-model pass of the KV260 run script at 50 MHz, before the board run |
| `can_rx` missed the stuff bit after a CRC ending in five equal bits and drove its ACK a bit early (about one random frame in 31; the model tests' frames avoided it) | the same cycle-model pass, on a generator frame, before the board run |

The full lists are in [verification.md](verification.md) (bugs found by the
flow) and [review.md](review.md) (the independent review).

## What the human had to do

* **Set direction and cut scope.** Agents will happily keep optimizing.
  Choosing two cores for the earlier 6x4 design, then three for the 8x4
  target, requiring a clean repository and signoff, and deciding when an
  exploration had run long enough were the author's calls.
* **Own the spec changes.** Dropping cross-bank instruction fetch made the
  chip routable but changed what programs can do; that was the author's
  decision, not the agent's.
* **Provide the real world.** Accounts, licenses, build machines and the FPGA
  board, and the decision of what to publish and when.
* **Ask "how do you know?"** Most of the value came from refusing a
  summary until it pointed at a test, a report or a measurement.
* **Push for comparisons and further improvement.** The author asked which
  reference designs should be used to judge novelty, then asked for better
  efficiency and speed instead of a justification that the current design was
  already good enough.
* **Bring the hardware you have.** The FPGA validation put to use a Kria
  KV260 board the author had bought some time before; the agents set it up,
  built for it and ran the chip's RTL on it over the network.

## Limits

* The agents made every engineering decision below the level of goals and
  scope. The verification is broad, but it checks the spec as the agents
  wrote it; it can't catch a spec that asks for the wrong thing.
* Synthesis preserving the RTL's behaviour is proved for run fo6's netlist
  ([equivalence.md](equivalence.md)) and for the 3-core release netlist
  ([physical.md](physical.md#the-3-core-release-candidate-2026-11-15)): functionally, at zero delay, with the
  PDK's cell models, under the assumptions listed there. The inside of the
  cells is not checked; timing is left to STA and the timing-annotated
  gate-level tests.
* The FPGA validates the logic at speed, not the IHP silicon: pads, real
  timing and the latch FIFOs are only covered by static timing analysis,
  timing-annotated gate-level simulation of the exercised paths and,
  eventually, the chip itself.
