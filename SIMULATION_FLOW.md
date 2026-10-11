# Simulation flow from run_sim.sh

This document describes the checked-out scripts starting at
[`run_sim.sh`](./run_sim.sh), including normal Phase 1, `--phase1_no_sail`,
and the local Verilator / remote VCS backends. It is a source-level description,
not a record of a successful simulation run.

All paths below are relative to the TestRIG repository root unless explicitly
identified as container or remote paths. For brevity:

- `OUT` means `two_phase_output`.
- `KUDU` means `riscv-implementations/cheriot-kudu`.
- `SAIL` means the selected Sail executable, listed below.

## Overall flow

```text
run_sim.sh
  |
  +-- Local backend: build Kudu once with sim/verilator/vericomp -dii
  |   Remote backend: skip the local build
  |
  +-- Repeat N times: utils/scripts/run_cheriot_kudu_rvfi.py
        |
        +-- docker compose run --rm testrig
        |     |
        |     +-- run_two_phase.sh --clean
        |           |
        |           +-- Generate: QCVEngine (normally) / Python fallback
        |           |     Output: OUT/traces/trace_NNN.hex.txt
        |           |
        |           +-- Normal Phase 1:
        |           |     generate_elfs_from_traces.py -> Sail -f
        |           |     Output: OUT/elfs/trace_NNN.elf (memory dump)
        |           |
        |           +-- OR --phase1_no_sail:
        |           |     strrandom -> build_struct_elf.py
        |           |     Output: OUT/elfs/trace_NNN.elf (structured program)
        |           |
        |           +-- Both modes: gen_addata.py
        |           |     Update ELF with optional data/tag overlays
        |           |
        |           +-- Both modes: run_phase2_sail.py -> Sail ELF replay
        |           |     Output: OUT/results/trace_NNN_sail.log
        |           |             OUT/rvfi_bin_phase2/trace_NNN_phase2.rvfi.bin
        |           |
        |           +-- rvfi_to_text.py
        |                 Output: OUT/results/trace_NNN_phase2.rvfi
        |                         OUT/SUMMARY.txt (written by run_two_phase.sh)
        |
        +-- Host: elf2dii_batch.py (conflict check / ELF selection)
        |     Input: ELFs + Phase-2 Sail RVFI text
        |     Output: OUT/elfs/elfs_no_conflict.list
        |
        +-- Local: obj_dir/Vtb_kudu_top loads each selected ELF
        |     Output: KUDU/sim/verilator/results/trace_NNN.{rvfi,trace}
        |
        +-- OR remote: tar + shared-directory copy + SSH
        |     -> run_dii_rvfi.py -> VCS simv -> results.tar.gz
        |     Output: KUDU/sim/run_dii/results/trace_NNN.{rvfi,trace}
        |
        +-- run_cheriot_kudu_rvfi.py: check_results()
              Compare Kudu RVFI text against Phase-2 Sail RVFI text
              Output: PASS / Conditional PASS / failure on stdout + exit code
  |
  +-- run_sim.sh aggregates wrapper results, or stops at the first failure
```

**The comparison reference is Phase-2 Sail RVFI, not Phase-1 execution.**
`--phase1_no_sail` skips only Phase-1 Sail: Phase-2 Sail is still required.

## Tools and execution environments

| Boundary | Tools / configuration | Inputs | Outputs / responsibility |
|---|---|---|---|
| Source setup, before running | [`scripts/setup_submodules.sh`](./scripts/setup_submodules.sh), Git | Existing checkout and submodules | Initializes missing submodules and selects/pulls the configured Sail branches. This can change source checkouts; `run_sim.sh` does not invoke it. |
| Container build, before running | [`scripts/docker_build.sh`](./scripts/docker_build.sh), [`Dockerfile`](./Dockerfile), Docker Compose | Host source tree | The wrapper runs source setup, then `docker compose build`. The Dockerfile builds both Sail simulators with opam/Sail, ELFIO and C/C++, and QCVEngine with GHC/Cabal. Runtime includes Python, `pyelftools`, and LIEF. |
| Host orchestration | Bash, Python 3, [`docker-compose.yml`](./docker-compose.yml) | CLI options, built image | Runs the Python wrapper and the `testrig` container. `run_sim.sh` does not build or synchronize the Docker image. |
| Local RTL build | Verilator, Make, C/C++ compiler, `KUDU/sim/verilator/vericomp` | Kudu RTL/testbench, `kudu.verilator.f`, `swci_main.cpp`, `sim/tb/sparse_mem.cpp`, tracer sources | Builds `obj_dir/Vtb_kudu_top` and `obj_dir_rv32/Vtb_kudu_top`. `-dii` defines `DII_SIM`; the file list enables RVFI. |
| Remote RTL execution | `tar`, `cp`, SSH, remote `zsh`, `load_module_vcs`, `submit`, VCS `simv`, `urg` | Archived ELFs, selection list, prebuilt remote simulator | Produces archived RVFI/execution logs and, by default, accumulates VCS coverage remotely. |

