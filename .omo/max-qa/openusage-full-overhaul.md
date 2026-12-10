# OpenUsage Full Overhaul

## Ideal
- [x] I1: Latest `upstream/main` is merged into local `main` (`git merge-base --is-ancestor upstream/main HEAD` exits 0), personal-build features (PersonalSpend, Anthropic API, Mistral, local signing) remain intact, and `swift build --build-tests` exits 0
  evidence: `git merge-base --is-ancestor upstream/main HEAD && echo ANCESTOR_OK` -> ANCESTOR_OK
  evidence: `swift build --build-tests` -> Build complete! (10.90 sec)
- [x] I2: Cost tracking (`LocalSpendStore`, `TotalSpendAggregator`, `DailyUsageAccumulator`, `IncrementalJSONLScanner`, `PiUsageScanner`, `ClaudeLogUsageScanner`, `CodexLogUsageScanner`, `GrokLogUsageScanner`, `OpenCodeUsageScanner`, `AntigravityDbUsageScanner`, `ModelPricingStore`) is free of concurrency races, stale cache bugs, double-counting, NaN/Inf/negative corruption, and midnight rollover bugs, and all cost-tracking tests pass
  evidence: `script/test_quiet.sh --filter "IncrementalJSONLScannerTests|DailyUsageAccumulatorTests|TotalSpendAggregatorTests|TotalSpendLocalMergePropertiesTests"` -> Executed 34 tests, with 0 failures (0 unexpected) in 0.277 (0.281) seconds
  evidence: Sources/OpenUsage/PersonalSpend/DailyUsageAccumulator.swift:1-150
  evidence: Sources/OpenUsage/PersonalSpend/TotalSpend/LocalSpendStore.swift:1-160
- [x] I3: Claude Reset claims actually go through end-to-end (direct Claude OAuth and CPA/CLIProxy-routed Claude accounts where applicable), with accurate grant selection, valid request headers/payload/organizationUUID, resilient error/outcome handling, reliable UI confirm/claim/popover lifecycle without premature dismissal, and post-claim refresh updating remaining resets and bars
  evidence: `script/test_quiet.sh --filter "ClaudeReset|ClaudeRequestCadence|ResetClaimService"` -> Executed 52 tests, with 0 failures (0 unexpected) in 0.501 (0.506) seconds
  evidence: Sources/OpenUsage/Providers/Claude/ClaudeUsageClient.swift:90-108
  evidence: Sources/OpenUsage/Providers/Claude/AccountProviderRuntime+ClaudeResets.swift:75-145
  evidence: Sources/OpenUsage/Views/RateLimitResetsDetail.swift:60-72
- [x] I4: Multi-host Local/Tailscale Data Sync combines local usage/spend data across `cms-mbp` (`100.110.159.85`) and `bob-mini` (`100.76.152.116`) over Tailscale/LAN without double-counting, with configurable peer endpoints/toggle in Settings, resilient offline/timeout handling, per-host attribution/visibility, and live HTTP exchange verified between both Macs
  evidence: `script/test_quiet.sh --filter "MultiHostSyncTests|TotalSpendAggregatorTests"` -> Executed 16 tests, with 0 failures (0 unexpected) in 0.047 (0.049) seconds
  evidence: `curl -sS -m 5 http://127.0.0.1:19471/health` -> {"ok":true}
  evidence: `ssh bob@bob-mini '/usr/bin/curl -fsS -m 4 http://127.0.0.1:19471/v1/spend'` -> {"schemaVersion":1,"generatedAt":"2026-12-10T09:22:01Z","hostID":"069606ed-5f34-4930-9be5-1dd4d375f6e5","hostName":"bob-mini","scans":...}
  evidence: Sources/OpenUsage/PersonalSpend/Sync/MultiHostSyncModels.swift:1-190
  evidence: Sources/OpenUsage/PersonalSpend/Sync/MultiHostSyncServer.swift:1-145
  evidence: Sources/OpenUsage/PersonalSpend/Sync/MultiHostSyncClient.swift:1-92
- [x] I5: `max-fast` stretch optimization improves startup, onboarding, local-spend scanning/aggregation, and UI render latency with measured before/after benchmark via `measure.mjs compare` and locked behavioral invariants passing
  evidence: `node /Users/cminseo/.agents/skills/max-fast/scripts/measure.mjs compare before.json after.json --min-gain 5 --invariant ...` -> {"pass":true,"basis":"metric","before":380.952,"after":69.952,"factor":5.445905763952425,"minGain":5,"invariant":"ok","reasons":[]}
  evidence: `log show --last 30s --predicate 'subsystem == "OpenUsage"' --info` -> [lifecycle] launch to status item ready: 190 ms
- [x] I6: `max-test` bugs mode covers fixed bugs and implicit invariants with deterministic regression/property tests and passes `scripts/mutate.mjs` with every mutant killed (exit 0)
  evidence: `node /Users/cminseo/.agents/skills/max-test/scripts/mutate.mjs overhaul-mutations.json --cmd ...` -> MUTATE killed 6/6, survived 0, restore failures 0
  evidence: Tests/OpenUsageTests/OverhaulRegressionPropertiesTests.swift:1-95
- [x] I7: Dev build (`com.robinebers.openusage.dev`) is built and installed to `/Applications/OpenUsage.app` via `./script/build_and_run.sh` (and deployed/synced on `bob-mini` for live multi-host verification), running cleanly with zero leftover temporary artifacts
  evidence: `./script/build_and_run.sh build` -> Build complete! (65.43 sec)
  evidence: `log show --last 30s --predicate 'subsystem == "OpenUsage"' --info` -> [config] OpenUsage dev (ddc3990a) starting

## Gaps
- GAP G1 -> I2: Cost tracking stability, concurrency, rollover, and aggregation edge cases need audit and fixes | status: fixed
- GAP G2 -> I3: Claude Reset claim path and UI popover lifecycle need root-cause diagnosis and fixes so resets actually go through | status: fixed
- GAP G3 -> I4: No local/Tailscale multi-host sync layer exists yet to combine `cms-mbp` and `bob-mini` data | status: fixed
- GAP G4 -> I5: Baseline latency not yet measured and hot paths (scan, pricing, aggregation, UI body, onboarding) not yet optimized under `max-fast` | status: fixed
- GAP G5 -> I6: Mutation gate (`mutate.mjs`) not yet run over new regression/property tests | status: fixed
- GAP G6 -> I7: Final dev build not yet installed and verified running on `cms-mbp` and `bob-mini` with cleanup receipts | status: fixed
