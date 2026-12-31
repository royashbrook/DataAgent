# DataAgent capabilities

one public command: `Invoke-DataAgent -Config $cfg`, where `$cfg` is a hashtable or the path to a JSON settings file. call it from a job `.ps1` in PowerShell 7.4+. it changes to the calling script's directory, to the settings file's directory when given a path, or to `directory` when the config sets it, and stays there, including on failure. `-WhatIf` skips the entire run, including imports, secret resolution and cleanup.

## config and flow

`src` and `fmt` each take `{ adapter = 'name'; args = @{ ... } }`. `dst` takes one descriptor, a list, or nothing for format-only. `args` become the adapter's `Options` hashtable. keep secrets out of committed config and logs.

runtime values: any string that is exactly `env:NAME`, at any depth, is replaced with that environment variable when the run starts. an unset or empty one stops the run and the error names the variable. an object with exactly the keys `username` and `password` (after that replacement) becomes a PSCredential. the config names every variable, so the runner assumes none of its own. a settings file on disk is read, never rewritten, and a relative `directory` in it is relative to the file. arrays and script-supplied lists are both walked. objects other than hashtables and arrays, such as a PSCredential built by the caller, pass through unchanged. ANSI colour is kept to the screen for the run and the prior setting is restored after.

the runner loads Add-PrefixForLogging, optionally calls Clear-Files with `purgefiles` / `keepdays`, then runs source -> formatter -> destinations. no records means `No data available`, no file and no send. destinations run in order; a failure stops the job. ordinary output and `l` messages append to `yyyyMMdd.log` and the screen. terminating errors are logged and rethrown.

`filename_date_format`, when present, passes to Clear-Files `-FilenameDateFormat` during that same cleanup step. use `yyyyMMdd`, `yyyy-MM-dd` or `yyMMdd` for fixed-width day prefixes. short years mean `2000 + yy`. omission keeps filesystem LastWriteTime behavior. filename mode retains the cutoff day (local today minus keepdays), ignores a time suffix, and never falls back to mtime for an invalid filename date. purgefiles and keepdays still apply. invalid format/config stops the job before removal. Clear-Files owns this behavior, not a DataAgent parser or cache policy.

