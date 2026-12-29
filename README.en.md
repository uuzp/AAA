# AAA (Anime Auto Arrange)

[简体中文](README.md) · [Download the latest release](https://github.com/uuzp/AAA/releases/latest)

**AAA** organizes anime videos and subtitles using Bangumi metadata. Review matches and episode numbers in a local web console, or use the command line for batch processing. The console and diagnostic messages are in Chinese.

Key features:

- Parse series name, season and episode information from filenames and folder names
- Query Bangumi (bgm.tv) to fetch metadata and episode lists
- Match local video and subtitle files and generate standardized filenames
- Create the organized layout in the destination directory using **hard links** when supported
- Optional: use OpenRouter (LLM) for assisted parsing when the automatic rules are uncertain

---

## Requirements

- Prebuilt packages require neither Zig nor Node.js. To build from source, use Zig 0.17.1.
- Windows / macOS / Linux
- Online matching uses `https://api.bgm.tv`. Offline matching requires a populated cache.
- (Optional) OpenRouter API key for LLM assistance

---

## Download & Build

- Extract the [Windows x64 ZIP, Linux x64 tarball or Apple Silicon tarball](https://github.com/uuzp/AAA/releases/latest) into a writable folder. Check the archive against `SHA256SUMS.txt`. Keep your existing configuration and cache when upgrading.
- From this folder run `.\aaa.exe --version` or `./aaa --version`. Start the console with `.\aaa.exe --web` or `./aaa --web`. For packaged builds omit the `zig-out/bin/` prefix in the examples below.
- Build from source:

```powershell
zig build
zig build test
zig build test -Doptimize=small
```

Build output (Windows example): `zig-out/bin/aaa.exe`

---

## Local web console

Run `zig build run -- --web`, or launch the compiled binary with `--web`. On Windows you can also double-click [启动控制台.cmd](启动控制台.cmd). Open [http://127.0.0.1:8788/](http://127.0.0.1:8788/) on this computer. Change the port with `--port 9090`, pass a configuration with `-c`, or enforce offline mode with `--offline`. Stop with Ctrl+C. The server and UI are embedded in the executable.

The console shows a labeled sample library if no valid directories are configured. Choose real folders in settings, scan, review the file mappings, select a Bangumi subject or correct episode numbers, then confirm selected files for the current title or across titles. The latter includes checked files hidden by filters. Only the latest preview is accepted and selected sources are checked again before writing. You can export and import overrides as JSON.

Folder preferences are scoped to the startup configuration in your browser. History stays local and the TOML file is unchanged. Online previews, search and artwork use Bangumi. LLM assistance requires opting in on the current page and resets on reload. Offline mode does not load remote artwork.

## Usage

**Upgrading from v0.1.0** — Replace the old `aaa INPUT OUTPUT 1 debug` command with a configuration file. Set `base` and `anime` under `[paths]`. Use `use_cn = true` for 1 or `false` for 0 and set `debug = true` for logging under `[options]`. Preview with `aaa -n -c config.toml`. The only positional argument now accepted is the configuration filename.

Copy [config.example.toml](config.example.toml) to `config.toml` if you don't already have a configuration. Set `[paths].base` to the input directory and `[paths].anime` to the output directory. Paths in the configuration are relative to its own directory. On Windows use `base = 'D:\Anime'`, `base = "D:/Anime"` or `base = "D:\\Anime"`. Empty paths, repeated path settings and invalid escapes are rejected.

```powershell
# Read config.toml in the working directory
.\zig-out\bin\aaa.exe

# Specify a configuration file (also accepts -c or a single positional path)
.\zig-out\bin\aaa.exe --config D:/configs/aaa.toml
zig build run -- --config ./config.toml
```

On Linux or macOS: `./zig-out/bin/aaa --config ./config.toml`.

Each top-level input folder represents a series. AAA recognizes season directories and mixed-season filenames, then scans for videos and subtitles recursively. It keeps subdirectories such as `subs/`. Folders listed under `[specials].folders` are excluded from regular episode matching; only likely specials are considered for SP names.

- `[options].use_cn` prefers Chinese names. Enable `[options].debug` to log to `[runtime].log_dir`.
- Input and output must not overlap. Prefer the same filesystem. Cross-device links and unsupported hard links can fall back to copying, which requires additional space.
- Files are created under their final names. Existing destinations are skipped, not replaced. Old filenames and removed episodes are not automatically deleted. Hard links share their contents with the source.
- AAA keeps original names when no mapping is available. Fully matched, unchanged regular episode paths with the same language preference reuse episode metadata for one hour. New paths trigger a refresh. If the lookup fails, older metadata can still be used. It saves `cache.json` atomically under `[runtime].cache_dir` and can import legacy `cache.yaml` if JSON is absent. Invalid or newer JSON is not overwritten.

---

## Preview, manual corrections and missing episodes

If the cache changes during a scan or review, AAA warns you and keeps the newer cache. Media already organized stays in place.

```sh
./zig-out/bin/aaa --dry-run
./zig-out/bin/aaa --export-overrides ./overrides.json
# Edit incorrect entries, then preview with the corrections
./zig-out/bin/aaa -n --overrides ./overrides.json
./zig-out/bin/aaa --overrides ./overrides.json
```

Preview (`--dry-run`, `--preview`, or `-n`) lists planned destinations, existing files, and name collisions. It writes no output, cache or log. It can still query Bangumi and, if configured, OpenRouter. The actual run scans again and never replaces existing files.

Use `--export-overrides NEW.json` to preview and create an editable template of identified subjects and matched video/subtitle episode numbers, including specials. Only the template is written. Choose an existing parent directory and a new filename. This template is a mapping, not an execution log. Remove unneeded rules and paths that no longer exist.

Use `--offline -n` for a network-free preview. Without `-n`, offline mode still creates output. It uses cached regular episodes even after expiry, leaves the cache unchanged, skips missing automatic matches and configured special folders, and fails when a manual assignment requires unavailable metadata. It never calls Bangumi or OpenRouter.

Alternatively, copy [overrides.example.json](overrides.example.json) and use exact, case-sensitive work item keys from the preview (e.g. `Demo`, `Demo/S02`, or `Demo::S2`). The optional `subject_id` selects a Bangumi anime before automatic lookup. Under `episodes`, map paths relative to the work item to episode numbers, including fractional values. Specify subtitles separately. CLI paths are relative to the working directory. Only runs with `--overrides` use the corrections. The entire batch is checked before writing media, so a late invalid rule prevents earlier output. Existing files and later collisions are skipped. Failures during actual writes, such as disk errors, do not roll back previous output.

Folders sharing a Bangumi subject ID use the same episode list and keep separate file mappings. Missing episodes are regular entries without a matched video in any of those folders, including subtitle-only entries and potentially unaired episodes. Specials are excluded. Items without usable episode metadata are reported separately.

## Recognition and re-matching

Unnumbered subtitles follow a uniquely matching video name. Multiple languages can follow the same episode. If several encodes share a prefix, AAA checks the more specific stem before selecting a version.

Manual assignments take priority inside each work item. When several folders produce the same destination, the first in work item key order wins. Check the preview for collisions. When the cached input root differs from the current library, AAA ignores old folder matches and retains episode metadata for explicit IDs.

AAA recognizes release tags and season labels such as `S02`, `2nd Season`, `第二季` and `第２期`. Season, movie and OVA subdirectories are handled separately without losing loose files in the parent. Configured special folders take precedence. Opening/ending clips, trailers and mixed-in specials keep their names rather than filling regular episodes.

Candidate selection compares Chinese, original and alternative titles, respecting explicit season and media type even on a second search with a simplified title. Run `aaa --rematch --dry-run` to bypass automatic subject mappings and refresh episode information without changing the library or cache. Remove `--dry-run` to apply. This cannot be combined with `--offline`. Manual IDs still take precedence. A failed rematch skips that item without discarding its old mapping.

Season-local episode numbers (`ep`) can map to series-wide numbers (`sort`), e.g. S02E01 → E29. Output, overrides and missing-episode reports use the latter. Without explicit metadata, offsets are inferred only for complete consecutive seasons. Ranges and ambiguous or isolated out-of-range numbers stay unchanged. When multiple encodes exist, matching sidecar subtitles help select a version. Other versions and ambiguous subtitles retain their original names.

## LLM (optional)

If automatic parsing is uncertain, AAA can call OpenRouter's Chat Completions API to help extract or validate series names. To enable this, set the `OPENROUTER_API_KEY` environment variable before running.

```powershell
$env:OPENROUTER_API_KEY = "your_key"
```

LLM calls are optional and may incur external API usage costs. They are disabled by default.

---
