# Local Monitor

<p align="center">
  <img src="https://localmonitor.burakerenoglu.com/apps/localmonitor/icon-rounded-20261030.webp" alt="Local Monitor" width="340">
</p>

**Native macOS menu bar control for local web projects and ports.** Start, stop, inspect, group, and clean local Next.js, Astro, Hono, and other dev servers right from your menu bar.

<p align="center">
  <a href="https://github.com/burakereno/localmonitor/releases/latest/download/LocalMonitor.dmg">
    <img src="https://img.shields.io/badge/Download-LocalMonitor.dmg-22c55e?style=for-the-badge&logo=apple&logoColor=white&cb=2" alt="Download LocalMonitor.dmg" height="48">
  </a>
  &nbsp;
  <a href="https://github.com/burakereno/localmonitor/releases/latest">
    <img src="https://img.shields.io/github/v/release/burakereno/localmonitor?style=for-the-badge&label=Latest&color=2563eb&cb=2" alt="Latest release" height="48">
  </a>
</p>

<p align="center">
  <sub>macOS 14.0+ · local development servers only · Developer ID signed and notarized</sub>
</p>

<p align="center">
  <img src="docs/screenshot-main.png" alt="Local Monitor project dashboard" width="390">
  <img src="docs/screenshot-settings.png" alt="Local Monitor settings popover" width="390">
</p>

## Features

- **Project control** — start, stop, restart, and open local web projects from the menu bar
- **Project Node versions** — selects an installed Node runtime from project version files or package requirements before starting a server
- **Launch requirements** — checks package manager versions, dependency install fingerprints, and required environment keys before starting
- **Dependent services** — starts projects in the order they depend on each other and waits for each service to respond. Selected Compose services must have health checks.
- **Project resources** — displays CPU and memory for each project's process tree, with bounded history and sustained-usage warnings
- **Failure diagnosis** — explains common startup errors and keeps a short, redacted failure history; automatic retries have backoff and a limit
- **Port awareness** — detects listening localhost ports and maps them back to project folders when possible
- **Framework detection** — detects Next.js, Astro, Hono, Vite, and other common local web app setups
- **Project icons** — looks for an icon in the project folder and local HTML or Astro layouts first. If none is available, Local Monitor checks the running site. Icons from other sites require enabling **External Site Icons** in Settings.
- **Workspace apps** — detects runnable apps in npm workspace folders, lets you add other apps from a saved project's Workspace Apps button, and saves a separate working folder and launch command for each app
- **Local hostnames** — supports customer addresses such as `mirayoga.localhost`; browser links, copied URLs, and HTTP health checks use the saved hostname
- **Stable project ports** — stores each project's preferred port and warns when a process starts elsewhere
- **Online / offline grouping** — keeps running projects separated from stopped projects
- **Optional HTTP health checks** — allows 30 seconds for initial preparation and requires three consecutive failed checks before showing No Response; disabling checks uses listening ports only
- **Cache cleanup** — shows the cache size for Next.js and Astro. **Cache** keeps Astro’s `dist` folder. To remove the build output too, right-click the cache row, choose **Clean Cache and Delete dist…** and check the full path before confirming.
- **Workspace groups** — start or stop saved groups of projects together
- **Logs and quick actions** — copy localhost URLs, open in browser, inspect logs, and reveal folders
- **One-click in-app updates** — checks GitHub releases, downloads the latest DMG, and installs it
- **Native macOS** — SwiftUI + AppKit, runs as a menu bar app

## Installation

### Download DMG

1. Go to the [Releases](../../releases/latest) page
2. Download **`LocalMonitor.dmg`**
3. Open the DMG and drag **Local Monitor.app** to your **Applications** folder

Release downloads are Developer ID signed and notarized. Double-click Local Monitor to launch it. The app appears in your menu bar and is shown as **Local Monitor**.

## Build from Source

### Requirements

- macOS 14.0+
- Xcode 16.0+
- Swift 6 and Swift Package Manager

### Steps

```bash
git clone https://github.com/burakereno/localmonitor.git
cd localmonitor

swift test
./scripts/build-app.sh
open ".build/Local Monitor.app"
```

Local builds use the **Local Monitor Development** folder under Application Support and Caches. The installed release keeps its **Local Monitor** folders. You can run both copies side by side. Use `./script/build_and_run.sh --verify` to launch this checkout’s debug bundle and `./script/build_and_run.sh --stop` to close it.

## Project controls and privacy

