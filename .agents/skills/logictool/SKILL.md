---
name: logictool
description: Use logictool to find scripts behind a feature, refresh deprecated logic blocks, rename or split a feature, or export its graph. Apply when the user requests logictool or the project uses its local index for code navigation and prompt completion.
---

# Logictool

Run from the target project root or pass `--root <project>` consistently. Keep temporary files in that project's `temp/` directory. Use a private run directory when other agents are active.

## Start with the index

1. Run `logictool status --json`. Require a structured response with a state and revision. If the executable is missing or only prints its name, report that sync is pending. Use source files for independent work. Never fabricate results or edit `.logictool/index.bin` manually.
2. For `missing`, run `logictool init --json`. Reuse the enclosing Git worktree. Initialize Git at the project root only when there is no repository. Missing Git or an inaccessible worktree is a blocker for sync. Never stage or commit as part of maintenance.
3. For a new or `partial` index, use `logictool changes --json` to resume unreviewed paths. Prioritize the requested behavior. Inspect the code and save verified blocks using the workflow below.

## Locate behavior

Extract a few distinctive terms, for example `logictool search "inventory map" --limit 5 --json`. Terms are combined with AND. On a miss, try fewer terms or aliases, then inspect relevant source directly. Open promising IDs with `logictool show <id> --json`. Use `logictool related <path> --json` to find other blocks sharing a script. Check the actual source before editing.

**Pause on `deprecated`.** Check both warnings and individual hit statuses, including on direct lookups. Save the original query and filters. Refresh every affected block, including those outside the result page. Repeat the lookup from the first page. Resume the task only when the warning clears. If refresh fails, report the affected IDs and blocker.

## Refresh and finish every prompt

Run this procedure on a warning and again before the final response. Coordinate one final sync after delegated edits settle.

1. Run `logictool changes --json`. Follow all pages before writing or restart pagination after a write. If the index is ready and nothing changed, skip writes.
2. Collect affected IDs before replacing paths. Save each inspected file's exact `path` and `version` from discovery as one JSON object per line in `temp/inspected.jsonl`. Read the current scripts. For a deletion, inspect remaining references and look for a move.
3. Rewrite each affected block from the source. Describe one behavior, including its trigger, outcome, and important failure case. Include only verified project-relative script paths with forward slashes. Write complete records to `temp/blocks.jsonl`, one per line.

```json
{"id":"inventory.world-drop","feature":"Inventory","title":"Drop an item on the map","description":"Keep the item in the inventory if spawning it on the map fails.","keywords":["drop","map","spawn"],"scripts":["src/WorldDrop.cs"]}
```

4. Use the latest returned revision for each write. Replace the placeholders below with actual values. Use `remove` only for behavior that disappeared. Submit confirmed unchanged blocks too when a changed file requires a refresh receipt.

```sh
logictool upsert --file temp/blocks.jsonl --inspected temp/inspected.jsonl --if-revision <revision> --json
logictool remove <obsolete-id> --inspected temp/inspected.jsonl --if-revision <revision> --json
```

5. After all dependent writes succeed, run `logictool review --file temp/inspected.jsonl --if-revision <revision> --json`. Include inspected files that yielded no blocks. Never mark unread files reviewed.
6. Run `changes` again. Checkpoint only when no pending files remain and a checkpoint is needed, using `logictool checkpoint --if-revision <revision> --json`. On a revision or file conflict, reread affected data before retrying. If conflicts persist, leave work pending and report it.

## Rename and visualize

- Preserve IDs across script moves. Use `logictool rename <from> <to> --if-revision <revision>` for a single ID. Add `--scope namespace` only when every matching block should move. For a split, keep shared behavior under the original namespace and upsert distinct new behaviors.
- For a graph request, refresh the relevant blocks, then run `logictool debug --json`, optionally with `--feature <name>` or `--id <id>`. Return links to the PNG paths reported in `images`, including continuation pages.