The Compose service runs in `/testrig`. It bind-mounts host `two_phase_output`
there, so container-generated artifacts are available to the host wrapper.
It also bind-mounts `utils/scripts`, but **not `run_two_phase.sh` or the
simulator executables**: those come from the built image.

The selected Sail executables are:

| Mode | Executable inside the TestRIG tree | Default architecture in run_two_phase.sh |
|---|---|---|
| CHERIoT, default | `riscv-implementations/cheriot-sail/c_emulator/cheri_riscv_rvfi_RV32` | `rv32ecZifencei_Xcheriot` |
| Standard RV32, `run_sim.sh -rv32` | `riscv-implementations/cheriot-sail/sail-riscv/c_emulator/riscv_rvfi_RV32` | `rv32imac` |

## 1. Entry point, counts, and option propagation

`run_sim.sh` validates arguments, builds the local Verilator models once unless
`--remote_vcs` is supplied, then invokes the Python wrapper once per outer run.

| run_sim.sh option | Default | Propagation / effect |
|---|---|---|
| Positional `N` | `1000` | Number of complete Python-wrapper invocations, not number of traces within one invocation. |
| `--case_cnt C` | Wrapper default `100` when omitted | Python wrapper -> `run_two_phase.sh --case_cnt C` -> QCVEngine `--output-count C` or Python generator `--count C`. The standalone shell driver defaults to `10`, but the Python wrapper overrides that. |
| `--phase1_instr_count P` | `1000` | Python wrapper -> shell driver -> QCVEngine `-L P` or Python generator `--num-instructions P`. QCVEngine uses this as a generation-size parameter, so trace length is not guaranteed to equal P. |
| `--phase2_instr_count Q` | P | Python wrapper -> shell driver -> `run_phase2_sail.py --inst-limit Q` -> Sail `-l Q`; also local `+RVFI_MAX=Q` or remote `run_dii_rvfi.py --rvfi_max Q`. |
| `--test T` | `caprandom` | Python wrapper -> shell `--test T` -> QCVEngine `--output-template T`. The Python fallback does not implement template selection. |
| `--phase1_no_sail` | Off | Selects `build_struct_elf.py`; defaults T to `strrandom` and rejects another explicit test name. |
| `-rv32` | Off | Python `--sail-mode rv32` -> shell `--sail-model rv32`; selects standard RV32 Sail and runtime RTL `+PMODE=0`. Incompatible with `--phase1_no_sail`. |
| `--remote_vcs USER@HOST` | Off | Selects remote VCS instead of local Verilator. Does not bypass container generation or Phase-2 Sail. |

For RV32, explicitly choose an RV32-compatible test such as `--test rv32mem`
or `--test random`: `run_sim.sh -rv32` alone still forwards its `caprandom`
default, rather than adopting the shell driver's RV32 default.

Each normal wrapper invocation passes `--clean` to `run_two_phase.sh`.
Consequently, the shared `OUT` contents and local simulation result directory
are replaced on subsequent outer runs; trace numbering restarts at `trace_001`.
The outer summary is not an archive of every run.

## 2. Generate instruction text

[`run_two_phase.sh`](./run_two_phase.sh) selects the generator in `auto` mode:
`qcvengine-gen` on `PATH`, then `QCVEngine` on `PATH`, then a local Cabal build.
If none is found, it runs
[`batch_generate_instructions.py`](./utils/scripts/batch_generate_instructions.py).

