# DataAgent

the repeated part of a feed job: get data, format it, send it. use the tools you already use.

```powershell
Install-Module DataAgent -RequiredVersion 0.14.1 -Scope CurrentUser
```

## the job

```powershell
Import-Module DataAgent -RequiredVersion 0.14.1
Invoke-DataAgent "$PSScriptRoot/settings.json"
```

that is the whole job's `.ps1`. the run works in the settings file's folder. a secret stays out of the file: write `"env:NAME"` as the value and it is read from the environment when the run starts, and `{ "username": ..., "password": ... }` becomes a PSCredential. a script can still pass a hashtable instead of a path. [settings.json](examples/settings.json) and [job.ps1](examples/job.ps1) show SQL + CSV + email.

## start small

you don't need most of this. a job really only needs two things, where the rows come from and what file to write.

```json
{
  "src": { "adapter": "csv", "args": { "Path": "in.csv" } },
  "fmt": { "adapter": "csv", "args": { "Path": "out.csv" } }
}
```

that runs, with the logging helper (Add-PrefixForLogging) installed. you get `out.csv` and the day's log. the log is always written. add a `dst` and it sends the file. [settings.json](examples/settings.json) is just a query that gets mailed out as a csv.

the rest you add when you want it. leave `purgefiles` out and nothing is cleaned up. if you do set it, set `keepdays` with it, or it can remove every match. `file_format` gives you a dated file name. `dst` can be a list. `sent` skips rows it has already recorded.

the code works the same way. each adapter is one file under `src`, `fmt`, `dst` or `sent`, and a run only loads the ones your settings name. so if you only want to mail csv files, you can fork this and delete the adapters you don't use. keep `fmt/text/frame.ps1` and `fmt/invoice/template.ps1` if you use `fmt.Prepend` or `fmt.Append`, the runner loads those itself for them. then trim the rest to match, all together: `FileList` in the manifest, CAPABILITIES.md, the tests (pins and package too) and what CI installs.

## what it supports

read the [capability brief](DataAgent/CAPABILITIES.md) for the config contract, all thirteen built-in adapters, owned options versus helper pass-throughs, custom scripts, dependencies and limits. the same file ships in the gallery module, so an agent or person can inspect the installed contract without reading code or running a job.

the runner sets location to the settings file's folder, the calling script's directory, or the config's `directory` (for a module that wraps the runner), logs to screen and `yyyyMMdd.log`, cleans up when configured, then gets, formats and sends. empty results send nothing. `-WhatIf` skips the whole run. custom adapters need no core edit.

[invoice-settings.json](examples/invoice-settings.json) shows a format-only PDI job. its input uses the fields named in [the baseline templates](DataAgent/fmt/invoice/). settings supply constants through Values and override only the templates or selectors that differ. pdi and x12-210 take flat rows; dtn takes invoice objects with nested Detail arrays. prove a receiver's exact layout before adding a destination.

**0.4 is a breaking change from 0.3.** use `Invoke-DataAgent -Config` and src/fmt/dst. Pipeline/Extract/Transform/Deliver and provider/receipt helpers are removed. installation does not migrate jobs.

## test and adoption

optional `DataAgent.Test` exports Test-DataAgent: a synthetic CSV input through the real runner and formatter in a temporary directory. `-FixturePath` selects another synthetic fixture. no production mock mode.

from this checkout, use a **disposable job folder** for a configured preview:

```powershell
Test-DataAgent -Config ./settings.json
Test-DataAgent -Config ./settings.json -Target qa
```

the path or hashtable selects the real source, formatter and output name. logs and files are written as usual, including overwrites. no cleanup, sent filtering, receipts or configured destinations. this is not a sandbox: your source and formatter really run. if one of them is a script that sends something itself, like an email, a preview sends it too. use a read-only source and review custom scripts first.

`-Target` actually sends. it looks up one destination in the job folder's separate `test-targets.json`, for example `{"qa":{"adapter":"./capture.ps1","args":{}}}`. a missing name fails before the source runs. only put approved test routes there. leave live delivery secrets out of the test environment.

for a SQL preview, pass a day or an inclusive range:

```powershell
Test-DataAgent -Config ./settings.json -Day 20240229
Test-DataAgent -Config ./settings.json -Day 20261230 -Through 20261231
```

opt in with `"Variable": ["FromDay=auto", "UntilDay=auto"]` in `src.args` alongside any other SQL variables. with a day, every entry in `Variable` has to be plain text, so an `env:` one is refused. the query must use both: `$(FromDay)` is the first day and `$(UntilDay)` is the day **after** the last, both yyyyMMdd. the second example passes 20261230 and 20270101 in one call. filter from the first inclusive to the second exclusive. let the query choose its usual window when both are `auto`. no dates supplied means no variable changes.

this sets query inputs, not the clock, file names or live delivery. the runner cannot tell whether the query used the inputs. check date boundaries and the normal window before adopting a query.

from a checkout, add the repo and `testing` directory to PSModulePath. install the helper versions listed in `.github/workflows/test.yml`, then run:

```powershell
./tests/acceptance.ps1
./tests/pins.ps1
./tests/capabilities.ps1
./tests/package.ps1
```

acceptance uses real logging, cleanup, email formatting and XLSX helpers; SQL/SFTP/FTP/HTTP boundaries are replaced inside the test process. `bash tests/offline-macos.sh` additionally denies network access at the OS boundary, loopback too, so it leaves out the one test that needs a local socket. these are not live-provider tests.

the capability check compares adapter names and direct Options property reads (including CSV's local copy) with the brief. helper-owned splatted options stay the helper's contract; dynamically computed keys or new aliases need a corresponding check. the package check publishes to a temporary local repository, saves the package back and verifies the exact brief. neither check proves provider semantics.

before adopting a feed, prove output/layout, runner identity and dependencies, cleanup and scoped provider behavior. nothing here changes a live feed.

MIT. see [LICENSE](LICENSE).
