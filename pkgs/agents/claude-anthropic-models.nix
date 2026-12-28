# Claude model IDs extracted from the claude-code binary, as a JSON array: the short aliases
# Claude Code sends, which Anthropic's /v1/models omits. The count guard fails the build if
# extraction breaks. Consumer: hosts/rpi5/agents/aperture-sync.nix.
{
  runCommand,
  gnugrep,
  gnused,
  jq,
  claude-code,
}:

runCommand "claude-anthropic-models.json" { } ''
  ${gnugrep}/bin/grep -aoE '"claude-(opus|sonnet|haiku|fable|mythos)-[a-z0-9-]+"' \
    ${claude-code}/bin/.claude-wrapped \
    | ${gnused}/bin/sed 's/"//g; /-$/d' \
    | sort -u \
    | ${jq}/bin/jq -R . \
    | ${jq}/bin/jq -s 'if length < 5 then error("aperture-sync: only \(length) claude models extracted, expected >=5") else . end' \
    > $out
''