The usual container path uses the QCVEngine executable built into the image.
Its file-output implementation is in
[`Main.hs`](./vengines/QuickCheckVEngine/src/QuickCheckVEngine/Main.hs).
It consumes the architecture, template, count, and generation size, and writes
`OUT/traces/trace_NNN.hex.txt`: one hexadecimal instruction per line, with
comments identifying instructions and provenance. No socket-based RVFI-DII
exchange is involved in this generation path.

The Python fallback writes both `trace_NNN.hex.txt` and an assembly companion
`trace_NNN.S`, adding an `ebreak` terminator. QCVEngine currently writes only
the hex text and does not append that terminator. The assembly companion is
for inspection, not an input to an assembler in this flow.

**Structured-mode requirement:** `--phase1_no_sail` needs actual QCVEngine
`strrandom` output. The Python fallback generates unstructured instructions
and cannot supply the initializer, main-loop placeholders, and subroutine
layout expected by the structured ELF builder.

## 3. Phase 1: two alternative ELF producers

| Property | Normal case | --phase1_no_sail case |
|---|---|---|
| Producer | [`generate_elfs_from_traces.py`](./utils/scripts/generate_elfs_from_traces.py) invokes Sail | [`build_struct_elf.py`](./utils/scripts/build_struct_elf.py), no Sail invocation |
| Input | `OUT/traces/trace_*.hex.txt` | The same filename pattern, containing QCVEngine `strrandom` programs |
| Default test through run_sim.sh | `caprandom`, or another explicitly selected compatible template | `strrandom` only |
| Processing | Sail executes the instruction-file stream and records its settled memory image | Python lays out instructions, rewrites structured control flow, and serializes an executable ELF directly |
| Output | `OUT/elfs/trace_NNN.elf` | `OUT/elfs/trace_NNN.elf`, not the standalone builder's default `struct_elfs` directory |
| Additional-data metadata | Optional `.addata_info`, recovered by Sail from initializer marker writes | `.addata_info`, decoded from initializer instructions by the builder |
| Phase-1 RVFI in this flow | Not requested | None |
| Next step | Additional-data embedding, then Phase-2 Sail | Exactly the same |

### Normal case: instruction-file execution and memory dump

For each input file, `generate_elfs_from_traces.py` runs this command shape:

```text
SAIL -f OUT/traces/trace_NNN.hex.txt --elf-output OUT/elfs/trace_NNN.elf
```

The wrapper does not pass a Phase-1 `-l` limit or request `--rvfi-output`.
It gives each subprocess a 60-second timeout and accepts a trace only if Sail
returns zero and its ELF exists. Partial batch failures are permitted as long
as at least one ELF is produced successfully.

The Sail file-mode implementation records instruction bytes at the current PC,
executes the supplied stream, handles traps, and dumps sparse memory as ELF
`PT_LOAD` segments. The ELF entry is `0x80000080`. If the initializer writes
additional-data metadata to the `0xffffff00` marker, Sail also writes
`.addata_info`. This is a post-Phase-1 memory image, not a register checkpoint
and not merely a dense copy of the input instruction list.

### No-Sail case: construct the structured program

The driver invokes the builder with input pattern `trace_*.hex.txt` and
output directory `OUT/elfs`. The structured template is implemented in
[`GenCHERIStruct.hs`](./vengines/QuickCheckVEngine/src/QuickCheckVEngine/Templates/GenCHERIStruct.hs).
The builder:

- Packs 16-bit and 32-bit instructions densely starting at `0x80000080`.
- Finds the initializer, three main-call placeholders, and structured
  subroutines; recovers additional-data base/count from marker-store setup.
- Retargets branches and calls, builds a rooted call forest, and substitutes
  width-preserving NOPs for unused calls.
- Writes an ELF32 little-endian RISC-V executable with symbols, code and
  exception-handler `PT_LOAD` segments, and `.addata_info`.

The exception handler is placed at `0x807f0000`. The builder can optionally
write `trace_NNN_call_tree.dot` with `--call-tree`, but `run_two_phase.sh`
does not request it, so no call-tree file is a default pipeline artifact.
Unlike normal Phase 1, any per-trace builder failure makes this batch fail.

## 4. Embed additional data into the ELFs

