# CHERIoT TestRIG - Sail and Kudu RVFI comparison

Two-phase randomised testing against Sail, followed by Kudu RTL replay and
RVFI comparison. The flow supports CHERIoT and standard RV32, local tools or
Docker for generation/Sail, and Verilator or VCS for RTL simulation:

1. **Generate** random RV32 instruction streams (RV32I + CHERIoT Xcheri).
2. **Phase 1** — run each stream through Sail once (`-f` instruction-file
   mode); Sail dumps its final memory state to an ELF
   (`elfs/trace_NNN.elf`). No RVFI is emitted on this path.
3. **Phase 2** — re-execute each ELF in Sail, capturing two things:
   - `results/trace_NNN_sail.log` — full verbose Sail trace (`-v` =
     instr / reg / mem / rvfi / platform / exception).
   - `results/trace_NNN_phase2.rvfi` — labeled v1 RVFI text decoded
     from the binary trace the patched Sail emits on the ELF re-exec
     path. **This is the comparison reference.**
4. **RTL replay and comparison** - select conflict-free ELFs, replay them in
   Kudu, and compare the retired RVFI packets against Phase-2 Sail.

Generation and Sail outputs land in **./two_phase_output/**. Kudu builds,
RTL traces and optional coverage live in the selected simulator directory
under **riscv-implementations/cheriot-kudu/sim/**.

> Original upstream README is preserved as
> [`README.orig.md`](./README.orig.md).
> RVFI-DII protocol notes are in [`RVFI-DII.md`](./RVFI-DII.md).

The current entry points and backend selection are documented below.
[SIMULATION_FLOW.md](./SIMULATION_FLOW.md) provides detailed phase, backend and
file-format descriptions. [test_list.txt](./test_list.txt) holds the reference
invocation of every template used for Kudu; the Kudu-side test plan,
per-template limitations and coverage results are in
**riscv-implementations/cheriot-kudu/sim/testplan/TestRIG.md**.

---

## End-to-end flow: run_sim.sh

Run commands from the TestRIG repository root after initializing the submodules
and preparing either the [local tools](#local-tool-and-sail-setup-linux) or the
[Docker image](#standalone-sail-flow-with-docker).

**Local tools are the default.** Both **run_sim.sh** and
**utils/scripts/run_cheriot_kudu_rvfi.py** automatically source
**${CHERIOT_TOOLS:-$HOME/riscdev/cheriot_tools}/activate.sh** for native
generation/Sail execution. Set **CHERIOT_TOOLS** to use another installation.

| Options | Generation and Sail | Kudu RTL |
|---|---|---|
| None | Local tools | Local Verilator |
| **--docker** | Docker Compose service **testrig** | Local Verilator |
| **--vcs** | Local tools | VCS in the local checkout's **sim/run_dii** |
| **--docker --vcs** | Docker Compose service **testrig** | VCS in the local checkout's **sim/run_dii** |

Docker selection does not put the RTL simulator in the container. Host Python
with **pyelftools** is still needed for ELF selection; the selected host RTL
toolchain must also be available. The drivers do not build the Docker image.

```bash
# Small native CHERIoT run: one wrapper invocation, one generated test.
./run_sim.sh --test arith --case_cnt 1 \
    --phase1_instr_count 128 --phase2_instr_count 160 1

# Use Docker for generation/Sail; keep Verilator on the host.
./run_sim.sh --docker --test arith --case_cnt 1 1

# Select VCS; coverage remains off unless --cov is supplied.
./run_sim.sh --vcs --test arith --case_cnt 1 1

# Enable cumulative functional and code coverage.
./run_sim.sh --vcs --cov --test arith --case_cnt 1 \
    --phase1_instr_count 128 --phase2_instr_count 160 1

# Standard RV32 Sail and +PMODE=0 on the same CHERIoT-capable VCS model.
./run_sim.sh -rv32 --vcs --cov --test arith --case_cnt 1 1
```

The final positional **N** counts complete Python-wrapper invocations, not
individual traces. Its default is **1000**. Each invocation generates
**--case_cnt** traces, default **100**; both instruction limits default to
**1000**, with **--phase2_instr_count** inheriting **--phase1_instr_count**
when omitted. The normal template is **caprandom**; **run_sim.sh -rv32**
still forwards it, so explicitly choose an RV32-compatible template such as
**rv32mem**, **rv32ctxmix**, **random**, **compressed** or **arith** (see
[Templates](#whats-in-the-generated-streams)).

**--phase1_no_sail** constructs ELFs directly using **build_struct_elf.py**,
requires a QCVEngine supporting **strrandom**, and selects that template when
**--test** is omitted. It skips only Phase-1 Sail; Phase-2 Sail is still required.
It cannot be combined with **-rv32**.

The older **--remote_vcs USER@HOST** backend is separate from **--vcs** and
retains its site-specific SSH/shared-directory setup. These options are mutually
exclusive; **--cov** applies only to the local-checkout **--vcs** backend.

### VCS compilation and cumulative coverage

Load the farm's VCS tool environment before using **--vcs**. Outside an existing
LSF/NC job, either driver automatically submits its VCS-enabled invocation through
**submit -i**. The shell driver compiles once before its wrapper loop; simulations
run sequentially inside that allocation rather than submitting each test.
Simulations queue for a runtime license when none is available.

The VCS working directory is
**riscv-implementations/cheriot-kudu/sim/run_dii**. It contains these compiler-input
links:

| Link in sim/run_dii | Target |
|---|---|
| **vcscomp** | **../run/vcscomp** |
| **kudu.vcs.f** | **../run/kudu.vcs.f** |
| **cm_hier.cfg** | **../run/cm_hier.cfg** |

The compiler runs with **-dii -nowave** and a fresh **-outdir=build_<unique-id>**;
**--cov** adds **-cov**. Both **simv32** and **simv** are built, but this flow
uses **simv** for both runtime modes, adding **+PMODE=0** for RV32. The build
directory and coverage-enabled status are recorded in
**run_dii/testrig_vcs_build.json** for subsequent Python invocations.

**--cov** enables the SystemVerilog functional coverage model plus
**line+cond+tgl+fsm+branch+assert** code/assertion coverage. The hierarchy
configuration limits code coverage to **tb_kudu_top.dut**.

Coverage accumulates in **run_dii/cov_testrig.vdb** by default. Each simulated
test gets a unique record; later invocations, including compatible recompiles
and RV32-mode runs, retain earlier records. A database lock serializes coverage
writers. Existing **cov_kudu.vdb** databases are not used or reset.

Use **--cov-dir DIR** to select another campaign. Relative paths resolve from
**sim/run_dii**, and **.vdb** is appended when omitted. **--cov** requires
**--vcs**, and **--cov-dir** requires **--cov**. A database with missing or
incompatible build provenance is rejected without replacing it; after changing
RTL, the coverage model or compiler inputs, select a fresh **--cov-dir**.
The Python runner also rejects stale or non-coverage executables for coverage
runs; rebuild first.

Reports are generated separately. For example, on the farm, from the TestRIG
root, write a report into a fresh scratch directory:

```bash
report_dir="$(mktemp -d "/home/scratch/fortress/$USER/testrig_urg_XXXXXXXX")"
submit -i urg \
    -dir "$PWD/riscv-implementations/cheriot-kudu/sim/run_dii/cov_testrig.vdb" \
    -format text -report "$report_dir"
```

Use the selected campaign's database path if **--cov-dir** was supplied.

### Python entry point and reuse modes

**utils/scripts/run_cheriot_kudu_rvfi.py** orchestrates generation/Sail,
ELF conflict filtering, RTL execution and comparison. It accepts **--docker**,
**--vcs**, **--cov**, **--cov-dir**, and **--root DIR**. Unlike the shell wrapper,
it reuses an existing RTL build unless **--vcs --compile-only** is requested.
Use **--sail-mode rv32** instead of the shell wrapper's **-rv32**.

| Python option | Work performed |
|---|---|
| **--vengine_only** | Generate instruction text only |
| **--phase1_only** | Generate instruction text and Phase-1 ELFs |
| **--phase2_only** | Reuse existing ELFs; rerun Phase-2 Sail, RTL and comparison |
| **--verilog_only** | Reuse existing ELFs and Sail results; rerun RTL and comparison |
| **--diff_only** | Compare existing Sail/selected-backend RTL results only; no tool activation or farm submission |
| **--vcs --compile-only** | Build VCS and stop; cannot be combined with a phase-only mode |

For example, after generating the 160-packet reference in the VCS example:

```bash
# Optional rebuild without regenerating the program or reference.
python3 utils/scripts/run_cheriot_kudu_rvfi.py --vcs --cov --compile-only

# Reuse the program/reference and append another coverage test record.
python3 utils/scripts/run_cheriot_kudu_rvfi.py --vcs --cov \
    --verilog_only --phase2_instr_count 160

# Strict comparison of existing VCS results, without running a simulator.
python3 utils/scripts/run_cheriot_kudu_rvfi.py --vcs --diff_only \
    --phase2_instr_count 160 --packet-slack 0 --no-relaxed_compare
```

Pass the same **--cov-dir** when reusing a custom campaign. Phase-2 limits should
match the existing reference. Default comparison enables known-benign mismatch
rules and permits an RVFI packet shortfall of **200**; the final example disables
both allowances.

### Outputs and retention

| Location | Contents |
|---|---|
| **two_phase_output/** | Generated instruction text, ELFs, data/tag overlays, Sail logs and Phase-2 RVFI |
| **cheriot-kudu/sim/verilator/results/** | Verilator **trace_NNN.rvfi** and **trace_NNN.trace** |
| **cheriot-kudu/sim/run_dii/results/** | VCS **trace_NNN.rvfi** and **trace_NNN.trace** |
| **cheriot-kudu/sim/run_dii/build_<unique-id>/** | Fresh VCS executables, compiler logs and optional coverage design databases |
| **cheriot-kudu/sim/run_dii/cov_testrig.vdb/** | Persistent cumulative test coverage, separate from ordinary results |

The **cheriot-kudu/** paths above are under **riscv-implementations/**.
Normal wrapper runs clean **two_phase_output/** and replace the selected
backend's **results/**; test numbering restarts on each outer invocation.
Archive results you need before another run. Coverage and previous VCS build
directories are retained.

Use a fresh scratch-backed checkout/workspace for verification artifacts rather
than a quota-limited home directory. **--cov-dir** relocates only coverage;
**TMPDIR** relocates temporary files, not the fixed build/Sail/result directories.
The standalone Sail driver accepts **--work-dir** for its own outputs.

---

## Standalone Sail flow with Docker

Requires Docker Desktop (Mac/Windows) or Docker Engine (Linux).

```bash
# 0. ONE-TIME: bring the host repo + submodules onto the policy branches.
#    Run this:
#      - the first time you clone TestRIG, OR
#      - whenever upstream advances any of the three branches and you
#        want the build to pick up the new commits.
#    The script is idempotent — safe to re-run.
./scripts/setup_submodules.sh
#
# What it does:
#   TestRIG                                 → dii-read-from-file
#   riscv-implementations/cheriot-sail      → dii-read-from-file
#   .../cheriot-sail/sail-riscv (nested)    → cheriot-dii-read-from-file
# It also `git submodule update --init --recursive` if anything's
# missing, and `git pull --ff-only` each repo to its origin tip.

# 1. Build the image. The Dockerfile COPYs your host source tree
#    as-is, so the working tree state from step 0 (or any later
#    edits you've made) is what ends up in the image.
docker compose build --no-cache testrig    # fresh
# Or just `docker compose build` for cached subsequent builds.
#
# Shortcut: `./scripts/docker_build.sh` chains steps 0 + 1 into one
# command. Useful when you want both setup + build to happen
# reliably (e.g. in CI).

# 2. Run. Pick one:
docker compose up testrig-quicktest     # 10 traces (≈1 min)
docker compose up testrig-fulltest      # 100 traces (≈10 min)
docker compose up testrig-sail-only     # 50 traces

# 3. Inspect results — written to ./two_phase_output on the host.
ls two_phase_output/
cat two_phase_output/SUMMARY.txt
head -40 two_phase_output/results/trace_001_phase2.rvfi  # labeled RVFI text (deliverable)
head -20 two_phase_output/results/trace_001_sail.log     # Phase-2 verbose Sail log
```

Interactive container for ad-hoc runs:

```bash
docker compose run --rm testrig                         # drops you to a shell
docker compose run --rm testrig ./run_two_phase.sh -c 5 -n 30 --clean
```

### What you get in `two_phase_output/`

```
two_phase_output/
├── traces/
│   ├── trace_001.hex.txt        # random RV32 hex — input to Sail -f
│   └── trace_001.S              # assembly view (human-readable only)
├── elfs/
│   └── trace_001.elf            # phase-1 memory dump
├── rvfi_bin_phase2/
│   └── trace_001_phase2.rvfi.bin  # phase-2 binary RVFI v1 (88 B/insn)
├── results/
│   ├── trace_001_phase2.rvfi    # phase-2 labeled RVFI text (the deliverable)
│   └── trace_001_sail.log       # phase-2 full Sail log (-v all channels)
└── SUMMARY.txt
```

### What the RVFI text trace looks like

Each instruction becomes one block with every v1 RVFI field on its own
line, plus a best-effort mnemonic hint:

```
# --- RVFI packet 7 ---
order     : 7
halt      : 0x00
trap      : 0x00
intr      : 0x00
pc_rdata  : 0x000000008000001c
pc_wdata  : 0x0000000080000020
insn      : 0x00700293  ; addi x5, x0, 7
rs1       : x00  rdata=0x0000000000000000
rs2       : x00  rdata=0x0000000000000000
rd        : x05  wdata=0x0000000000000007
mem_addr  : 0x0000000000000000
mem_rmask : 0b00000000 (0 byte(s))
mem_rdata : 0x0000000000000000
mem_wmask : 0b00000000 (0 byte(s))
mem_wdata : 0x0000000000000000
```

The trace ends with a single halt packet (`halt = 0x01`), mirroring
QCVEngine's on-wire format. v1 packets do **not** carry CHERI cap
register data (`cs1_rdata`/`cs2_rdata`/`cd_wdata`/tags) — the Sail
binary is hard-coded to v1 (`riscv_sim.c:75`). Promoting to v2 requires
a Sail-side source change; ping if you want that follow-up.

### Submodule + branch setup script

`scripts/setup_submodules.sh` is the source of truth for which
branches the build expects:

```
TestRIG                                 → dii-read-from-file
riscv-implementations/cheriot-sail      → dii-read-from-file
.../cheriot-sail/sail-riscv (nested)    → cheriot-dii-read-from-file
```

It's safe to re-run. Behaviour:

1. Verifies TestRIG is on `dii-read-from-file` (warns if you've
   switched to another branch — it won't auto-clobber your top-level
   working tree).
2. Runs `git submodule update --init --recursive` if
   `riscv-implementations/cheriot-sail` is empty (first-time clone).
3. For each of the three repos: `git fetch origin <branch>`, switches
   to that branch (creating a local tracking branch on first run),
   and `git pull --ff-only origin <branch>` to pick up upstream
   commits. Fails loudly if a branch doesn't exist on origin.
4. Re-runs the nested `submodule update --init --recursive` inside
   `cheriot-sail` after switching its branch (the checkout may have
   moved the nested sail-riscv pointer).
5. Prints a summary: each repo's current branch + short SHA.

If upstream renames a branch, edit `TESTRIG_BRANCH`,
`CHERIOT_SAIL_BRANCH`, `SAIL_RISCV_BRANCH` at the top of the script.

The wrapper `scripts/docker_build.sh` is just
`setup_submodules.sh && docker compose build "$@"`.

### Container and host Sail binaries

The Dockerfile builds both the CHERIoT and standard RV32 RVFI simulators from
the checked-out Sail sources. These binaries are installed **inside the image**;
building Docker does not install native executables into the host checkout.
Host binaries must be built or installed separately for local-tools execution,
as described below. Do not rely on an old prebuilt artifact being present or
matching the current source revision.

---

## Local tool and Sail setup (Linux)

The end-to-end drivers expect **~/riscdev/cheriot_tools/activate.sh**, or an
installation selected by **CHERIOT_TOOLS**, to expose the local tools and
libraries. Native execution needs Python 3 with **pyelftools** and **LIEF**,
the selected Sail RVFI model and its runtime libraries, and normally QCVEngine.
Building the generator/models also needs GHC/Cabal, Sail, Z3, ELFIO and a
compatible C/C++ toolchain. Verilator is needed for the default RTL backend;
VCS and farm submission tools are needed for **--vcs**.

The native Sail executables must exist at these paths (executable symlinks to
matching native builds are also supported):

| Mode | Path relative to TestRIG |
|---|---|
| CHERIoT | **riscv-implementations/cheriot-sail/c_emulator/cheri_riscv_rvfi_RV32** |
| RV32 | **riscv-implementations/cheriot-sail/sail-riscv/c_emulator/riscv_rvfi_RV32** |

Installing or activating the tools alone does not create these model binaries.
For build instructions, see
[cheriot-sail/RUNNING.md](./riscv-implementations/cheriot-sail/RUNNING.md)
or [BUILD_SAIL_MACOS.md](./BUILD_SAIL_MACOS.md). Use the branches selected by
**scripts/setup_submodules.sh** for this TestRIG flow.

Check the installation before running:

```bash
source "${CHERIOT_TOOLS:-$HOME/riscdev/cheriot_tools}/activate.sh"
python3 -c 'import elftools, lief'
riscv-implementations/cheriot-sail/c_emulator/cheri_riscv_rvfi_RV32 --help
# Needed only for standard RV32 runs:
riscv-implementations/cheriot-sail/sail-riscv/c_emulator/riscv_rvfi_RV32 --help
```

The end-to-end drivers activate the tools automatically. The standalone
**run_two_phase.sh** does not: source the activation script yourself first,
then select a fresh output directory:

```bash
work_dir="$(mktemp -d "/home/scratch/fortress/$USER/testrig_sail_XXXXXXXX")"
./run_two_phase.sh --case_cnt 1 --phase1_instr_count 128 \
    --phase2_instr_count 160 --test arith --work-dir "$work_dir"
```

---

## `run_two_phase.sh` options

```
  -c, --count N          number of random traces          (default: 10)
  -n, --instructions N   Phase-1 generation size           (default: 1000)
      --case_cnt N      alias for --count
      --phase1_instr_count N
                         alias for --instructions
      --phase2_instr_count N
                         Phase-2 instruction limit (default: Phase-1 size)
      --sail-model MODE cheriot | rv32                     (default: cheriot)
  -a, --architecture A   arch string (drives register range) (default:
                          CHERIoT: rv32ecZifencei_Xcheriot; RV32: rv32imac)
  -w, --work-dir DIR     output directory                  (default:
                                       ./two_phase_output)
  -s, --seed N           RNG seed (Python fallback only; QCVEngine ignores)
      --gen MODE         generator: auto | qcvengine | python (default: auto)
      --template LABEL   QCVEngine template (default: CHERIoT: caprandom;
                                            RV32: random)
      --test LABEL       alias for --template
      --phase1_no_sail   build Phase-1 ELFs directly with build_struct_elf.py
                         (uses/requires the strrandom template)
      --vengine-only    generate instruction text only
      --phase1-only     stop after generating Phase-1 ELFs
      --clean            wipe work-dir contents first
  -h, --help             show this help
```

### What's in the generated streams

By default the driver uses the **QCVEngine** Haskell generator, the same one
used by the upstream CHERIoT verification engine, in its **--output-dir** mode:
it writes hex instruction files directly, with no RVFI-DII socket exchange.
**run_two_phase.sh** (generator mode **auto**) takes the first of
**qcvengine-gen** on **PATH**, **QCVEngine** on **PATH**, and a local Cabal build
under **vengines/QuickCheckVEngine/dist-newstyle**; if none is found it falls
back to the Python generator below.

Which binary that is depends on the flow:

| Flow | QCVEngine used | After changing a template |
|---|---|---|
| Local tools (default) | **$CHERIOT_TOOLS/haskell/bin/qcvengine-gen**, put on **PATH** by **activate.sh** | Rebuild and reinstall it (below) |
| **--docker** | The image's binary, built by the **hs-builder** stage of the **Dockerfile** from the host tree | **docker compose build testrig** |

**The binary on PATH wins over a fresh dist-newstyle build**, so rebuilding in
the source tree alone does not change what the local flow runs. An outdated
binary rejects new labels as an unknown template. To rebuild and install
locally (a GHC build is heavy: on the farm, run it with **submit -i -m 8**, and
keep the build directory on scratch):

```bash
source "${CHERIOT_TOOLS:-$HOME/riscdev/cheriot_tools}/activate.sh"
build_dir="$(mktemp -d "/home/scratch/fortress/$USER/qcv_build_XXXXXXXX")"
cd vengines/QuickCheckVEngine
cabal v2-build --builddir="$build_dir" exe:QCVEngine
install -m 755 "$(cabal list-bin --builddir="$build_dir" QCVEngine)" \
    "$CHERIOT_TOOLS/haskell/bin/qcvengine-gen"
```

To try a new binary without replacing the installed one, put a directory
containing a **qcvengine-gen** link to it at the front of **PATH** after
sourcing **activate.sh**.

#### Templates

Templates live in **vengines/QuickCheckVEngine/src/QuickCheckVEngine/Templates/**
and are registered in **allTests** in **Main.hs**; pick one with **--test LABEL**
(**--template** in **run_two_phase.sh**). A template is offered only when its
architecture predicate matches: CHERIoT runs use **rv32ecZifencei_Xcheriot**,
RV32 runs (**-rv32** / **--sail-mode rv32**) use **rv32imac**. The templates
used for Kudu, with the counts of the Kudu coverage campaigns (reference
commands in [test_list.txt](./test_list.txt)):

| Label | Sail | Content | Cases x instructions |
|---|---|---|---|
| **caprandom** (default) | CHERIoT | **randomCHERITest** (GenCHERI.hs): legal loads/stores, cap loads/stores, the full Xcheri set, SCR/CSR accesses, bounded PCC | 100 x 1000 |
| **caparith** | CHERIoT | Capability arithmetic (bounds, exponents, permissions, otypes) on seeded operands | 10 x 20000 |
| **caprevoke** | CHERIoT | Capability loads with a randomised revocation-bitmap neighbourhood | 10 x 10000 |
| **strrandom** | CHERIoT, **--phase1_no_sail** | Structured program: subroutines with stack frames, calls and returns (GenCHERIStruct.hs) | 10 x 3000, Phase 2 10000 |
| **capauth** | CHERIoT | Loads/stores through capabilities with random tag, bounds, permissions, otype and address | 10 x 10000 |
| **capjump** | CHERIoT | Capability jumps with varied permissions, bounds and sentry types | 30 x 10000 |
| **ctxmix** | CHERIoT | Dense jump/LSU/CSR/SCR/mul-div/SYS/illegal windows for the pipeline-context crosses | 30 x 10000 |
| **rv32mem** | RV32 | RV32IM/A arithmetic and memory with a test-wide base register | 10 x 10000 |
| **rv32ctxmix** | RV32 | RV32IMAC counterpart of ctxmix, with AMOs and jump pairs (RandomTest.hs) | 10-20 x 10000 |
| **random** | RV32 | Generic random template | 30 x 1000 |
| **compressed** | RV32 | RVC instructions | 30 x 1000 |

**random** and **compressed** use unconstrained addresses: stores can wrap
into the program or land near 0xffffffff, where the RV32 Sail ELF dump fails.
Phase 1 tolerates per-case failures, so keep these at about 1000 instructions
(roughly three quarters of the cases survive). **rv32mem** and **rv32ctxmix**
need M, A and no CHERI, so they exist only for RV32; the CHERIoT Sail model
has no A extension, so CHERIoT templates emit no AMOs.

Other registered labels, such as **caprvcrandom** (caprandom plus RVC),
**arith**, **mem**, **control**, **csr**, **capinspect**, **capmisc** and
**capcontrol**, are narrower upstream templates. The full list is in
**allTests**; QCVEngine prints it for an unknown label.

### Python fallback generator

A pure-Python port lives at `utils/scripts/batch_generate_instructions.py`.
It's used automatically when `qcvengine-gen` is not on `PATH`, or can be
forced with `--gen python`. Encodings are ported directly from the
QuickCheckVEngine Haskell source
(`vengines/QuickCheckVEngine/src/RISCV/RV32_Xcheri.hs`), so the bit layouts
match what the Haskell generator would produce. Current CHERIoT coverage:

- **Inspection:** cgetperm, cgettype, cgetbase, cgetlen, cgettag,
  cgetaddr, cgethigh, cgettop, cmove, ccleartag
- **Arithmetic / modification:** csub, cincaddr, cincaddrimm, csetaddr,
  csethigh, csetbounds, csetboundsexact, csetboundsimm, candperm
- **Assertions:** ctestsubset, csetequalexact

Mix is ~50/50 by default. Tune with:

```bash
# CHERI-heavy Python fallback (90% cap instructions)
docker compose run --rm testrig python3 utils/scripts/batch_generate_instructions.py \
    -o /testrig/two_phase_output/traces -c 10 -n 50 --cheri-weight 0.9
# Force the Python fallback through the normal driver
./run_two_phase.sh --gen python -c 5 -n 30 --clean
# Force QCVEngine even if both are available
./run_two_phase.sh --gen qcvengine --template caprandom -c 5 -n 30 --clean
```

---

## Layout

```
.
+-- Dockerfile                         # multi-stage Sail/QCVEngine build and runtime image
+-- docker-compose.yml                 # standalone Sail services
+-- run_sim.sh                         # build RTL once, repeat the complete comparison flow
+-- run_two_phase.sh                   # generation, Phase 1, data embedding and Phase 2
+-- scripts/
|   +-- setup_submodules.sh            # select/update the configured source branches
|   +-- docker_build.sh                # source setup followed by Docker image build
+-- utils/scripts/
|   +-- run_cheriot_kudu_rvfi.py        # local/Docker Sail, Verilator/VCS, coverage and comparison
|   +-- batch_generate_instructions.py # Python instruction-generator fallback
|   +-- generate_elfs_from_traces.py    # normal Phase 1: Sail instruction file -> ELF
|   +-- build_struct_elf.py             # --phase1_no_sail: structured instructions -> ELF
|   +-- gen_addata.py                   # embed shared data/tag overlays into ELFs
|   +-- run_phase2_sail.py              # ELF replay -> Sail log and binary RVFI
|   +-- rvfi_to_text.py                 # binary RVFI -> labeled text
|   +-- elf2dii_batch.py                # conflict-free ELF selection
|   +-- compare_rvfi_text.py            # standalone text-trace comparator
+-- riscv-implementations/
|   +-- cheriot-sail/                   # CHERIoT model and nested sail-riscv RV32 model
|   +-- cheriot-kudu/
|       +-- sim/verilator/              # default RTL build/run directory
|       +-- sim/run_dii/                # VCS compiler links, builds, results and coverage
+-- vengines/QuickCheckVEngine/         # authoritative Haskell instruction generator
+-- test_list.txt                      # reference run_sim.sh invocation per template
+-- SIMULATION_FLOW.md                 # detailed phase/backend/file-format description
+-- BUILD_SAIL_MACOS.md                 # native-build instructions for macOS
+-- README.orig.md                     # upstream TestRIG README
```
