# Sourced by ubuntu's interactive Bash startup.
if [[ $- == *i* && -t 0 && -t 1 ]]; then
  (
    umask 077
    state="$HOME/.local/state/wsl-dev-builder"
    mkdir -p -- "$state" || exit 1
    exec 9<"$state" || exit 1
    flock -n 9 || exit 0
    [[ ! -f "$state/onboarding-complete" ]] || exit 0
    /usr/local/bin/onboard-agent-distro || exit 1
    touch -- "$state/onboarding-complete"
  ) || printf '[onboard] Onboarding will retry in your next interactive shell.\n' >&2
fi