Both branches invoke
[`gen_addata.py`](./utils/scripts/gen_addata.py) before Phase-2 replay:

```text
python3 utils/scripts/gen_addata.py --elf-dir OUT/elfs
```

Input is `.addata_info`, an eight-byte little-endian pair of 32-bit values:
the eight-byte-aligned data base and entry count. For each ELF containing this
metadata, the script generates random 64-bit payloads with out-of-band tags
and updates the **same ELF** with:

| Section | Contents | Consumer |
|---|---|---|
| `.addata_info` | Base address and number of eight-byte entries | Sail and Kudu ELF loaders |
| `.addata_main` | Eight little-endian payload bytes per entry | Sail and Kudu data memory initialization |
| `.addata_tags` | One byte per entry, containing tag 0 or 1 | Sail and Kudu tag memory initialization |

These are non-loadable sections applied separately from `PT_LOAD` segments.
ELFs without metadata are left without an overlay. Old `trace_NNN.addata`
sidecars are removed; newly generated data lives in the ELF, ensuring both
simulators consume the same payloads and tags.

## 5. Phase 2: Sail ELF replay and RVFI decoding

[`run_phase2_sail.py`](./utils/scripts/run_phase2_sail.py) consumes every
`OUT/elfs/*.elf` and runs this command shape:

```text
SAIL OUT/elfs/trace_NNN.elf -v
  --trace-output OUT/results/trace_NNN_sail.log
  -l Q
  --rvfi-output OUT/rvfi_bin_phase2/trace_NNN_phase2.rvfi.bin
```

Here Q is `--phase2_instr_count`. Bare `-v` enables all Sail trace channels.
The ELF's embedded additional-data sections are loaded on replay; legacy
`.addata` sidecars are passed with `--addata` only if present.
`--skip-ibex` is a compatibility argument to the Python runner, not a second
RTL simulation: this step is Sail-only.

The runner has a 120-second timeout per ELF. Its current success test is a
nonempty verbose log; binary RVFI is best-effort, and individual replay
failures do not fail the batch if at least one replay succeeds.

The shell then decodes each binary using
[`rvfi_to_text.py`](./utils/scripts/rvfi_to_text.py):

```text
python3 utils/scripts/rvfi_to_text.py
  --input OUT/rvfi_bin_phase2/trace_NNN_phase2.rvfi.bin
  --output OUT/results/trace_NNN_phase2.rvfi --lenient
```

The current decoder schema is **93 bytes per packet**, with 72-bit data fields
that retain the capability tag in bit 64. `--lenient` discards a partial
trailing packet. Output is labeled text containing PC, instruction,
register/memory data, masks, and flags. Halt packets have a separate header
and are not parsed as comparable instruction packets by the final comparator.

Finally, `run_two_phase.sh` writes `OUT/SUMMARY.txt` with artifact counts.
Decode failures produce warnings and are not fatal at this shell stage;
downstream ELF selection requires the corresponding Sail RVFI text.

## 6. Select conflict-free ELFs on the host

After the container exits, the Python wrapper invokes
[`elf2dii_batch.py`](./utils/scripts/elf2dii_batch.py) with **no options**.

| Input / output | Default location | Meaning |
|---|---|---|
| Input ELFs | `OUT/elfs/trace*.elf` | Programs to consider for RTL simulation |
| Input reference | `OUT/results/trace_NNN_phase2.rvfi` | Phase-2 memory writes and executed PCs; other legacy locations are fallbacks |
| Output selection list | `OUT/elfs/elfs_no_conflict.list` | Repository-relative paths of accepted ELFs |
| Optional output, not enabled here | `OUT/elfs/trace_NNN.dii` | Generated only with `--gen_dii_files`, as `mem[X,0xADDR] -> 0xWORD` text |

**Despite the script name, the default flow does not generate `.dii` files.**
It filters ELFs and passes their paths onward.

The current implementation derives protected instruction-byte ranges from
Sail `pc_rdata` and `insn` and rejects a trace if an RVFI memory write overlaps
those ranges. It calculates ELF load ranges for classification, but the
active `protected_ranges` assignment uses executed PC ranges only, not every
ELF-loaded byte. Its warning wording still refers to ELF-loaded memory.