- Removing a project leaves external processes running. Stop a managed project before removing it. When you ask Local Monitor to stop an external process, check the folder, PID and port in the confirmation dialog.
- New Vite, SvelteKit and Astro commands bind to `127.0.0.1`. For generated commands, turn on **Allow connections from the local network** in Launch Settings, save and restart. Existing commands keep their host settings. The project card shows when a listener accepts connections on all interfaces.
- Restart waits for the saved port to open. With Health Checks enabled, it also waits for an HTTP success response. Check the project card or **Requirements, Diagnostics & Logs** if the project fails to start.
- The log viewer shows the original server output. Copy masks common passwords, access tokens and authorization headers. Review the copied text before sharing it. The trash menu lets you clear the current log alone or include its archive.
- The updater keeps a backup until the new app confirms its version, location and installation ID and its process is still running.

## Tech Stack

- **SwiftUI** — popover UI
- **AppKit** — NSStatusItem, NSPopover, app lifecycle
- **Swift Package Manager** — build system
- **lsof / ps** — local port and process discovery
- **GitHub Releases** — in-app update checks and DMG distribution

Release signing setup is documented in [docs/release-signing.md](docs/release-signing.md).

## Workspace Projects

Add the monorepo root containing `package.json` and its `workspaces` list. Local Monitor finds packages with a `dev` or `start` script and lets you select the apps to save. Each app runs its script directly in its own folder, so root npm wrappers cannot swallow port arguments. Ports declared in scripts and package managers declared at the workspace root are detected; hoisted `node_modules` are supported.

For a project such as meetcase-sites, Mirayoga and theme-preview get separate Start/Stop controls on ports 3100 and 3101. A single literal local hostname in Next.js `allowedDevOrigins` is suggested automatically; multiple origins keep `localhost` as the default. In Settings → Projects → Launch Settings, edit the command, hostname, or health check path. `{port}` in the command follows the saved port. Settings are saved and reused on every Start.

Use the grid-shaped **Workspace Apps** button on a project card or in Settings → Projects to add sibling apps. Already added apps show their saved hostname and port and cannot be added again; adding apps preserves their current settings and does not start, stop, or restart servers. Local Monitor checks current listeners during import and retains an app's declared port when that app is already running there.

For apps with several literal local addresses in `allowedDevOrigins`, the browser button offers the saved address plus each detected local hostname, all on the same running port. For example, theme-preview's catalogue and `luma.localhost` / `ritim.localhost` previews share one server and one Start/Stop profile. Wildcards and external origins are excluded. These addresses are browser shortcuts; the saved hostname still controls health checks and the default URL.

Saved workspace-root entries that still use a default launch command migrate to the app selected by the root workspace script when the new version opens. Existing custom commands, IDs, pins, and ports are retained. Projects that need a separate API server can select that saved project under Requirements & Services so it starts first and becomes healthy before the app launches.

## Project Node Versions

On Start, Local Monitor checks the app folder and its ancestors for `.nvmrc`, `.node-version`, or `package.json` → `volta.node`. The nearest declaration wins; `.nvmrc` takes precedence when both version files exist in one folder. If there is no pin, the nearest `package.json` → `engines.node` supplies the requirement. A child app's own pin overrides its workspace root.

Local Monitor selects the highest matching installed stable Node version. It discovers runtimes on PATH and in standard fnm, nvm, Volta, mise, asdf, and Homebrew installations, honoring their directory environment variables. Numeric pins, partial versions (`22`, `24.x`), comparison ranges (`>=22.23.4 <25`), caret, tilde, hyphen, and OR ranges are supported. Named aliases such as `lts/*` are resolved through an available fnm or nvm installation. Prerelease requirements and unsupported expressions produce an explicit error.

The selected Node directory is applied after login-shell initialization to both the package-manager preflight check and the server command. Logs show the selected version, executable, and declaration file. Projects without a declaration keep their existing environment, and custom launch commands are preserved. Commands that explicitly replace PATH or invoke an absolute Node executable retain that explicit override.

If an exact pin is missing, the project card and **Requirements & Diagnostics** can offer **Use Installed Node.js** with a version number. Local Monitor offers the newest installed stable version that is newer than the pin, has the same major version and satisfies the nearest `package.json` → `engines.node` range. For example, a project pinned to `22.12.0` with `engines.node` set to `>=22.12.0` can use `22.23.2`. Without a readable, supported range, the pin stays in effect.

Click **Use Installed Node.js** to save this choice for the current profile and check its requirements again. Click **Start** when ready. Local Monitor checks the versions on each launch and prefers the exact pin whenever it is installed. To change the preference, open **Projects → Requirements & Services**, toggle **Use a compatible installed Node.js version** and click **Save Requirements & Services**. The option is off by default and leaves project files and your shell settings unchanged.

