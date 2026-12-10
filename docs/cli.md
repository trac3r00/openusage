# Command line

`openusage` prints the usage the app last fetched, as JSON, and exits. It never refreshes, signs in,
reads a credential, or launches the app. The app fetches most accounts every 5 minutes.
[Antigravity](providers.md#antigravity) updates at sign-in and on manual [refresh](refreshing.md).

```sh
openusage                                 # every account as openusage.limits.v2 JSON
openusage codex                           # every ChatGPT account (the provider id stays codex)
openusage codex@1a2b3c4d                  # one account, by its id
openusage claude --format summary         # compact token-efficient summary for agents
openusage claude --best --resource weekly # rank Claude accounts by weekly headroom remaining
openusage --accounts --errors json        # list configured accounts with JSON errors on stderr
openusage --schema                        # print machine-readable CLI schema and resource keys
```

- The positional argument is an account id (the `providers` key in the output) or a provider kind from the
  [Resources](#resources) table. Anything else is an error with available kinds and accounts hinted on stderr.
- `--help` and `--version` print and exit.
- `--force` from 0.7.x is accepted and does nothing. The command says so on stderr (unless `--quiet` is set).

## Modes and options

| Option | Effect |
| --- | --- |
| `--accounts` | List every configured account and whether it has a fresh or stale snapshot (`openusage.accounts.v1`). Exits `0` even before any account is fetched. |
| `--best` | Rank matching accounts by remaining headroom (`openusage.best.v1`): fresh accounts first, then lowest max utilization, then soonest bottleneck reset, then saved order. |
| `--schema` | Print machine-readable CLI metadata (`openusage.schema.v1`): schemas, formats, exit codes, options, and every provider kind's resource keys. |
| `-f, --format <fmt>` | Output format: `json` (default), `pretty`, `ndjson` (one JSON object per resource/row), `tsv`, or `summary` (compact low-token text). |
| `-r, --resource <keys>` | Include only the named resource keys (repeatable or comma-separated). |
| `--fresh-only` | Exclude accounts whose cached snapshot is stale. |
| `--available-only` | Exclude exhausted resources (100% used or 0 remaining). |
| `--check-fresh` | Exit `3` if any returned snapshot is stale (stdout still prints first). |
| `--errors <fmt>` | Error format on stderr: `text` (default) or `json` (`openusage.error.v1`, or set `OPENUSAGE_ERROR_FORMAT=json`). |
| `--bundle-id <id>` | Override the macOS defaults suite to read (or set `OPENUSAGE_BUNDLE_ID`). |
| `-q, --quiet` | Suppress non-fatal notices on stderr (such as `--force`). |

## Install on `PATH`

- **Settings → Advanced → Command Line → Install…** asks for an administrator password, then links
  `/usr/local/bin/openusage` to the helper inside OpenUsage. App updates update the command too.
- Install replaces a link left by another copy of OpenUsage, such as the one 0.7.x installed.
- **Uninstall** removes the link. A file at that path that OpenUsage didn't install is left alone, and
  the setting reads **Unavailable**.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Printed (including when filters like `--fresh-only` or `--available-only` exclude all fetched accounts, or for `--accounts` / `--schema`). |
| 2 | Invalid arguments, or a provider argument that names no account. |
| 3 | One or more returned snapshots are stale (only with `--check-fresh`). |
| 4 | Nothing fetched yet for the named accounts. Open OpenUsage and add or refresh an account. The empty envelope still prints. Also returned when the app's settings can't be opened. |

## Output

```json
{
  "schema": "openusage.limits.v2",
  "generatedAt": "2026-07-13T01:40:00.000Z",
  "providers": {
    "codex@1a2b3c4d": {
      "displayName": "ChatGPT · Work",
      "plan": "Pro 200",
      "fetchedAt": "2026-07-13T01:39:30.000Z",
      "expiresAt": "2026-07-13T01:49:30.000Z",
      "stale": false,
      "resources": {
        "session": {
          "kind": "consumption",
          "unit": "percent",
          "used": 42,
          "limit": 100,
          "remaining": 58,
          "utilization": 0.42,
          "resetsAt": "2026-07-13T06:00:00.000Z",
          "windowSeconds": 18000
        },
        "credits": {
          "kind": "balance",
          "unit": "credits",
          "available": 821
        }
      }
    }
  }
}
```

| Field | Meaning |
| --- | --- |
| `generatedAt` | When the command ran. |
| `providers` | One entry per account, keyed by account id. An account not fetched yet, or for a provider this version lacks, has no entry. |
| `displayName` | The provider's name, then the account's name when it has its own. A default name such as `OpenRouter Account` is in English, whatever the app's language. |
| `plan` | The plan the provider reports. |
| `fetchedAt` | When the app last fetched the account successfully. |
| `expiresAt` | 10 minutes after `fetchedAt`, two refresh intervals. |
| `stale` | `expiresAt` has passed. For Antigravity, refresh manually to update the reading. |

Each resource is one value with a `unit`:

- `kind` is `consumption` (`used`) or `balance` (`available`).
- Bounded consumption adds `limit`, `remaining`, and a 0–1 `utilization`.
- `resetsAt`, `windowSeconds`, and `expiresAt` (a list of instants for a balance of resets) appear
  only when the provider supplies them.
- A resource with no current value is left out, not shown as zero.
- `unit` follows the provider's live format. Grok Build `totalUsage` is `percent`, or `requests` on
  request-based Enterprise plans. Copilot `premiumCredits` is `percent` on paid plans, or a
  `credits` count on org-managed seats that only report personal usage. Claude `extraUsage` is the
  account's billing currency, such as `usd` or `eur`.

A failed refresh doesn't change the output. The app shows the failure, with its reason in the
account's right-click menu.

### Resources

| Provider | Kind | Resource keys |
| --- | --- | --- |
| Claude | `claude` | `session`, `weekly`, `sonnet`, `fable`, `extraUsage`, `rateLimitResets` |
| ChatGPT | `codex` | `session`, `weekly`, `spark`, `sparkWeekly`, `credits`, `rateLimitResets` |
| Grok Build | `cursor` | `totalUsage`, `grokBot`, `autoUsage`, `apiUsage`, `onDemand`, `requests`, `credits` |
| Amp | `amp` | `agentUsage`, `orbHours`, `free`, `credits` |
| Anthropic API | `anthropic-api` | — |
| Antigravity | `antigravity` | `geminiSession`, `geminiWeekly`, `argonWeekly`, `nonGeminiSession`, `nonGeminiWeekly` |
| Copilot | `copilot` | `premiumCredits`, `extraUsage`, `chat`, `completions` |
| Copilot organization | `copilot` | `orgCredits`, `orgSpend` |
| Devin | `devin` | `daily`, `weekly`, `extraUsageBalance` |
| Grok | `grok` | `weekly` |
| Mistral | `mistral` | `vibe`, `api` |
| Muse Code | `muse` | `session`, `weekly` |
| Ollama | `ollama` | `session`, `weekly`, `monthly`, `purchasedCredits` |
| OpenCode | `opencode` | `session`, `weekly`, `monthly` |
| OpenRouter | `openrouter` | `balance`, `keyLimit` |
| Z.ai | `zai` | `session`, `weekly`, `webSearches`, `rateLimitResets` |

- ChatGPT `credits` is `0` when the balance is empty, and absent when ChatGPT reports no balance.
- Charts, subtitles, badges, layout, and spend periods (such as OpenRouter's today, week, and month)
  aren't in the output.