Conflicting tests are excluded, not simulated. Missing reference files or
processing errors fail the script. An empty selection list also fails the
Python wrapper, even when the filter itself returned zero.

## 7. Replay selected ELFs in Kudu RTL

### Local Verilator backend

The wrapper's `run_simulations()` runs
`KUDU/sim/verilator/obj_dir/Vtb_kudu_top` once per accepted ELF, with its working
directory set to `KUDU/sim/verilator`. A representative launch is:

```text
obj_dir/Vtb_kudu_top +TEST=trace_NNN
  +BINDIR=../../../../two_phase_output/elfs +RVFI_MAX=Q
  +INSTR_GNT_WMAX=<random> +INSTR_RESP_WMAX=<random>
  +DATA_GNT_WMAX=<random> +DATA_RESP_WMAX=<random>
  [+PMODE=0 for RV32]
```

The four WMAX values inject randomized memory-interface delays and are chosen
once per wrapper batch. `--phase2_instr_count` therefore sets both the Sail
instruction limit and the RTL RVFI packet limit; these are different counters.

In `DII_SIM` mode,
[`tb_kudu_top.sv`](./riscv-implementations/cheriot-kudu/sim/tb/tb_kudu_top.sv)
forms the ELF filename from `+BINDIR` and `+TEST`, then calls
`sparse_mem_init_elf()` in
[`sparse_mem.cpp`](./riscv-implementations/cheriot-kudu/sim/tb/sparse_mem.cpp).
This loads `PT_LOAD` bytes at physical addresses, zero-fills segment tails,
and applies embedded data/tag overlays. The older `.dii` loader call is
commented out.

The tracer writes `rvfi_kudu_core.log` and `trace_kudu_core.log` in the
simulation working directory. The wrapper requires both, then moves them to
`sim/verilator/results/trace_NNN.rvfi` and `trace_NNN.trace`.
It clears that result directory before the batch and removes stale fixed-name
logs before each test.

The local wrapper always launches `obj_dir/Vtb_kudu_top`, including RV32 mode.
Although `vericomp` also builds `obj_dir_rv32`, this entry flow selects RV32
compatibility using `+PMODE=0`, not by choosing that second executable.

### Remote VCS backend

With `--remote_vcs USER@HOST`, generation, Sail replay, decoding, and filtering
still run locally/containerized. Only RTL execution moves to the remote host:

| Step | Tool / script | Input | Output |
|---|---|---|---|
| Package | Host wrapper, `tar -czhf` | `KUDU/sim/run_dii/bin`, including current ELFs and `elfs_no_conflict.list` | `KUDU/sim/run_dii/bin.tar.gz`; `-h` dereferences the input-directory symlink |
| Transfer input | `cp` to shared directory | `bin.tar.gz` | `/mnt/svceng/riscdev/super/sim/run_dii/bin.tar.gz` |
| Launch | SSH, remote `zsh -lic`, `load_module_vcs`, `submit -i` | `run_dii_rvfi.py --rvfi_max Q`, plus `--rv32` for RV32 mode | Remote VCS test sweep |
| Simulate | [`run_dii_rvfi.py`](./riscv-implementations/cheriot-kudu/sim/run_dii/run_dii_rvfi.py), VCS `simv` | Extracted `bin.tar.gz`, selected ELF paths, RVFI limit and randomized WMAX values | Remote `results/trace_NNN.rvfi`, `results/trace_NNN.trace`, and `results.tar.gz` |
| Coverage | Remote runner, `urg` | Per-run VCS coverage and existing/design database | Accumulated `cov_kudu_cheriot.vdb` by default, retained remotely |
| Retrieve | Host `cp`, `tar -xzf` | Shared-directory `results.tar.gz` | Local `KUDU/sim/run_dii/results/*.rvfi` and `*.trace`, used for comparison |

The current host wrapper hardcodes the shared-directory path above and SSH
executable `/mnt/c/Windows/System32/OpenSSH/ssh.exe`. The remote command changes
directory to `~/riscdev/super/sim/run_dii`. This is shared-filesystem transfer,
not `scp`.

The wrapper requires an existing `sim/run_dii/bin` containing the current
selection list; it does not populate that directory itself. In the inspected
workspace, `bin` is a symlink to `../../../../two_phase_output/elfs/`.
Other workspaces need equivalent linkage or current copied inputs.

