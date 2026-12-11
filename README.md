# postgresql-scripts

PowerShell scripts that build PostgreSQL extensions on Windows x64, so you can copy the finished DLLs to a server instead of building on it.

| Script                                 | Builds                                                                                              | For                        |
| -------------------------------------- | --------------------------------------------------------------------------------------------------- | -------------------------- |
| `build-pg-vector-vectorchord-pg19.ps1` | [pgvector](https://github.com/pgvector/pgvector) and [VectorChord](https://github.com/pgsty/vchord) | PostgreSQL 19, Windows x64 |

> **Status: v1.0.1.** All stages are verified on a Windows 11 VM (2 cores, 8 GB RAM): dependencies, both builds, packaging and the smoke test. The GitHub Actions workflow has run once on `windows-latest` (build, smoke test, provenance and release all succeeded).

All commands below are for **PowerShell** on Windows.

---

## 1. Requirements

- Windows 10 or 11, 64-bit
- Windows PowerShell 5.1 (built in) or PowerShell 7, **64-bit** (not the "(x86)" entry)
- Internet access
- `winget` (App Installer), which is included with current Windows 11. The script uses it to install missing tools
- At least 20 GB free on the drive used for the work folder (default `C:\bld`). The tool installs add roughly 10 to 12 GB more
- Recommended: 8 GB RAM or more (the VectorChord link step is memory hungry)
- A **PostgreSQL 19 folder with headers**: the Windows x64 binaries zip, extracted to `C:\pg19`. It must contain `bin\pg_config.exe`, `include\server\postgres.h` and `lib\postgres.lib`. The script does not download it

### What stage 2 installs (only when missing)

| Tool                                                 | winget package                           |
| ---------------------------------------------------- | ---------------------------------------- |
| Git                                                  | `Git.Git`                                |
| Visual Studio Build Tools 2022 with the C++ workload | `Microsoft.VisualStudio.2022.BuildTools` |
| LLVM (clang and libclang)                            | `LLVM.LLVM`                              |
| Rust (rustup, then the stable MSVC toolchain)        | `Rustlang.Rustup`                        |

Windows may show a permission prompt (UAC) for each installer. Accept it. Visual Studio Build Tools is a multi-GB download and can take 10 to 20 minutes. If Windows reports a pending restart afterwards, restart and run the script again.

The script never changes your PATH permanently. It loads the compiler environment (`vcvars64.bat`) into its own session, so you can start it from any PowerShell window.

---

## 2. Download the script

```powershell
mkdir C:\pgbuild -Force | Out-Null
cd C:\pgbuild
Invoke-WebRequest -UseBasicParsing `
  -Uri "https://raw.githubusercontent.com/rohitrhmn1/postgresql-scripts/refs/heads/main/build-pg-vector-vectorchord-pg19.ps1" `
  -OutFile .\build-pg-vector-vectorchord-pg19.ps1
```

Or clone the whole repo:

```powershell
git clone https://github.com/rohitrhmn1/postgresql-scripts.git C:\pgbuild\postgresql-scripts
cd C:\pgbuild\postgresql-scripts
```

Download again whenever the script is updated.

---

## 3. Run

Preview the progress display, including a command that fails on purpose:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -DemoUi
```

Normal run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1
```

If Windows blocks the file because it was downloaded from the internet:

```powershell
Unblock-File .\build-pg-vector-vectorchord-pg19.ps1
```

### Switches

| Switch       | Effect                                                                  |
| ------------ | ----------------------------------------------------------------------- |
| `-DemoUi`    | Show a short demo of the spinner and the failure output, then exit      |
| `-CheckOnly` | Report missing dependencies, but do not install anything                |
| `-Clean`     | Remove this script's earlier work and output folders first              |
| `-Ascii`     | Use plain ASCII symbols if the default ones render as broken characters |
| `-NoColor`   | Turn off colors                                                         |
| `-SkipTest`  | Skip the smoke test (the throw-away PostgreSQL cluster)                 |

Examples:

```powershell
# see what is missing without installing anything
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -CheckOnly

# start from a clean state
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -Clean

# plain symbols, no colors
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -Ascii -NoColor
```

---

## 4. Configuration

Edit the block at the top of the script:

| Variable                  | Default                                           | Meaning                                                                                         |
| ------------------------- | ------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `$POSTGRESQL_VERSION`     | `19`                                              | PostgreSQL major version (15 or newer)                                                          |
| `$PG_VECTOR_REPOSITORY`   | `https://github.com/pgvector/pgvector.git`        | pgvector source                                                                                 |
| `$PG_VECTOR_VERSION`      | `latest`                                          | `latest` or a tag such as `v0.8.7`                                                              |
| `$VECTORCHORD_REPOSITORY` | `https://github.com/pgsty/vchord.git`             | VectorChord source                                                                              |
| `$VECTORCHORD_LATEST_URL` | `https://github.com/pgsty/vchord/releases/latest` | Used to find the latest release                                                                 |
| `$VECTORCHORD_VERSION`    | `latest`                                          | `latest` or a tag such as `1.4.0`                                                               |
| `$POSTGRESQL_ROOT`        | `auto`                                            | Folder with `include\server`, `lib\postgres.lib` and `bin\pg_config.exe`, for example `C:\pg19` |
| `$OUTPUT_DIR`             | `.\build`                                         | Logs and packages. Relative paths are relative to the script                                    |
| `$WORK_DIR`               | `C:\bld`                                          | Clones and build output. Keep it short to avoid path-length errors                              |
| `$SMOKE_TEST_PORT`        | `54329`                                           | Spare port for the throwaway test server                                                        |
| `$MIN_FREE_DISK_GB`       | `20`                                              | Stop if the work drive has less free space                                                      |
| `$MIN_RAM_GB`             | `8`                                               | Warn below this amount of RAM                                                                   |

### Other PostgreSQL versions

Each version gets its own self-contained copy of the script. To make the PostgreSQL 18 version:

```powershell
Copy-Item .\build-pg-vector-vectorchord-pg19.ps1 .\build-pg-vector-vectorchord-pg18.ps1
```

Then open the copy and set `$POSTGRESQL_VERSION = 18`, and point `$POSTGRESQL_ROOT` at your PostgreSQL 18 folder.

---

## 5. Output

Everything goes under the output folder (`.\build` by default):

```
build\
  pg-vector-pg19.zip               pgvector, ready to extract into the PostgreSQL folder
  pg-vectorchord-pg19.zip          VectorChord, same layout
  pg19\
    pg-vector-pg19\                the files inside the first zip
    pg-vectorchord-pg19\           the files inside the second zip
    build-info.json                versions, commits, build profile, SHA-256 of the zips
    INSTALL-pg19.txt               copy-paste install steps for the real server
  logs\
    build-pg19-<timestamp>.log     main log
    <step>.log                     full output of each external command
```

Each zip holds `lib\*.dll` and `share\extension\*` (pgvector also adds `include\server\extension\vector`), so extracting it into the PostgreSQL folder puts every file in place. Each zip also carries the upstream license file at its root (`LICENSE-pgvector` and `LICENSE-vectorchord`; the names differ so the two zips don't overwrite each other).

A rerun reuses the VectorChord clone when it is unchanged at the same tag, so the compiled output is kept and a rerun skips most of the 10-minute build. `-Clean` forces a full rebuild.

The script never installs into your PostgreSQL. The smoke test runs on a throw-away copy of the PostgreSQL folder and a temporary cluster on port 54329, both deleted afterwards.

### Installing on the real server

The same steps are printed at the end of the run and saved in `build\pg19\INSTALL-pg19.txt`. The full guide, with download and verification steps, is in [`installation-instructions/pg19.md`](installation-instructions/pg19.md). Each PostgreSQL version gets its own file in that folder.

```powershell
# 1. Stop the PostgreSQL service first: the DLLs are locked while it runs
Stop-Service <your-postgresql-service-name>

# 2. Extract both zips into the PostgreSQL folder (the one holding bin, lib and share)
$PG = 'C:\Program Files\PostgreSQL\19\pgsql'      # change to your folder
Expand-Archive .\pg-vector-pg19.zip -DestinationPath $PG -Force
Expand-Archive .\pg-vectorchord-pg19.zip -DestinationPath $PG -Force
```

Start the service, then in psql as a superuser:

```sql
ALTER SYSTEM SET shared_preload_libraries = 'vchord';   -- keep any libraries already listed
-- restart the service once if you changed that setting

-- in each database that should use them
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS vchord CASCADE;

-- upgrading an existing install instead
ALTER EXTENSION vector UPDATE;
ALTER EXTENSION vchord UPDATE;
```

Check the VectorChord release notes before an upgrade: some releases call for rebuilding `vchordrq` indexes.

### Where to look when something fails

1. The console shows the last lines of the failing command and the path of its log.
2. Open the matching file in `build\logs`.

```powershell
# newest main log
Get-ChildItem .\build\logs\build-*.log | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content -Tail 50
```

---

## 6. Troubleshooting

| Symptom                                                              | Fix                                                                                                                                                  |
| -------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `running scripts is disabled on this system`                         | Use the `-ExecutionPolicy Bypass` form of the command shown above                                                                                    |
| `The file is blocked` / security warning                             | `Unblock-File .\build-pg-vector-vectorchord-pg19.ps1`                                                                                                |
| `This PowerShell is a 32-bit process`                                | Open "Windows PowerShell" or "PowerShell 7", not the "(x86)" entry                                                                                   |
| Broken or square characters instead of symbols                       | Run with `-Ascii`, or use Windows Terminal                                                                                                           |
| No spinner, only occasional progress lines                           | Output is redirected, or the script is not running in a normal console window. Run it directly in a PowerShell window                                |
| `Only N GB free on the work drive`                                   | Free space or set `$WORK_DIR` to a folder on a bigger drive                                                                                          |
| Path-length warning                                                  | Set `$WORK_DIR` to a short path such as `C:\bld`                                                                                                     |
| `winget is not available`                                            | Install "App Installer" from the Microsoft Store, or install the missing tool by hand                                                                |
| An installer was declined or never appeared                          | Run the script again and accept the UAC prompt. Check `build\logs\02-install-*.log`                                                                  |
| `Windows reports a pending restart`                                  | Restart the computer, then run the script again                                                                                                      |
| `The throw-away server did not start`                                | PostgreSQL will not run with administrator rights. The script starts it through `pg_ctl`, which handles this; check `build\logs\07-smoke-server.log` |
| VectorChord build fails with an out-of-memory error                  | Give the VM more RAM (8 GB is comfortable). The script already retries once with thin LTO                                                            |
| `A PostgreSQL 19 folder with headers and postgres.lib was not found` | Extract the PostgreSQL 19 Windows x64 binaries zip, copy the `pgsql` folder to `C:\pg19`, or set `$POSTGRESQL_ROOT`                                  |
| `The MSVC compiler (cl.exe) is not an x64 compiler`                  | Run from a normal 64-bit PowerShell window                                                                                                           |
| `The Windows SDK libraries (kernel32.lib) were not found`            | Add a "Windows 11 SDK" component in the Visual Studio Installer                                                                                      |

---

## 7. Roadmap

| Stage | Content                                                                                                                           | State                                       |
| ----- | --------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| 1     | Configuration, progress display, logging, preflight                                                                               | done                                        |
| 2     | Check and install dependencies (Git, Visual Studio Build Tools, LLVM, Rust), load the x64 environment, find the PostgreSQL folder | done, verified                              |
| 3     | Resolve the latest pgvector and VectorChord tags, check PostgreSQL support, install the matching `cargo-pgrx`                     | done, verified                              |
| 4     | Build pgvector (staged under `build\pg19`, nothing installed into PostgreSQL)                                                     | done, verified                              |
| 5     | Build VectorChord (retries with a lighter link profile if the first build fails)                                                  | done, verified (6 to 11 minutes on 2 cores) |
| 6     | Package two zips, smoke test on a throw-away cluster, summary and install commands                                                | done, verified                              |

---

## 8. Build with GitHub Actions

The workflow `.github/workflows/build-pg19.yml` runs the same script on a GitHub Windows runner and can publish the zips as a release.

1. Open the **Actions** tab, pick **Build pgvector and VectorChord (PostgreSQL 19)** and click **Run workflow**.
2. Untick **publish** for a test run. The zips and logs are attached to the run as artifacts.
3. Run it again with **publish** ticked to create a release named `pg19-pgvector-<version>-vchord-<version>`.

The workflow also records a build provenance attestation for both zips. To check a downloaded zip:

```powershell
gh attestation verify .\pg-vectorchord-pg19.zip --repo rohitrhmn1/postgresql-scripts
```

The attestation shows the files came from this workflow run. It does not make the unsigned DLLs trusted by Windows, so SmartScreen or Defender can still warn.

---

## License

The scripts and documentation in this repository are free to use, copy, modify and share under the [MIT License](LICENSE).

The MIT license covers only the files in this repository. It does **not** cover pgvector, VectorChord or PostgreSQL, which the scripts download and build. Each of those keeps its own license, so if you redistribute the built DLLs or zips, follow the license of each project (see the `LICENSE` file in each upstream repository at the tag that was built).
