#!/usr/bin/env bash

set -u

usage() {
  echo "Usage: $0 [-rv32] [--phase1_instr_count N] [--phase2_instr_count N]"
  echo "          [--phase1_no_sail]"
  echo "          [--remote_vcs USERNAME@HOST]"
  echo "          [--docker]"
  echo "          [--vcs [--cov] [--cov-dir DIR]]"
  echo "          [--test TEST_NAME] [--case_cnt N] [N]"
  echo "  -rv32                  Build and run in RV32 mode"
  echo "  --phase1_instr_count N Phase-1 generated instruction count (default: 1000)"
  echo "  --phase2_instr_count N Phase-2 Sail/Verilog instruction limit"
  echo "                         (default: phase1_instr_count)"
  echo "  --phase1_no_sail       Build Phase-1 ELFs with build_struct_elf.py"
  echo "                         using the strrandom template"
  echo "  --remote_vcs USERNAME@HOST"
  echo "                         Run Verilog simulation remotely with VCS"
  echo "  --docker              Run generation and Sail in Docker instead of locally"
  echo "                         Local tools: \${CHERIOT_TOOLS:-~/riscdev/cheriot_tools}"
  echo "  --vcs                 Use local VCS in cheriot-kudu/sim/run_dii"
  echo "  --cov                 Enable accumulative SystemVerilog/code coverage (VCS)"
  echo "  --cov-dir DIR         Persistent VCS database (default: run_dii/cov_testrig.vdb)"
  echo "  --test TEST_NAME       TestRIG template/test name (default: caprandom)"
  echo "  --case_cnt N           Number of test cases per wrapper run"
  echo "  N                      Number of wrapper runs (default: 1000)"
}

N=1000
ORIGINAL_ARGS=("$@")
N_SET=0
RV32=0
PHASE1_INSTR_COUNT=1000
PHASE2_INSTR_COUNT=""
PHASE1_NO_SAIL=0
REMOTE_VCS_TARGET=""
USE_DOCKER=0
USE_VCS=0
ENABLE_COV=0
COV_DIR=""
TEST_NAME="caprandom"
TEST_NAME_SET=0
CASE_CNT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -rv32)
      RV32=1
      shift
      ;;
    --phase1_instr_count)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a value" >&2; usage >&2; exit 2; }
      PHASE1_INSTR_COUNT="$2"
      shift 2
      ;;
    --phase2_instr_count)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a value" >&2; usage >&2; exit 2; }
      PHASE2_INSTR_COUNT="$2"
      shift 2
      ;;
    --phase1_no_sail|--phase1-no-sail)
      PHASE1_NO_SAIL=1
      shift
      ;;
    --remote_vcs|--remote-vcs)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires USERNAME@HOST" >&2; usage >&2; exit 2; }
      REMOTE_VCS_TARGET="$2"
      shift 2
      ;;
    --docker)
      USE_DOCKER=1
      shift
      ;;
    --vcs)
      USE_VCS=1
      shift
      ;;
    --cov)
      ENABLE_COV=1
      shift
      ;;
    --cov-dir)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a value" >&2; exit 2; }
      COV_DIR="$2"
      shift 2
      ;;
    --test)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a value" >&2; usage >&2; exit 2; }
      TEST_NAME="$2"
      TEST_NAME_SET=1
      shift 2
      ;;
    --case_cnt)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 requires a value" >&2; usage >&2; exit 2; }
      CASE_CNT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ "$N_SET" -eq 1 ]; then
        echo "ERROR: only one run count may be specified" >&2
        usage >&2
        exit 2
      fi
      N="$1"
      N_SET=1
      shift
      ;;
  esac
done

if [ "$USE_VCS" -eq 1 ] && [ -n "$REMOTE_VCS_TARGET" ]; then
  echo "ERROR: --vcs and --remote_vcs are mutually exclusive" >&2
  exit 2
fi
if [ "$ENABLE_COV" -eq 1 ] && [ "$USE_VCS" -eq 0 ]; then
  echo "ERROR: --cov requires --vcs" >&2
  exit 2