`filename_date_pattern`, when present, passes to Clear-Files `-FilenameDatePattern`. it requires the format and a regex with exactly named `date` capture (case-sensitive), for example `(?<date>[0-9]{8})` to match a day after a text prefix. no match, multiple matches, repeated captures or invalid dates keep the file. invalid/empty/null configuration and matching timeouts stop cleanup before any removal or source/destination call. leave the key out for the existing prefix behavior. see [Clear-Files](https://github.com/royashbrook/Clear-Files#dates-elsewhere-opt-in) for the full pattern contract.

`directory`, if present, is the path the run works in: its log, relative adapter paths and output all resolve there. give an absolute path; a relative one resolves against the caller's current location, not the job. leave it out and the run works in the calling script's directory. set it when another module wraps the runner and makes the call, since that module's own file would otherwise be the caller.

`sent`, if present, sends each row once. `{ key, path, keep_days }`: `key` is a column or a list of columns, and with no key the whole row is the key, so an edited row goes again. rows whose key a receipt already names are dropped after the source, and the log says how many. if none are left, that is `No data available`. a receipt is one csv line per key, written to `path` (default `sent`, in the job directory) as `yyyyMMddHHmmss.txt`, only after every destination returned. a failed send or a format-only run marks nothing. `keep_days` removes a receipt once the date in its name is older than that many days, and its rows can go again. without it, receipts are kept. a key column the source does not return stops the run, since it would make every row the same row. receipts are files, so a job that runs on fresh checkouts has to commit them back.

`sent.adapter`, if present, keeps that list in a store instead of receipt files: a built-in name or a `.ps1` path. `args` goes to it, `path` and `keep_days` do not apply. a run writes one record before it sends (`sending`) and marks the same record `sent` after every destination returned. more options, for a store only except `drop`:

- `drop`: columns removed after the key is read and before the formatter, for a key that must not be in the file. rows then reach the formatter as objects, not DataRows.
- `fields`: `{ name: column }`, extra values stored with each key, from its first row. `key` and `hash` are taken.
- `ignore`: columns left out of the hash. the hash is over all of a key's rows in any order, so a key whose content changed after it was sent is named in the log. it does not go again; leave `key` out for that.
- `filter: false`: read nothing and send every row, but still record it. use it for a resend, or while a list is being filled.
- `hold: false`: a send that failed anywhere, or a run that died in it, goes again on the next run, for every key the source still returns. the customer can get a file twice, and nobody has to settle a record. without it such keys are held until a person does, see below. it changes nothing with `filter: false`, except that the record says `failed`.
- `required: false`: a store that fails before the send does not stop the file. the run still fails after it. it needs `filter: false`, since a file that went unrecorded would go again. a run that fails with "the file was sent, but" did send, so do not rerun it blind. bad store settings end the same way here.

a record left on `sending` means nobody knows whether the file arrived, so its keys are held, unless `hold` is `false`. a destination that throws leaves it there, because an upload can finish and still throw. only a destination that knows nothing was sent marks it `failed`, and those keys go again whenever the source returns them: it sets `$_.Exception.Data['NothingSent'] = $true` before rethrowing. the sftp destination does that when it could not connect, the email destination when the error names the login address (a timeout names none, so it stays on `sending`). the latest record wins: a resend that `failed` goes next run even though an older record sent those keys. a `failed` one never frees a key an earlier record left on `sending`.

either one stays open until its keys go in a later run, even after the source stops returning them. while anything is open the rest still goes, and then the run fails and names the keys. a person closes a record by setting its status: `sent` if it arrived, `failed` if it did not, `settled` if its keys are not going to be sent. once a later record has all its keys the run sets `settled` itself. with `hold: false` there is nothing to close: the next run that gets through sends what the source still has, names the keys it no longer has in the log, sets the old record to `settled` and ends green. two runs of one job at once can both send, so queue them.

a store script gets `-Phase`, `-Record` and `-Options`. `read` returns earlier records oldest first, each with `status` and `rows` (`key`, `hash`): everything on `sending` or `failed`, and what was `sent` recently enough to matter, which is never less than everything `sent` after the oldest open record. any other phase is the status to save on the record: `sending` for a new one, a hashtable with `files` and `rows`, which gets its `id`, then `sent`, `failed`, or `settled` for one that `read` returned.

`file_format`, if present, is formatted with the run's current date and overrides `fmt.args.Path`. otherwise supply Path yourself. the configured filename goes to the formatter and destinations, not a FileInfo object. built-ins write directly and overwrite. use a dedicated job directory without overlapping workers.

## built-ins

owned options are the keys the adapter interprets itself. other arguments belong to the named helper, not a second DataAgent API. the table is checked against adapter files and direct option reads in CI; that does not prove helper behavior or every possible argument value.

| adapter | owned options | helper / pass-through |
|---|---|---|
| `src/sql` | none | `Invoke-Sqlcmd` |
| `src/csv` | none | `Import-Csv` |
| `src/cosmos` | `Endpoint`, `Key`, `Database`, `Container`, `Query` or `InputFile`, `Parameters`, `Days`, `Fresh`, `Formats`, `Map`, `Sort`, `Drop` | `Invoke-WebRequest` |
| `fmt/csv` | `Path`, `Encoding`, `StripQuotes` | `ConvertTo-Csv` |
| `fmt/xlsx` | `Path` | `Export-Excel` |
| `fmt/custom` | `Module`, `Path` | `ConvertTo-Custom` |
| `fmt/pdi` | `Path`, `Values`, `Key`, `Head`, `Type`, `H`, `D`, `I`, `Footer` | none |
| `fmt/x12-210` | `Path`, `Values`, `Key`, `Detail`, `Head`, `Invoice`, `Line`, `Close`, `Se`, `SeExtra`, `Tail`, `Control`, `Dates`, `Separator`, `Terminator`, `SeDetailCount` | none |
| `fmt/dtn` | `Path`, `Values`, `Head`, `Start`, `Open`, `Header`, `Detail`, `Line`, `Close`, `Tail` | none |
| `dst/email` | none | `Send-FileViaEmail` |
| `dst/sftp` | `connect`, `send`, `attempts`, `delay` | `New-SFTPSession`, `Set-SFTPItem` |
| `dst/ftp` | `Uri`, `Credential` | `FtpWebRequest` |
| `dst/ftps` | `Uri`, `Credential` | `FtpWebRequest` |
| `dst/http` | `uri`, `headers`, `nameheader`, `contenttype` | `Invoke-RestMethod` |
| `sent/cosmos` | `Endpoint`, `Database`, `Container`, `TenantId`, `ClientId`, `Blob`, `Feed`, `Days`, `Timeout` | `Invoke-WebRequest`, `Invoke-RestMethod` |

- **sql:** arguments pass to Invoke-Sqlcmd, including connection strings and authentication settings. DataTable results emit their rows; empty tables emit nothing. multiple result sets are flattened, not separate artifacts. use compatible schemas.
- **csv source:** arguments pass directly to Import-Csv. relative paths resolve in the job directory.
- **cosmos source:** a cosmos sql query over rest with the account key (Key, usually `env:`), no sdk needed. it needs PowerShell 7.5 (the rest of DataAgent runs on 7.4). Endpoint is the account url, Database and Container name the collection. the query is Query, or InputFile read from the job directory. Parameters is a hashtable of `@name` to value, and the source adds `@day` (AS_OF, or yesterday), with `@from` and `@to` the Days days (1 by default) ending with it, half open, when the query uses them. Fresh `{ Query, MaxAgeHours }` stops the run when the query's one value, a utc time, is older than that. every page is read and each record keeps its values as stored (an iso date stays a string). cosmos leaves a missing value out of a record, so every record gets every column any record has, empty when missing; write `?? ""` in the query to keep a column that no record has. then Formats `{ column: .net date format }` writes a column of stored dates, Map `{ column: { code: name } }` swaps a trimmed code for a name and keeps the code when it has none, Sort orders by columns, and Drop removes columns that were only there to sort on. the rest gateway serves no aggregates and no cross-partition order by, so sort here, not in the query.
- **cosmos sent list:** for a github actions job, PowerShell 7.5. it holds no key: the job's own github token is traded for an entra token for the app ClientId in TenantId, so the job needs `id-token: write` and the app a federated credential for it. Feed names the job and is the container's partition key, at `/feed`. Days, required, is how far back `read` looks for what was sent, further when an older record is still open; make it at least as long as the source's window. each run is one document, and each file is copied to Blob, a storage container url, before the document names it. the app needs to query and upsert in the cosmos container and to add blobs, nothing else. Timeout is in whole seconds, 60 by default and for anything under 1, so a service that takes the connection and never answers is an error and not a run that hangs. it limits each attempt, first until the answer starts and then each silence while it is read. it is not a limit on the whole run: a run makes several calls, and an error answer is tried up to 3 more times. a file that carries a login carries it into the copy too.
- **csv format:** Path is the output; Encoding defaults to utf8NoBOM. all remaining arguments pass to ConvertTo-Csv, including Delimiter, UseQuotes and NoHeader. StripQuotes removes *every* double quote, including data. unquoted modes can lose meaning with commas/newlines. source column order is retained.
- **xlsx:** all arguments pass to Export-Excel, including Path and layout options. an existing file at Path is replaced, never written into, so a shorter run leaves no rows from the last one. verify cells/layout, not ZIP hashes. AutoSize may need native support on non-Windows hosts.
- **custom format bridge:** Module is a path to a module exporting `ConvertTo-Custom($dt)`. the bridge passes a DataTable and saves returned text to Path as UTF-8 without BOM. this bridge is for existing text converters, not binary ZIP output.
- **invoice formats:** pdi writes H/D/I records; x12-210 writes an interchange with one transaction per invoice; dtn takes one object per invoice with nested Detail records. baseline templates ship in fmt/invoice/*.psd1. Values supplies company identifiers, addresses, terms and other constants. every template or field selector can be overridden by its listed option. substitutions support `{field}`, `{a.b}`, `{field,-15}` and `{field:0.00}`. Values wins over row fields. missing fields become empty, values are not escaped or truncated, and an alignment width is a minimum. these are configured layouts, not general CSV quoting or X12/DTN certification. prove the receiver's exact bytes before adoption. x12-210 defaults ISA ids to 15-wide, YYMMDD, a 9-digit interchange number and matching IEA; GS/GE use the same unpadded group number. ST/SE and segment counts are generated; SeExtra permits an explicit legacy count offset. the default control number is the extracted hour-of-year convention, not uniqueness across jobs or reruns. Values.now and Values.control can supply a filing time and number instead. dtn Values.dtn supplies user/pass/site for the file's login block; keep those values in env: variables, not committed config. its Header and Line are column templates, so a numeric precision variant needs no alternate formatter.
- **email:** one filename, one Send-FileViaEmail call with `file` supplied by the adapter. other arguments pass through, such as `cfg`, `contentType` and `bodyType`. `bodyType` (Html or Text) is the helper's: the file's text becomes the message body and nothing is attached. multiple filenames throw before sending, never fan out. use a filename in the job directory: the helper uses it as both path and attachment name. no multi-attachment API or new size policy is provided here.
- **http:** each file's text is POSTed to `uri` as the request body, one request per file. `headers` is a hashtable sent as is, so a key belongs in an `env:` value there. `nameheader`, when set, names a header that carries the file name. `contenttype` sets the request content type, otherwise Invoke-RestMethod chooses. a non-success status throws and stops the job; the response is written to the log. no retry, auth flow or multipart upload.
- **sftp:** connect is splatted to New-SFTPSession, send to Set-SFTPItem. the adapter supplies the session and local Path; the session closes even on failure. a connect that fails is tried again, up to `attempts` tries in all (3) `delay` seconds apart (60), and the last error is the one thrown. choose the intended host-key/overwrite policy. connection Force bypasses host-key validation; prefer verified trusted hosts.
- **ftp / ftps:** independent scripts. Uri is a remote directory (`ftp://host/path/`); Credential is a PSCredential or .NET NetworkCredential. uploads replace normally. FTPS uses explicit TLS, not implicit FTPS. plain FTP sends credentials and data unencrypted.

## custom adapters

### text frames and invoice variants

`fmt.Prepend` and `fmt.Append` are line templates outside `fmt.args`, so they do not leak into helper splats. the runner adds them after formatting and before any destination. this is text-only, using args.Encoding or utf8NoBOM; XLSX and ZIP paths refuse. custom binary outputs must not use framing. no framing keys means no extra file read/write.

frames support the same substitutions as invoices, with fields from the first source row, `now` and `sum`. `fmt.Sum` maps a name to `{ Property: 'amount', UniqueBy: 'invoice_id' }`. `UniqueBy` is optional: supplied means take the first row of each group before summing, omitted means sum all rows. sums cast values to decimal like the extracted report. keep repeated invoice totals out of an all-row sum. for example Prepend `['run {now:f}', 'total {sum.total:0.00}']` and Sum `{ total: { Property: 'amount', UniqueBy: 'invoice_id' } }`. invoice args.Values.now can supply the filing clock for the invoice and its frame; JSON ISO date strings are accepted. other formats use the current clock, or a dated source field in a template.

pdi `Footer` is a line after each invoice, using that invoice's header fields. an empty H omits the header. an empty Type sends all detail rows through D. together these let a configured line-per-charge layout have one invoice total without a new formatter. defaults still select d/i and write H/D/I.

x12 template entries can stay strings or use `{ Text: ['N9*{ref}', 'L0*{qty}'], When: { Field: 'kind', Is: 'A', Not: true } }`. Is compares strings case-insensitively. without Is, a nonempty value matches. Not negates the test. conditions read the row; skipped segments do not count toward SE. Separator replaces literal `*` in templates before substitutions, never stars in data values. Terminator is appended to each emitted X12 segment. use outer text frames for non-X12 front matter.

x12 Control is a template: omit it for the existing hour-of-year scheme, use `1{now:yyMMdd}00` for a date scheme or `{now:yy}{day:000}{now:HHmm}` for day-of-year and time. Values.control still overrides the result. Dates maps names to day offsets, for example `{ due: 7 }` then `{dates.due:yyyyMMdd}`. the filing clock drives all derived values. existing Se and Tail templates already handle padded counts and fixed GE fields. SeExtra adds a legacy count offset. optional SeDetailCount replaces the counted detail-segment total with that fixed number per detail row; it is an explicit legacy receiver quirk, not the default or a standards claim.

invoice groups keep their first-seen order, and each invoice's details keep their input order. the source owns any sorting. pdi no longer sorts invoices by key or moves D records before I records. grouping still puts an invoice's rows together if the source interleaves invoice keys.

pdi and x12-210 allow one header per key. rows under one key must agree on every header field: pdi's `Head` fields, and for x12-210 every column not matched by `Detail`, used by a template or not. a key with two headers fails the run before the file is written, naming the key and the fields that differ, so nothing is sent. before 0.12.1 that input wrote the invoice once per header, each copy with every line. fix the query, or list a varying line-level column in `Detail`. keys match without regard to case.

invoice substitutions without a format preserve PowerShell's string interpolation, including dates and numbers. alignment pads that string. an explicit `:format` instead formats the original typed value using .NET's current-culture formatting.

set `adapter` to a `.ps1` path, relative to the job directory or absolute. no registration or core edit. each script receives `-Data` and `-Options`:

- source: return records on the success stream. keep progress off that stream.
- formatter: write Options.Path. a custom script can write a ZIP or a list of paths; it must produce every configured output and throw on failure.
- destination: Data is the configured filename string or strings. every destination receives all of them; built-in email still accepts only one.

adapters must not change location. the runner moves PowerShell's location, not the process working directory, so a relative path handed to .NET (`[IO.File]::ReadAllBytes` and the like) reads from the process directory instead of the job; resolve it first (`Resolve-Path`, or `Join-Path (Get-Location)`) or use a full path. config selects executable code and is trusted like the job script itself. these scripts are internal, not independently exported commands or modules.

## dependencies and limits

the runner does not install dependencies. every helper is imported at a pinned version, the one the tests ran against: Add-PrefixForLogging 1.0.0.3, Clear-Files 1.2.0.0, SqlServer 22.4.5.1, Send-FileViaEmail 2.1.0.0, ImportExcel 7.8.10, Posh-SSH 4.0.0. install exactly those versions on the runner, only for the helpers the job uses; a newer install beside them changes nothing, a missing pinned version stops the run.

no cache beyond `sent` receipts, no acknowledgment tracking, retry engine, scheduler or conditional routing. a receipt means a destination returned, not that the receiver processed the file. cleanup remains Clear-Files behavior; choose deliberate patterns in a dedicated output directory. provider limits still apply. before adopting a feed, prove its output/layout, runner identity, dependencies, cleanup and scoped delivery behavior. this brief is not a live-provider test.

0.4 replaces the old Pipeline/Extract/Transform/Deliver API with Config and src/fmt/dst. installation does not migrate jobs. optional synthetic exercises are in DataAgent.Test, not production mock modes.

read this installed file without importing or running the module:

```powershell
$module = Get-Module DataAgent -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1
Get-Content (Join-Path $module.ModuleBase CAPABILITIES.md) -Raw
```
