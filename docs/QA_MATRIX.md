# Product QA matrix

Updated 2026-12-19. Feature statuses/dependencies live in FEATURE_BACKLOG.md.
Evidence below qualifies stated scopes, not entire roadmap features.

| Area / IDs | Verified evidence | Remaining acceptance |
| --- | --- | --- |
| Baseline source | 96a918040a81daf0d9bcf4d63aff3d7d42d99a92; run47795430893 attempt2 success, actual logs/reports inspected | New implementation needs its own reviewed tests and relevant hosted qualification |
| Python / protocol | Hosted Linux1,140passed212.94s/six warnings; macOS backend60passed2.15s; nine protocol fixtures | Live media/account and platform matrix are separate |
| Native UI / U02,U06 | Hosted268passed147.46s; prior e2f72 Cocoa frames across Light/Dark/System and actual900×650,1180×820,1440×900/fullscreen1920×1080; no new visual layout in96a9180 | History clipping, placeholder/decorative icon contrast, redesign, actualQt6.7, hardware/accessibility certification |
| Swift frontend | Run 50522219189: hosted build, 104 Swift tests including actual Python worker interoperability, protocol fixture check, signed preview launch | Bundled media/codec outcome, real native transfers, and full product qualification remain separate |
| Companion / AU01–AU02 | JS10/no skips; frozen native protocol5cases; extension identity retained | Manual browser Incognito, consent/Keychain/readiness and real authorized transfer |
| Bundled tools / R03 | Provider1.3.1, Nodev24.22.0/Canvas PNG; nine synthetic offline media cases; Cocoa launch/clean shutdown | Real token generation, live downloads/torrents, supported OS/codec matrix |
| Queue / Q01–Q07,Q09,Q11 | Frozen100/800/1000/5000×2,18stages each; strict report validation; real track/label pixels; two owned workers, final0; independent SQL; bounded restart/clear | Long-run retention, production timer cost, remaining GUI gaps, process relaunch/live transfers/real Trash/cross-volume races |
| Archive / R04,R06 | Strict signatures, exact contents/symlinks/modes, extracted launch, retained backup, source unchanged | User installation/exFAT, durable updater recovery, Developer ID/notarisation |
| Library / V01–V02 | Run 50522219189: signed preview performed muted PCM playback and seek; verified History import and synthetic Library captures | Packaged MP4 codec/audio/subtitle/volume/fullscreen checks and manual visual review; captures alone do not prove usability |

The baseline, Python, Cocoa, archive, and queue rows above retain their
historical fallback evidence. See [Release readiness](RELEASE_READINESS.md)
for the tracked exact native and fallback commits and current release gaps.
| Auth/privacy / D01–D03,M02–M04,F01 | Deterministic policy/routing/storage tests only for their documented contracts | Site-scoped lifetimes/onboarding and user-participating private-site/Tor acceptance |

## Performance baseline, not a release pass

New scheduler checkpoint: focused72pass14.42s, Cocoa13pass3.03s and full local
1,030pass169.54s/5knownwarnings/no skips; JS10/protocol9/pipcheck pass.
Independent review no blocker. Exact380hosted qualification passed;
the table above advances only after subsequent exact-source qualification.
DISPATCH_CAPACITY.md records RED evidence, fixture diagnosis and paired timings.

Restart anchor checkpoint:23RED→56focused0.72s; Cocoa39pass13.86s; full local
1,055pass204.60s/five existing warnings/no skips; independent review no blocker.
JS10/protocol9/pipcheck pass. RESTART_DESTINATIONS.md documents repeated saved-job
and real-dialog coverage, unchanged cleanup scope and deliberate legacy behavior.
Exact-source b91/run42383941374 qualification passed all jobs.

Hidden History checkpoint:6RED/2pass→48focused4.57s; combined native178pass50.97s;
full local1,063pass153.09s/five existing warnings/no skips. Independent review
8pass/no blocker; JS10/protocol9/pipcheck pass. Exact b91hosted qualification passed.
HISTORY_DEFERRAL.md records narrow query/allocation improvements and limitations.