The submitted runner reuses prebuilt `simv`; the command does not pass
`--compile`. The optional top-level [`run_remote`](./run_remote) launcher
compiles VCS first and then calls `run_sim.sh` for several test configurations.
That launcher is upstream of, not an automatic step inside, `run_sim.sh`.
Remote runner behavior is described from the local Kudu source; the remote
deployment must contain matching scripts and simulator builds.

## 8. Compare RVFI and report the outer result

Comparison is implemented in `check_results()` and `compare_rvfi_prefix()`
inside
[`run_cheriot_kudu_rvfi.py`](./utils/scripts/run_cheriot_kudu_rvfi.py).
The standalone `compare_rvfi_text.py` is **not invoked** by this entry flow.

For every simulation `trace_NNN.rvfi`, the reference is
`OUT/results/trace_NNN_phase2.rvfi`. No separate `sail_results` copy is needed:
the old `prepare_sim_bin()` and `prepare_ref_trace()` calls are commented out.

The comparator:

- Requires at least `min(Q - 10, reference_packet_count - packet_slack)`
  simulation packets; the wrapper's default `packet_slack` is `200`.
- Compares the common parsed prefix until either file reaches EOF, rather than
  requiring identical total lengths.
- Compares `packet_num`, `trap`, `intr`, `pc_rdata`, `insn`, `rd`,
  `rd_wdata`, `mem_addr`, `mem_rmask`, `mem_wmask`, and `mem_wdata`.
  It does not compare `mem_rdata`, `pc_wdata`, source-register fields, `order`,
  or halt packets.
- Masks memory data according to byte enables and normalizes certain untagged
  capability encodings. If both packets trap, it ignores instruction and
  memory-field differences for that pair.
- Enables relaxed comparison by default. A first mismatch matching an ignore
  rule, such as unsupported CSR access or a CHERIoT AMO, conditionally passes
  that test and stops comparing the remainder of that trace. The exact rules
  are in `relaxed_compare_reason()`.

Missing files, insufficient packets, or an unignored mismatch fail the wrapper.
The final stdout line is either `PASS: ...` or `Conditional PASS: ...`.
`run_sim.sh` captures the wrapper status through its `tee` pipeline and checks
that final line. It stops immediately on failure; otherwise it counts full and
conditional passes and prints an outer-run summary.

The summary's "Verilog simulation cases" counter matches printed local
`Vtb_kudu_top +TEST=` commands; it does not count remote VCS test cases.
`OUT/SUMMARY.txt` describes generation/Sail artifacts only, not the Kudu
comparison verdict. That verdict is printed, not written to a dedicated report
file by this flow.

## Artifact map for one wrapper invocation

```text
two_phase_output/
  traces/
    trace_001.hex.txt             generator output, both Phase-1 modes
    trace_001.S                   Python fallback only
  elfs/
    trace_001.elf                 Phase-1 product, optionally augmented in place
    elfs_no_conflict.list         accepted ELF paths for RTL replay
  rvfi_bin_phase2/
    trace_001_phase2.rvfi.bin     Phase-2 Sail binary RVFI
  results/
    trace_001_sail.log            verbose Phase-2 Sail execution
    trace_001_phase2.rvfi         decoded comparison reference
  SUMMARY.txt                    generation / Sail artifact counts

riscv-implementations/cheriot-kudu/sim/
  verilator/
    obj_dir/Vtb_kudu_top          executable selected by the local wrapper
    obj_dir_rv32/Vtb_kudu_top     also built, not selected by this wrapper
    results/
      trace_001.rvfi             local Kudu RVFI to compare
      trace_001.trace            local Kudu execution trace
  run_dii/
    bin/                         remote-input directory or link to current ELFs
    bin.tar.gz                   packaged VCS inputs
    results.tar.gz               returned remote VCS outputs
    results/
      trace_001.rvfi             remote Kudu RVFI to compare
      trace_001.trace            remote Kudu execution trace
```

No `.dii`, `.addata`, or call-tree `.dot` file is a newly generated default
artifact of the `run_sim.sh` flow. The paths above describe expected products;
partial Sail failures and conflict filtering can reduce the actual test count.
