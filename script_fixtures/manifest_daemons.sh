# The daemons of a test project, for the acceptance scripts that let zap start
# some. Sourced, not run; needs $ZAP.
#
# Other people's daemons can run on the same machine. So nothing here signals
# a process that a search has found: a daemon is ended by the number in its
# own pid file.

running_daemons_in() {
  # running_daemons_in <project dir> — the numbers of all manifest daemons
  # that work in the project. To look, not to end them.
  local project_real pid
  project_real=$(cd "$1" && pwd -P)
  for pid in $(pgrep -f -- "__manifest-incremental-daemon" 2>/dev/null); do
    works_in "$pid" "$project_real" && echo "$pid"
  done
}

works_in() {
  # works_in <pid> <directory> — whether that is the process's directory.
  lsof -a -p "$1" -d cwd -Fn 2>/dev/null | grep -qxF -- "n$2"
}

project_daemons() {
  # project_daemons <project dir> — the numbers in the pid files of the
  # project's daemons. A killed daemon leaves its file, and its number may
  # belong to another process by now, so the process has to work in the
  # project.
  local project_real pid_file pid
  project_real=$(cd "$1" && pwd -P)
  for pid_file in "$project_real"/.zap-cache/daemon/*.pid; do
    [ -f "$pid_file" ] || continue
    pid=$(cat "$pid_file" 2>/dev/null)
    case "$pid" in
      "" | 0* | *[!0-9]*) continue ;;
    esac
    works_in "$pid" "$project_real" && echo "$pid"
  done
}

shutdown_project_daemons() {
  # shutdown_project_daemons <project dir> — asks every daemon of the project
  # to exit and waits (up to 10 s) for the processes to end.
  local project_dir=$1 attempt
  (cd "$project_dir" && "$ZAP" __manifest-incremental-daemon-shutdown-all >/dev/null 2>&1)
  for attempt in $(seq 1 100); do
    [ -z "$(running_daemons_in "$project_dir")" ] && return 0
    sleep 0.1
  done
  return 1
}

stop_project_daemons() {
  # stop_project_daemons <project dir> — shuts the project's daemons down and
  # kills any that did not exit (a failed run must not leave one running).
  local project_dir=$1 pid
  shutdown_project_daemons "$project_dir" && return 0
  for pid in $(project_daemons "$project_dir"); do
    kill -KILL "$pid" 2>/dev/null
  done
}