fi
if [ -n "$COV_DIR" ] && [ "$ENABLE_COV" -eq 0 ]; then
  echo "ERROR: --cov-dir requires --cov" >&2
  exit 2
fi

if [ "$PHASE1_NO_SAIL" -eq 1 ]; then
  if [ "$RV32" -eq 1 ]; then
    echo "ERROR: --phase1_no_sail requires CHERIoT mode" >&2
    exit 2
  fi
  if [ "$TEST_NAME_SET" -eq 0 ]; then
    TEST_NAME="strrandom"
  elif [ "$TEST_NAME" != "strrandom" ]; then
    echo "ERROR: --phase1_no_sail requires --test strrandom" >&2
    exit 2
  fi
fi

if [ -n "$REMOTE_VCS_TARGET" ] &&
   ! [[ "$REMOTE_VCS_TARGET" =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]]; then
  echo "ERROR: --remote_vcs requires USERNAME@HOST" >&2
  exit 2
fi

: "${PHASE2_INSTR_COUNT:=${PHASE1_INSTR_COUNT}}"

TOTAL_RUNS=0
STARTED_RUNS=0
PASS_RUNS=0
COND_PASS_RUNS=0
FAIL_RUNS=0

VERILOG_SIM_CASES=0
LAST_VERILOG_CASE=""
CURRENT_RUN=""

print_summary() {
  echo ""
  echo "============ run_sim.sh summary ============"
  echo "Total wrapper runs requested        : ${TOTAL_RUNS}"
  echo "Wrapper runs started                : ${STARTED_RUNS}"
  echo "Wrapper runs passed                 : ${PASS_RUNS}"
  echo "Wrapper runs conditionally passed   : ${COND_PASS_RUNS}"
  echo "Wrapper runs failed                 : ${FAIL_RUNS}"
  echo "Verilog simulation cases            : ${VERILOG_SIM_CASES}"

  if [ -n "${CURRENT_RUN}" ]; then
    echo "Last wrapper run                    : ${CURRENT_RUN}"
  fi

  #if [ -n "${LAST_VERILOG_CASE}" ]; then
  #  echo "Last Verilog sim case        : ${LAST_VERILOG_CASE}"
  #fi
}

trap print_summary EXIT

if ! [[ "$N" =~ ^[0-9]+$ ]]; then
  echo "ERROR: N must be a positive integer" >&2
  exit 2
fi

if [ "$N" -eq 0 ]; then
  echo "ERROR: N must be > 0" >&2
  exit 2
fi

