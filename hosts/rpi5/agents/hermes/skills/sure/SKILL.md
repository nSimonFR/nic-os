---
name: sure
description: Query and tidy the user's finances in Sure (self-hosted personal finance, source of truth for accounts and transactions) — net worth, balances, spending, searching transactions, budgets, re-categorizing a transaction. Use for "how much did I spend on…", "what's my net worth", or fixing a transaction's category.
homepage: https://github.com/we-promise/sure
---

# Sure

Everything goes through Code Mode: `search` for `sure`, then call `codemode.sure_*`
(`get_income_statement` gives spending by category, already summed; `get_transactions`
filters by date, account, category, merchant, tag, amount; `update_transaction` edits one).

- Sure sleeps when idle: the first call can take a minute. Retry once.
- Compute with `amount_cents` (always positive) and `classification`; skip transfers in spending totals.
- `get_transactions` pages: loop `page` up to `total_pages`.
- Links for the user: `https://rpi5.gate-mintaka.ts.net/sure/…`, never the API URL.
- Writes only when asked. `tag_ids` replaces the whole list.
- Never: `import_bank_statement`, `chats` (paid AI), or deletes unless explicitly asked.
