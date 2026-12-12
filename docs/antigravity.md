# Google Antigravity in T3 Code

## nBookPro

Home Manager installs `agy` from the existing `llm-agents` pin. The package uses
Google's published CLI archive and links the executable at `~/.local/bin/agy`.
T3 Code v0.1.15 supports Antigravity 1.5.1 and later and requires 1.5.22 or later
to read quota limits. Update the Nix input to update the CLI. [T3 Code provider guide](https://github.com/pingdotgg/t3code/blob/v0.1.15/docs/user/providers-antigravity.md)

1. When active T3 turns have finished, open **Settings → Providers**, choose the
   local environment, and enable **Antigravity**. T3 discovers a compatible
   `agy` on PATH. If it cannot find Home Manager's binary, set **Binary path**
   to the absolute path to `~/.local/bin/agy`.
2. Select **Google account**, click **Sign in**, and finish browser sign-in with
   the personal Google account that holds the subscription. Refresh provider
   status once signed in to populate the model picker. T3 and a terminal
   `agy` use separate sign-ins.
3. Set **Usage access** to **Allow** for this instance. Check **Usage → Limits**
   for Gemini and Claude/GPT quota groups and their reset times.
   [T3 Code usage guide](https://github.com/pingdotgg/t3code/blob/v0.1.15/docs/user/usage.md)
4. Use **AI Credit Overages → Never** where Google exposes that control. If
   using the standalone CLI, set **Use AI Credits → Off** in `/config`.
   [Google plan controls](https://antigravity.google/docs/plans/)
   [CLI credit controls](https://antigravity.google/docs/cli/credits/)
5. Verify in a new T3 thread in an empty scratch workspace with a short prompt
   such as “Reply exactly ANTIGRAVITY_OK. Use no tools.” Then check the selected
   model, **Usage → Limits**, and the skills picker. Standalone CLI sign-in is
   optional. If signed in there too, `agy models` shows account entitlements
   and `agy usage` reports quota and reset times.
   [Google CLI quota guide](https://antigravity.google/docs/cli/commands/usage/)

## Subscription and models

In France, Google lists AI Plus, AI Pro, AI Ultra 5x, and AI Ultra 20x in its
plan comparison. **Google AI Ultra 20x** has the highest Antigravity agent
quota. Google describes 20x as a token-budget rate-limit multiplier against Pro.
Included Ultra limits refresh every five hours and have weekly caps. Google
publishes the multiplier and reset windows. Use the signed-in quota readout
for actual remaining allowances. [Google One France](https://one.google.com/intl/fr_fr/about/google-ai-plans/)
[Antigravity quota announcement](https://antigravity.google/blog/changes-to-antigravity-plans/)
[Antigravity pricing](https://antigravity.google/pricing/)

Google lists Gemini 4 Carbon, Gemini 4 Neon, Gemini 4 Hydrogen, Orchestrator
and partner models for Ultra. The signed-in provider determines which
models and options T3 can select. Gemini models draw from a shared Gemini
pool and partner models have separate allowances. Use the native Google
account option so the official `agy acp` runtime handles OAuth and billing.
[Google ACP guide](https://antigravity.google/docs/cli/acp/)
[Google Antigravity terms](https://antigravity.google/terms/)

## Skills and MCP

Home Manager links the reviewed entries in `home/antigravity.nix` into
`~/.gemini/config/skills`. T3 discovers these alongside workspace skills.
[Google skill paths](https://antigravity.google/docs/skills/)
[T3 Code provider guide](https://github.com/pingdotgg/t3code/blob/v0.1.15/docs/user/providers-antigravity.md)

The shared Aperture instance includes work and personal tools. Keep it out of
Antigravity's global MCP config. For an existing personal MCP server, review
its accessible tools and data before adding it in the personal workspace's
`.agents/mcp_config.json`. Use a scoped read-only server and keep credentials
in its existing runtime secret mechanism. Verify discovery in a fresh
Antigravity session with one read-only call.
[Google MCP guide](https://antigravity.google/docs/mcp/)

## Later on BEAST

1. Confirm the BEAST Home Manager imports and add `home/antigravity.nix` for
   that host. Build the matching x86_64-linux configuration before activation.
   The current package supports x86_64-linux and Apple Silicon.
2. On the BEAST T3 environment, verify `agy --version` and enable the native
   provider. Complete its separate **Google account** login. For a remote
   environment, set an absolute **Binary path** if the systemd service's PATH
   does not include `~/.local/bin`. T3 can ask for the temporary code or URL from
   Google's completion page. Enter it directly in T3.
3. Budget by Google account across surfaces and hosts. Google describes
   account subscription limits and the backend quota check. T3 may display
   the same Antigravity account once per environment. Compare the Gemini
   and partner allowance percentages and reset times on both hosts before
   and after one small prompt on BEAST to confirm how the account behaves.
   [Google quota guide](https://antigravity.google/docs/cli/commands/usage/)
   [T3 Code usage guide](https://github.com/pingdotgg/t3code/blob/v0.1.15/docs/user/usage.md)