If the requested version is unavailable, the project card and Requirements & Diagnostics show **Install Node.js**. Click once to download a matching runtime through an existing **fnm** or **nvm** installation. Exact pins install that version; ranges and standard LTS aliases select a matching stable release from the official Node.js release index. Installation shows progress, supports cancellation and retry, and automatically checks requirements afterwards. It does not start the project; press Start when ready. If neither manager is available, the error explains how to proceed.

Ordinary Start and Check Requirements never download Node runtimes. Installation does not edit project pins or shell configuration, or explicitly change your Node manager's default version. Other installed Node versions remain available.

## Requirements, Services and Diagnostics

In **Projects → Requirements & Services**, choose required environment key names, the environment mode, project dependencies, Compose services, resource thresholds and retry limits. Old saved projects keep safe defaults and need no migration. Changing the package manager updates standard dev/start commands; custom commands remain editable in Launch Settings.

`packageManager` and `devEngines.packageManager` version declarations are checked in the selected Node environment. Matching installed tools or cached Corepack versions are used through project-local shims, including nested script invocations. Normal Start does not download tools or change global package manager defaults. Missing versions explain how to install them.

Open a project's **Requirements, Diagnostics & Logs** button to run a check or explicitly **Install Dependencies**. Stop all projects that share the workspace first. Local Monitor checks for active listeners even when external port discovery is off. Only one installation can run per workspace. The installer preserves existing lockfiles with `npm ci`, pnpm/Bun frozen installs or Yarn immutable installs (classic Yarn uses frozen-lockfile). An installed Corepack may fetch a required manager during this explicit action. Cancel stops the owned command. Only successful installs record package/lockfile fingerprints and Node major; missing records are informational, while changed metadata or native-package runtime differences produce warnings. Installs performed outside Local Monitor cannot be certified automatically.

Required keys configured in settings block Start when absent or empty; `.env.example` and `.env.sample` keys only produce informational suggestions in Requirements & Diagnostics and do not appear as warnings on project cards. Checks follow Next.js or Vite-style file precedence, the chosen mode and actual exported shell variables. Hono/Wrangler checks use the selected `.dev.vars` file exclusively when present and recognize `--env`. Leading literal assignments in a launch command override files and shell values; computed assignments produce a warning without executing the expression. `auto` recognizes standard dev/start/build commands, `NODE_ENV` assignments and `--mode`; select a mode explicitly for custom scripts. Checks report key names only and do not evaluate project configuration code or display/persist secret values.

Local Monitor checks for dependency cycles and missing projects before starting anything. The 128-project limit applies to the selected dependency chain. For local services, the same project process must own the expected port before and after a successful HTTP check. Configure the Health Check Path for each dependency, even if routine health checks are off. The check follows redirects within the same origin.

For containers, select Compose services with enabled health checks. Local Monitor runs `docker compose up --detach --wait`. Install Docker and Compose first. Stopping a project cancels its pending startup and leaves shared dependencies and containers running.

Local Monitor takes one process snapshot per refresh, at most once every five seconds per project. It counts each child process once and retains up to 40 samples. Warnings require three high samples or five samples of sustained memory growth. The warning window resets when a project stops, the process changes or the gap between samples exceeds two minutes. Earlier samples remain on the chart. Warnings have a two-minute notification cooldown.

Automatic restart waits 2, 4 and 8 seconds between attempts by default. The delay tops out at 30 seconds. The default limit is three retries in five minutes. Start resets the limit. Stop cancels queued retries, checks and pending dependency startup. Stop All cancels the rest of a batch. If a project survives an app relaunch and then exits unexpectedly, Local Monitor records the event without an exit code and applies the same retry limit.

Project CPU and RAM notifications are independently opt-in under Settings → Notifications and default to off, including when updating from older versions. RAM alerts cover both sustained high usage and continuous memory growth. The main Notifications switch must also be on. Resource measurements and in-app warnings remain visible with notifications off; per-project thresholds are set under Requirements & Services. These settings apply to Local Monitor only.

Failure history retains at most 20 structured diagnoses per project. It does not retain raw log excerpts or environment values; the existing project log remains available separately. Command checks and installations have time limits, bounded output capture and cancellation. No release or version bump is performed by these features.

For isolated UI verification in a debug bundle, set `LOCALMONITOR_PREVIEW_DIRECTORY` to a fixture directory containing `projects.json` and launch a bundle with a separate identifier. Release builds ignore this option; preview logs, installation records and tool shims stay in the fixture directory.
