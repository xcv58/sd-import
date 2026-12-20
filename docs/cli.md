# SD Card Import command-line guide

The Mac App Store edition includes a JSON command line for local tools and
agents. It uses the app's selected folders, import settings, duplicate
tracking, History, trial and lifetime unlock. It requires a logged-in macOS
desktop session.

## Set up

1. Open SD Card Import, finish setup, and choose your source and destinations.
2. Open **Settings → Advanced → Command-Line Access**. Choose **Copy CLI Command**
   and paste it into Terminal to see help. This works even with access off.
3. Choose **Read Only** to try the queries below. The shell function is a
   shortcut for repeated use. Adjust the path to match the copied command.

```sh
sdimport() {
    "/Applications/SD Card Import.app/Contents/MacOS/SD Card Import" --cli "$@"
}

sdimport help
sdimport access
sdimport permissions
sdimport history
```

The shell function lasts for this session. The app installs nothing into
your shell or PATH. The older Python utility and direct-download tools are
separate.

**Off** is the default. Only help and argument validation work locally.
Enabling access applies to **any local program that can invoke the signed
app**. There is no per-agent approval. **Full Access** allows copying to
approved destinations, cancellation and safe ejection without another
confirmation. Return to Off to block further commands. An accepted import can
continue in the app, where you can monitor or cancel it.

## JSON output

Terminal displays indented JSON. Pipes and redirected files receive one line
of compact JSON. Use either `--pretty` or `--compact` before the command or
after its arguments to override this behavior.

```sh
sdimport history --pretty > history.json
sdimport status --compact
sdimport status | jq .
```

The last example uses the optional external tool `jq`. Formatting changes
only whitespace. The JSON fields and exit codes stay the same.

TestFlight 1.4 (60) has the access setting under **General**. On that build,
use the shell function above without formatting flags and pipe to `jq .`
for indentation.

## Read Only

| Command | Result |
| --- | --- |
| `access` | Access mode, host process ID, StoreKit activity, trial, lifetime unlock and current import eligibility |
| `permissions` | Access to the current source and the destinations for the next preparation or active review |
| `scan` | Start a read-only inventory of the selected source |
| `history` | Up to 100 recent History entries with IDs, times, counts, status, retry eligibility and CLI origin |
| `status` | Current GUI phase, job, progress, active CLI operation and latest inventory or verification result |
| `status <jobID>` | A specific job in the recent History list |
| `review` | Summary of the current single-source preview, including copy count, bytes, skipped files and blockers |
| `verify <jobID>` | Compare recorded copies against the selected source using SHA-256 |

`scan` and `verify` return an `operationID`. Poll `status` and match
`inspection.operationID`. When `inspection.state` is `completed`, read
`inspection.counts`. Stop on `failed`, `cancelled`, a changed ID or a missing
result. The host keeps only the latest inspection in memory.

Inventory counts regular files by type. It skips hidden files, links and
ignored camera indexes. It does not create a review or write a history entry.
A review accounts for grouping, sidecars, exclusions, conflicts and duplicates.

Verification needs the original source and the recorded destinations to remain
accessible. Both `verify` and `retry` check the selected source path and reject
a different volume UUID when both IDs are available. Verification checks each
copied file, including individual files from an incomplete Insta360 recording.
Check all three counts, `verified`, `mismatched` and `unavailable`.
A completed check can still report problems. Verification compares the live
files and does not repair them or change History.

## Full Access

| Command | Action |
| --- | --- |
| `prepare` | Start the app's scan of the current single source and create a review |
| `import <planID>` | Consume a reviewed plan and start the normal copy pipeline |
| `cancel <operationID>` | Request cancellation of the matching CLI scan, verification or import |
| `retry <jobID>` | Rescan an eligible failed or cancelled job using the selected source for a fresh review |
| `eject <jobID>` | Request safe ejection for the current successful import when the app allows it |

To automate a copy, follow the same sequence as the app.

1. Check `permissions`, then run `prepare`. Save the returned `jobID`. Each new
   preparation uses the latest saved destinations and shoot settings. While
   destination edits are pending or failed to save, both destination checks
   for a new job return false and `prepare` and `retry` return `use_app`.
   Correct or revert the edits in Settings before trying again.
2. Poll `status` about once a second with a deadline. Wait for `busy` to become
   false. Continue only when `phase` is `review` for that job.
3. Run `review`. Check the job ID, file counts, bytes and `ready`. If nothing
   needs copying, stop. An unedited duplicate-only CLI review can be scanned again.
   Open the app to inspect filenames, resolve conflicts or adjust selections.
4. Check `canStartImport`. If StoreKit is busy, wait for `access` to settle.
   Start a trial, purchase or restore in the app if necessary.
5. Pass the exact `planID` returned by `review` to `import`. Each ID is good
   for one start and expires after five minutes. A changed draft, a different
   preview, changing access or quitting the app invalidates approval. If a
   reviewed source file changes, the app stops the import and requires a rescan.
   The app rechecks skipped originals before reporting success. If an
   original lens changes during a retry, History keeps the completed copies
   and the app requires a rescan.
6. Poll `status` until idle. Check the job ID, phase, and failed count. Use
   `status <jobID>` to check the saved result. Cancellation preserves completed
   copies and their counts. If you cancel a fresh CLI import during preparation,
   before copying begins, you can run `prepare` again. Use `retry` to resume
   an interrupted recording. While History loads, `history`, `status <jobID>`,
   `verify` and `retry` return `loading`. CLI imports carry a **CLI**
   label in History. Verify the copies before optionally requesting ejection.

For example, after examining the returned values, substitute your IDs.

```sh
sdimport prepare
sdimport status
sdimport review
sdimport import "$planID"
sdimport status
sdimport status "$jobID"
sdimport verify "$jobID"
sdimport status
```

The CLI supports one selected source. Use the app for Scan Both, pending
prompts, recovery that needs more folder access, or imports with portable
receipts enabled. CLI imports leave the source mounted even when automatic
ejection is enabled. No command selects arbitrary paths, changes access,
purchases products, deletes originals or formats media.

## Agent contract

Each invocation writes one JSON object on stdout with `version` set to `1`.
Exit 0 means a query succeeded or a request was accepted. Long operations
return `accepted: true` before they finish. Exit 2 means invalid arguments.
Exit 1 means an access, state or transport error. Inspect `error` for a
machine-readable code.

| Code | Next action |
| --- | --- |
| `disabled`, `read_only` | Ask the user to review Command-Line Access in Settings |
| `permission_required`, `source_changed`, `use_app` | Check the selected folders and pending work in the app |
| `busy`, `loading`, `store_busy` | Poll status, history or access with a bounded wait |
| `purchase_required` | Check trial or unlock status in the app |
| `no_review`, `plan_stale` | Inspect the current review and obtain a fresh plan ID |
| `operation_stale`, `cannot_eject` | Recheck the active operation or finished job |
| `job_not_found`, `no_copies` | Check recent History and recorded copied files |
| `host_mismatch` | Quit the other copy of SD Card Import and open the intended build |
| `timeout`, `unavailable`, `transport_error`, `untrusted_peer` | Check the signed installation and inspect current work before retrying |

When enabled, the CLI can launch the app on demand. It uses a local Unix
socket in the existing App Group. Both ends check the user and the peer's
code-signing requirement. The GUI handles all database, folder and StoreKit
operations. No network listener is installed. A lost reply can mean a command
already ran. Check status and history before issuing another mutation.
