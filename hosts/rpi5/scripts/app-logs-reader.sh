#!/usr/bin/env bash
# Runs as a user that reads the whole journal, for a caller that must not: argv comes one
# argument per line on stdin, and only the options below may reach journalctl.
read -ra units <<<"$APP_LOGS_UNITS"
mapfile -t args

usage() {
  echo "usage: app-logs <unit> [--since=T] [--until=T] [--grep=RE] [--lines=N] [--priority=P] [--output=FMT]"
  echo "units: ${units[*]}"
  exit 2
}

unit=${args[0]-}
unit=${unit%.service}
[[ -n $unit && " ${units[*]} " == *" $unit "* && $unit != *" "* ]] || usage

opts=()
bounded=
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
  -n | --lines) name=--lines bounded=1 ;;
  -S | --since) name=--since bounded=1 ;;
  -U | --until) name=--until ;;
  -g | --grep) name=--grep ;;
  -p | --priority) name=--priority ;;
  -o | --output) name=--output ;;
  *) usage ;;
  esac
  opts+=("$name=$value")
done
[[ -n $bounded ]] || opts+=(--lines=200)

exec journalctl --no-pager --quiet --unit="$unit.service" "${opts[@]}"