for value_name in PHASE1_INSTR_COUNT PHASE2_INSTR_COUNT; do
  value="${!value_name}"
  if ! [[ "$value" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: ${value_name,,} must be a positive integer" >&2
    exit 2
  fi
done

if [ -n "$CASE_CNT" ] && ! [[ "$CASE_CNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: case_cnt must be a positive integer" >&2
  exit 2
fi

TOTAL_RUNS="${N}"

if [ "$USE_VCS" -eq 1 ] &&
   [ -z "${LSB_JOBID:-}${VOV_JOBID:-}" ]; then
  trap - EXIT
  exec submit -i bash "$0" "${ORIGINAL_ARGS[@]}"
fi

if [ "$USE_DOCKER" -eq 0 ]; then
  tools_activate="${CHERIOT_TOOLS:-$HOME/riscdev/cheriot_tools}/activate.sh"
  if [ ! -r "$tools_activate" ]; then
    echo "ERROR: local tool activation script not found: $tools_activate" >&2
    echo "Set CHERIOT_TOOLS to your tool installation or use --docker." >&2
    exit 1
  fi
  # shellcheck source=/dev/null
  source "$tools_activate" || exit $?
fi

echo "Test name: ${TEST_NAME}"
if [ -n "$REMOTE_VCS_TARGET" ]; then
  echo "===== using remote VCS simulation ====="
elif [ "$USE_VCS" -eq 1 ]; then
  echo "===== building VCS model ====="
  VCS_ARGS=(--vcs --compile-only)
  if [ "$ENABLE_COV" -eq 1 ]; then
    VCS_ARGS+=(--cov)
  fi
  python3 utils/scripts/run_cheriot_kudu_rvfi.py "${VCS_ARGS[@]}"
  build_rc=$?
  if [ "$build_rc" -ne 0 ]; then
    echo "ERROR: VCS build failed with code $build_rc" >&2
    exit "$build_rc"
  fi
else
  echo "===== building Verilator model ====="
  (
    cd riscv-implementations/cheriot-kudu/sim/verilator || exit 1

    ./vericomp -dii || exit $?
  )
  build_rc=$?

  if [ "$build_rc" -ne 0 ]; then
    echo "ERROR: Verilator build failed with code $build_rc" >&2
    exit "$build_rc"
  fi
fi

RUNNER_ARGS=()
if [ "$USE_VCS" -eq 1 ]; then
  RUNNER_ARGS+=(--vcs)
fi
if [ "$ENABLE_COV" -eq 1 ]; then
  RUNNER_ARGS+=(--cov)
fi
if [ -n "$COV_DIR" ]; then
  RUNNER_ARGS+=(--cov-dir "$COV_DIR")
fi
if [ "$USE_DOCKER" -eq 1 ]; then
  RUNNER_ARGS+=(--docker)
fi
if [ "$RV32" -eq 1 ]; then
  RUNNER_ARGS+=(--sail-mode rv32)
fi
RUNNER_ARGS+=(
  --phase1_instr_count "$PHASE1_INSTR_COUNT"
  --phase2_instr_count "$PHASE2_INSTR_COUNT"
)
if [ "$PHASE1_NO_SAIL" -eq 1 ]; then
  RUNNER_ARGS+=(--phase1_no_sail)
fi
if [ -n "$REMOTE_VCS_TARGET" ]; then
  RUNNER_ARGS+=(--remote_vcs "$REMOTE_VCS_TARGET")
fi
RUNNER_ARGS+=(--test "$TEST_NAME")
if [ -n "$CASE_CNT" ]; then
  RUNNER_ARGS+=(--case_cnt "$CASE_CNT")
fi

for ((i = 1; i <= N; i++)); do
  CURRENT_RUN="run ${i}"
  STARTED_RUNS=$((STARTED_RUNS + 1))

  echo "===== run $TEST_NAME $i / $N ====="

  tmp_log="$(mktemp)"
  python3 utils/scripts/run_cheriot_kudu_rvfi.py "${RUNNER_ARGS[@]}" 2>&1 | tee "$tmp_log"
  rc=${PIPESTATUS[0]}

  # Count Verilog simulation cases from the wrapper output.
  # Expected line format:
  #   Running verilog simulation for trace_001
  run_verilog_cases="$(grep -Ec '(Vtb_kudu_top|simv)[[:space:]]+\+TEST=' "$tmp_log" || true)"
  VERILOG_SIM_CASES=$((VERILOG_SIM_CASES + run_verilog_cases))

  last_case_line="$(grep -E '(Vtb_kudu_top|simv)[[:space:]]+\+TEST=' "$tmp_log" | tail -n 1 || true)"
  if [ -n "$last_case_line" ]; then
    LAST_VERILOG_CASE="${last_case_line#Running verilog simulation for }"
  fi

  last_line="$(tail -n 1 "$tmp_log")"
  rm -f "$tmp_log"

  if [ "$rc" -ne 0 ]; then
    FAIL_RUNS=$((FAIL_RUNS + 1))
    echo "STOP: run_cheriot_kudu_rvfi.py run $i exited with code $rc"
    exit "$rc"
  fi

  if [[ "$last_line" != PASS* && "$last_line" != "Conditional PASS"* ]]; then
    FAIL_RUNS=$((FAIL_RUNS + 1))
    echo "STOP: run $i last line did not start with PASS or Conditional PASS"
    echo "last line: $last_line"
    exit 1
  fi

  if [[ "$last_line" == "Conditional PASS"* ]]; then
    COND_PASS_RUNS=$((COND_PASS_RUNS + 1))
  else
    PASS_RUNS=$((PASS_RUNS + 1))
  fi
   
done

CURRENT_RUN=""

print_summary
trap - EXIT

echo "PASS: completed $N successful wrapper run(s)"