One-shot ownership checkpoint (B4): original8UI cases RED, plus stopped-task
callback failure RED;57focused/23Cocoa lifecycle tests passed. Expanded native
group201passed50.17s and full isolated suite1,074passed150.24s, five existing
deprecation warnings/no skips. Independent review11passed/no blocker; JS10,
protocol9 and pipcheck pass. EPHEMERAL_LIFECYCLE.md documents debugger traceback
roots separately from app ownership. Exact fc230/run42385548457 all jobs passed;
these object-lifetime assertions do not establish total RSS/leak acceptance.

B5 torrent marker lifecycle:4RED/6pass →74related/native10/independent10;
full isolated1,084passed156.41s/five existing warnings/no skips. B6 incremental
console delivery:13RED/37pass →65related/native65/independent50. Paired10k-buffer
delivery eliminated100full scans/1million inspected entries per100appends; final
text identical. EPHEMERAL_LIFECYCLE.md and CONSOLE_DELIVERY.md define limits.
B6 full isolated suite1,133passed156.73s/five existing warnings/no skips.
B5/B6 exact-source run42387405469 attempt1 passed all jobs. Swift25 included
two actual worker tests; all four actual frozen reports passed `validate_queue`.

Latest frozen5000 on96a9180: original max GUI gap2.025494s; extra collection gaps
3.131729/3.629871s; peak433.42MiB. At800,
original max.246795s and collection gaps.633176/.445170s. These include diagnostic
verification costs and are not controlled paired improvements or proof of leaks.
Keep the independent90s original/collection diagnostic budgets and all safety
assertions. Longitudinal profiling and real production timers remain P0 work.

Real download-hook synthetic probes and8×800 one-window ownership checks are
documented in PROGRESS_DELIVERY_OBSERVATIONS.md. No measured live-site claim,
coalescing implementation or broad leak acceptance follows. Q08 currently has a
proposed design, not implemented archive behavior or passing archive tests.

B7 visible History: allocation fix implemented, independent review issue
resolved; focused55passed5.33s/native55passed9.08s. Paired5,000-row callback median271.67→210.37ms,
cell replacements35,000→1. DB queries remain unchanged; no whole-freeze claim.
First sandboxed full run1,118passed/21failed due native process/Keychain access;
final approved full1,140passed180.57s/five existing warnings/no skips. JS10/protocol9/
pipcheck pass. Exact-source run47795430893 attempt2 passed all jobs; strict actual
four-size reports revalidated. Attempt1's unacquired package job was cancelled by
GitHub infrastructure, with no executed steps; unsuccessful-job retry passed.
No source/test/runner changes or hidden skips. Hosted Qt6.12.1 differs from local
6.11.2 and prior hosted6.12.0; cross-run timing is not a controlled comparison.
See HISTORY_CELL_REUSE.md for attribution, failure recovery and limitations.

B8 display-read follow-up:19initial RED cases; guarded complete-record projection
with legacy fallback, unchanged SQL/full-record API. New malformed-status fast-path
guard test fails under mutation. Focused82passed6.46s/native82passed7.68s; JS10,
protocol9 and pipcheck passed. Independent review no blocking issue, coverage
recommendation addressed. Full1,160passed155.27s/five existing warnings/no skips;
exact-source hosted qualification pending. Isolated paired
5000-row callbacks221.74→52.51ms median; fresh DB authority/selection preserved.
This is not a constant-time History model or full responsive-UI acceptance.

## Repeatable local checks

Use the repaired project `.venv`, isolated MORGAN_DATA_DIR/MORGAN_LOG_DIR/
MORGAN_CACHE_DIR and `PYTHONDONTWRITEBYTECODE=1`.

```sh
QT_QPA_PLATFORM=offscreen .venv/bin/python -B -m pytest -q -p no:cacheprovider
node --test companion/tests/core.test.mjs
.venv/bin/python -B scripts/check_backend_protocol.py
.venv/bin/python -B -m pip check
```

Own-window Cocoa tests use `QT_QPA_PLATFORM=cocoa`; no Accessibility automation
or personal data. Build/sign/archive checks run only on hosted macOS. New tests
must fail for their confirmed defect before the fix; timing observations do not
replace deterministic complexity/ownership/persistence assertions.
