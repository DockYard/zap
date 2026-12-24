# Sections of an acceptance script that run side by side, because most of the
# time each of them waits for its own builds. Sourced, not run; needs
# $scratch_dir, where each section gets a directory of its own.
#
# A section is a function. It runs in a subshell, reports with $fail, $output
# and $code (`report_failure`), and its output is shown when it is its turn.

section_names=()
# The numbers of the sections that nobody has waited for yet.
section_pids=()

start_section() {
  # start_section <function> — runs the function beside the others, but not
  # more than four at a time. It finds its directory in $section_dir.
  while [ "$(jobs -rp | grep -c .)" -ge 4 ]; do
    sleep 0.5
  done
  mkdir "$scratch_dir/$1"
  (
    section_dir="$scratch_dir/$1"
    fail=0
    output=""
    code=0
    "$1"
    exit "$fail"
  ) >"$scratch_dir/$1/output" 2>&1 &
  section_names+=("$1")
  section_pids+=("$!")
}

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
  fail=1
}

finish_sections() {
  # finish_sections — waits for all sections and shows what they have to say.
  # Succeeds when all of them have.
  local index failed_sections=0
  for index in "${!section_names[@]}"; do
    wait "${section_pids[$index]}" || failed_sections=$((failed_sections + 1))
    unset "section_pids[$index]"
    echo "== $((index + 1))) ${section_names[$index]//_/ } =="
    cat "$scratch_dir/${section_names[$index]}/output"
  done
  [ "$failed_sections" -eq 0 ]
}

stop_sections() {
  # stop_sections — ends the sections that still run, for the end of a script
  # that has not waited for them.
  local pid
  for pid in "${section_pids[@]+"${section_pids[@]}"}"; do
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
}
