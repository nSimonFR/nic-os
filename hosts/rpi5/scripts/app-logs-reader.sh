#!/usr/bin/env bash
# Runs as a user that reads the whole journal, for a caller that must not: argv comes one
# argument per line on stdin, and only the options below may reach journalctl.
# --grep runs after redact: before it, a caller could guess a hidden value bit by bit.
# No --output: json encodes some messages as byte arrays, which redact can't see.
read -ra units <<<"$APP_LOGS_UNITS"
mapfile -t args

usage() {
  echo "usage: app-logs <unit> [--since=T] [--until=T] [--grep=RE] [--lines=N] [--priority=P]"
  echo "units: ${units[*]}"
  exit 2
}

redact() {
  local x='[redacted]' name='(token|secret|passw(or)?d|api[_-]?key|credential|authorization|cookie|session_?id|signature)'
  sed -E \
    -e "s#\b(bearer|basic) +[a-z0-9._~+/=-]{8,}#\1 $x#Ig" \
    -e "s#(${name}[a-z0-9_-]*[\\\\\"']*\s*[:=]\s*[\\\\\"']*)[^][:space:]\"'\\\\&,;})[]{6,}#\1$x#Ig" \
    -e "s#([?&\#](key|code|sig|authsig|auth|slug|t)=)[^&[:space:]\"']+#\1$x#Ig" \
    -e "s#(://)[^/[:space:]@]+@#\1$x@#g" \
    -e "s#(/webhook/)[^/?[:space:]\"']+#\1$x#Ig" \
    -e "s#\bbot[0-9]{6,}:[a-z0-9_-]{20,}#bot$x#Ig" \
    -e "s#\beyJ[a-z0-9_-]{8,}\.[a-z0-9._-]+#$x#Ig" \
    -e "s#\b(sk-|gh[a-z]_|github_pat_|xox[a-z]-|glpat-|tskey-|AIza|AKIA)[a-z0-9_-]{8,}#$x#Ig" \
    -e "s#\b[0-9a-f]{48,}\b#$x#Ig"
}

unit=${args[0]-}
unit=${unit%.service}
[[ -n $unit && " ${units[*]} " == *" $unit "* && $unit != *" "* ]] || usage

opts=()
since=
lines=
pattern=
i=1
while ((i < ${#args[@]})); do
  arg=${args[i]}
  i=$((i + 1))
  if [[ $arg == --*=* ]]; then
    name=${arg%%=*} value=${arg#*=}
  elif [[ $arg == --no-pager ]]; then
    continue
  else
    ((i < ${#args[@]})) || usage
    name=$arg value=${args[i]}
    i=$((i + 1))
  fi
  case $name in
  -n | --lines)
    [[ $value =~ ^[0-9]{1,6}$ ]] || usage
    lines=$value
    ;;
  -S | --since) since=1 opts+=("--since=$value") ;;
  -U | --until) opts+=("--until=$value") ;;
  -p | --priority) opts+=("--priority=$value") ;;
  -g | --grep) pattern=$value ;;
  *) usage ;;
  esac
done
[[ -n $since || -n $lines ]] || lines=200
# With a pattern, the line count applies to the matches.
[[ -n $pattern || -z $lines ]] || opts+=("--lines=$lines")

journalctl --no-pager --quiet --output=short-iso --unit="$unit.service" "${opts[@]}" | redact |
  if [[ -n $pattern ]]; then
    { grep -iE -e "$pattern" || true; } | if [[ -n $lines ]]; then tail -n "$lines"; else cat; fi
  else
    cat
  fi
