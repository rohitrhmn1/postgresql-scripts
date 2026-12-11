# postgresql-scripts

PowerShell scripts that build PostgreSQL extensions on Windows x64, so you can copy the finished DLLs to a server instead of building on it.

| Script | Builds | For |
|---|---|---|
| `build-pg-vector-vectorchord-pg19.ps1` | [pgvector](https://github.com/pgvector/pgvector) and [VectorChord](https://github.com/pgsty/vchord) | PostgreSQL 19, Windows x64 |

> **Status: stage 1 of 6.** The script currently runs the progress display and the preflight checks only. It does **not** build anything yet. Planned stages: dependency install, version resolution, pgvector build, VectorChord build, packaging and smoke test.

All commands below are for **PowerShell** on Windows.

---

## 1. Requirements

- Windows 10 or 11, 64-bit
- Windows PowerShell 5.1 (built in) or PowerShell 7, **64-bit** (not the "(x86)" entry)
- Internet access
- At least 20 GB free on the drive used for the work folder (default `C:\bld`)
- Recommended: 8 GB RAM or more (the VectorChord link step is memory hungry)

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

| Switch | Effect |
|---|---|
| `-DemoUi` | Show a short demo of the spinner and the failure output, then exit |
| `-Clean` | Remove this script's earlier work and output folders first |
| `-Ascii` | Use plain ASCII symbols if the default ones render as broken characters |
| `-NoColor` | Turn off colors |
| `-SkipTest` | Skip the smoke test (takes effect once that stage exists) |

Examples:

```powershell
# start from a clean state
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -Clean

# plain symbols, no colors
powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -Ascii -NoColor
```

---

## 4. Configuration

Edit the block at the top of the script:

| Variable | Default | Meaning |
|---|---|---|
| `$POSTGRESQL_VERSION` | `19` | PostgreSQL major version (15 or newer) |
| `$PG_VECTOR_REPOSITORY` | `https://github.com/pgvector/pgvector.git` | pgvector source |
| `$PG_VECTOR_VERSION` | `latest` | `latest` or a tag such as `v0.8.7` |
| `$VECTORCHORD_REPOSITORY` | `https://github.com/pgsty/vchord.git` | VectorChord source |
| `$VECTORCHORD_LATEST_URL` | `https://github.com/pgsty/vchord/releases/latest` | Used to find the latest release |
| `$VECTORCHORD_VERSION` | `latest` | `latest` or a tag such as `1.4.0` |
| `$POSTGRESQL_ROOT` | `auto` | Folder with `include\server`, `lib\postgres.lib` and `bin\pg_config.exe`, for example `C:\pg19` |
| `$OUTPUT_DIR` | `.\build` | Logs and packages. Relative paths are relative to the script |
| `$WORK_DIR` | `C:\bld` | Clones and build output. Keep it short to avoid path-length errors |
| `$SMOKE_TEST_PORT` | `54329` | Spare port for the throwaway test server |
| `$MIN_FREE_DISK_GB` | `20` | Stop if the work drive has less free space |
| `$MIN_RAM_GB` | `8` | Warn below this amount of RAM |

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
  logs\
    build-pg19-<timestamp>.log     main log
    <step>.log                     full output of each external command
```

When the later stages exist, the same folder will also hold the packaged DLLs and zip files.

### Where to look when something fails

1. The console shows the last lines of the failing command and the path of its log.
2. Open the matching file in `build\logs`.

```powershell
# newest main log
Get-ChildItem .\build\logs\build-*.log | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content -Tail 50
```

---

## 6. Troubleshooting

| Symptom | Fix |
|---|---|
| `running scripts is disabled on this system` | Use the `-ExecutionPolicy Bypass` form of the command shown above |
| `The file is blocked` / security warning | `Unblock-File .\build-pg-vector-vectorchord-pg19.ps1` |
| `This PowerShell is a 32-bit process` | Open "Windows PowerShell" or "PowerShell 7", not the "(x86)" entry |
| Broken or square characters instead of symbols | Run with `-Ascii`, or use Windows Terminal |
| No spinner, only occasional progress lines | Output is redirected, or the script is not running in a normal console window. Run it directly in a PowerShell window |
| `Only N GB free on the work drive` | Free space or set `$WORK_DIR` to a folder on a bigger drive |
| Path-length warning | Set `$WORK_DIR` to a short path such as `C:\bld` |

---

## 7. Roadmap

| Stage | Content | State |
|---|---|---|
| 1 | Configuration, progress display, logging, preflight | done |
| 2 | Check and install dependencies (Git, Visual Studio Build Tools, LLVM, Rust, cargo-pgrx), PostgreSQL path detection | planned |
| 3 | Resolve the latest pgvector and VectorChord tags, check PostgreSQL support | planned |
| 4 | Build pgvector | planned |
| 5 | Build VectorChord | planned |
| 6 | Package zips, smoke test, summary and install commands | planned |

---

## License

Add a license file of your choice before sharing this repository widely.
