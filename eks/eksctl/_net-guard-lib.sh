#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# _net-guard-lib.sh — Input guards for the inbound allowlists. Sourced, not run.
# Mirrors the validation in tf/ (variables.tf): non-empty, valid IPv4 CIDRs,
# and nothing that opens the world (0.0.0.0/0 or any prefix shorter than /8).
#
#   ng_validate_cidrs <LABEL> <comma-or-space-separated list> [--allow-empty]
#     Quotes and whitespace are stripped (EKS_PUBLIC_ACCESS_CIDRS is stored as
#     '"a/32","b/32"' for YAML). Exits 1 with a message on the first problem.
#
# Expects the caller to define error(); falls back to a plain message + exit 1.
# -----------------------------------------------------------------------------

_ng_fail() {
  if declare -F error >/dev/null; then error "$*"; else echo "[ERROR] $*" >&2; exit 1; fi
}

ng_validate_cidrs() {
  local label="$1" list="$2" allow_empty="${3:-}" cidr n=0
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
  local re="^${octet}\\.${octet}\\.${octet}\\.${octet}/([0-9]|[12][0-9]|3[0-2])$"

  list=$(printf '%s' "$list" | tr -d "\"' \t" | tr ',' '\n' | sed '/^$/d')
  while IFS= read -r cidr; do
    [[ -n "$cidr" ]] || continue
    n=$((n + 1))
    [[ "$cidr" =~ $re ]] || _ng_fail "${label}: '${cidr}' is not a valid IPv4 CIDR (expected a.b.c.d/nn)"
    local prefix="${cidr#*/}"
    (( prefix >= 8 )) || _ng_fail "${label}: '${cidr}' is too broad (prefix must be /8 or longer; 0.0.0.0/0 is never allowed)"
  done <<< "$list"

  if (( n == 0 )) && [[ "$allow_empty" != "--allow-empty" ]]; then
    _ng_fail "${label} is empty; refusing to continue with an open or unrestricted entry point"
  fi
}
