// The systems a driver exists for, and everything that depends on the system: how a machine's is found, where its driver
// goes, how it is checked, made executable and started. A system added here and in `driver.json` is all the tools and the
// view need.

import type { Context } from "@earendil-works/pi-roam/v1";
import type { ExecutionEnv } from "@earendil-works/pi-roam/v1/server";
import type { MachineHost } from "@earendil-works/pi-roam/v1/server/environments";
import { sha256 } from "./driver-file.ts";
import { messages } from "./messages.ts";
import { SaidError } from "./said-error.ts";

/** The systems with a driver. */
export type SystemName = "macos" | "windows";

/** What the plugin does its own way on a system. */
export type System = {
	readonly name: SystemName;
	/** Its driver's full path on `host`, in a folder named by the driver's hash. */
	path(host: MachineHost, hash: string): string;
	/** Whether the driver at `path` is there and is the one with `hash`. */
	has(env: ExecutionEnv, path: string, hash: string, context: Context): Promise<boolean>;
	/** Checks the file at `from` against `hash`, makes it executable and moves it to `path` in one step. */
	place(env: ExecutionEnv, from: string, path: string, hash: string, context: Context): Promise<void>;
	/**
	 * The command that starts the driver, once it has looked again that the file at `path` is the one with `hash`; `once`
	 * one answer to `permissions` and the end.
	 */
	start(path: string, hash: string, once?: "permissions"): readonly string[];
};

/** What a machine is: a system with a driver, or why not, for the machine named `name`. */
export type SystemFound =
	| { readonly kind: "found"; readonly system: System; readonly osVersion: string }
	| { readonly kind: "none"; readonly why: (name: string) => SaidError };

/** The lowest macOS the driver is built for (`scripts/build-driver.sh`). */
export const MINIMUM_MACOS = "13.0";

const macos: System = {
	name: "macos",
	path: (host, hash) => `${host.home}/Library/Caches/badlogic.mac-cu/${hash}/computer-use-driver`,
	has: async (env, path, hash, context) =>
		(await run(env, ["/usr/bin/shasum", "-a", "256", path], context)).out.startsWith(hash),
	place: async (env, from, path, hash, context) => {
		// Then what is left of others: drivers of other versions and copies cut off halfway, once a day old (another Pi may
		// be putting its own there now).
		const script = `test "$(/usr/bin/shasum -a 256 "$1" | cut -d " " -f 1)" = "$3" && chmod 755 "$1" && mv -f "$1" "$2" || exit 1
folder=$(dirname "$2")
find "$(dirname "$folder")" -mindepth 1 -maxdepth 1 -type d ! -name "$3" -mtime +0 -exec rm -rf {} + || true
find "$folder" -type f ! -name "$(basename "$2")" -mtime +0 -exec rm -f {} + || true`;
		const { code, out } = await run(env, ["/bin/sh", "-c", script, "sh", from, path, hash], context);
		if (code !== 0) throw new Error(`the driver could not be put on the Mac: ${out || "its copy is damaged"}`);
	},
	// Looked at and started in one breath: the file lies in the user's own folder, and what they let run there could have
	// changed it since. macOS starts files by their path alone, so a moment stays between the two; whoever can use it can
	// start pi-env themselves, which holds the permissions.
	start: (path, hash, once) => [
		"/bin/sh",
		"-c",
		`test "$(/usr/bin/shasum -a 256 "$1" | cut -d " " -f 1)" = "$2" || { echo "the driver's file was changed: try again" >&2; exit 97; }
file=$1; shift 2; exec "$file" "$@"`,
		...["sh", path, hash],
		...(once === undefined ? [] : [once]),
	],
};

/** The lowest Windows 10 the driver runs on; every Windows 11 is above it. */
export const MINIMUM_WINDOWS = "10.0.19041";

const windows: System = {
	name: "windows",
	// Beside the uploads folder: Pi's own folder in `%LOCALAPPDATA%`, wherever that is.
	path: (host, hash) =>
		`${host.uploads.replace(/[\\/][^\\/]+$/, "")}\\badlogic.mac-cu\\${hash}\\computer-use-driver.exe`,
	has: async (env, path, hash, context) => {
		const { out } = await run(env, ["certutil.exe", "-hashfile", path, "SHA256"], context);
		// Its line alone: the path it names holds the hash as well.
		return out.split(/\r?\n/).some((line) => line.trim().toLowerCase() === hash);
	},
	place: async (env, from, path, hash, context) => {
		if (!(await windows.has(env, from, hash, context))) {
			throw new Error("the driver could not be put on the computer: its copy is damaged");
		}
		const moved = await env.renameFile(from, path, context);
		// A running driver keeps its file; another Pi put this very one there.
		if (!moved.ok) {
			if (!(await windows.has(env, path, hash, context))) throw moved.error;
			await env.remove(from, { force: true }, context);
		}
		await removeOthers(env, path, context);
	},
	// Looked at and started by one program that keeps the file open meanwhile, so that nobody can change it in between:
	// it lies in the user's own folder.
	start: (path, hash, once) => [
		"powershell.exe",
		...["-NoLogo", "-NoProfile", "-NonInteractive"],
		// Else it reads the input that is the driver's.
		...["-InputFormat", "None"],
		"-Command",
		`$ErrorActionPreference = 'Stop'
$path = '${path.replaceAll("'", "''")}'
$file = [IO.File]::Open($path, 'Open', 'Read', 'Read')
$hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($file)).Replace('-', '').ToLower()
if ($hash -ne '${hash}') { [Console]::Error.WriteLine('the driver was changed on this computer: try again'); exit 97 }
$start = New-Object Diagnostics.ProcessStartInfo $path
$start.Arguments = '${once ?? ""}'
$start.UseShellExecute = $false
$driver = [Diagnostics.Process]::Start($start)
$file.Close()
$driver.WaitForExit()
exit $driver.ExitCode`,
	],
};

/** How old what another driver left must be before it goes: another Pi may be putting its own there now. */
const LEFT_MS = 24 * 60 * 60_000;

/** Removes the folders of other drivers beside that of the one at `path`, once a day old; one that runs stays. */
async function removeOthers(env: ExecutionEnv, path: string, context: Context): Promise<void> {
	const [, all, own] = /^(.*)[\\/]([^\\/]+)[\\/][^\\/]+$/.exec(path)!;
	const listed = await env.listDir(all!, context);
	if (!listed.ok) return;
	const old = listed.value.filter(({ name, mtimeMs }) => name !== own && mtimeMs < Date.now() - LEFT_MS);
	for (const { path } of old) await env.remove(path, { recursive: true, force: true }, context);
}

/** Finds the system of the machine behind `host` with one short command; nothing is copied there yet. */
export async function findSystem(host: MachineHost, context: Context): Promise<SystemFound> {
	if (host.platform === "windows") return findWindows(host.env, context);
	const { out } = await run(host.env, ["/bin/sh", "-c", "uname -s; sw_vers -productVersion"], context);
	const [system, osVersion = ""] = out.split("\n");
	if (system !== "Darwin") {
		return {
			kind: "none",
			why: (name) => new SaidError(`${name} is neither a Mac nor a Windows PC`, messages.message("noDriver", name)),
		};
	}
	if (older(osVersion, MINIMUM_MACOS)) {
		const text = `runs macOS ${osVersion}: computer use needs ${MINIMUM_MACOS} or newer`;
		return {
			kind: "none",
			why: (name) => new SaidError(`${name} ${text}`, messages.message("tooOld", name, osVersion, MINIMUM_MACOS)),
		};
	}
	return { kind: "found", system: macos, osVersion };
}

async function findWindows(env: ExecutionEnv, context: Context): Promise<SystemFound> {
	// "Microsoft Windows [Version 10.0.26100.1]": the numbers are the same in every language.
	const { out } = await run(env, ["cmd.exe", "/d", "/c", "ver"], context);
	const osVersion = /\d+\.\d+\.\d+/.exec(out)?.[0] ?? "0.0.0";
	if (!older(osVersion, MINIMUM_WINDOWS)) return { kind: "found", system: windows, osVersion };
	const text = `runs Windows ${osVersion}: computer use needs Windows 11, or 10 from version 2004 on`;
	return {
		kind: "none",
		why: (name) => new SaidError(`${name} ${text}`, messages.message("tooOldWindows", name, osVersion)),
	};
}

/** Whether version `a` is below `b`. */
export function older(a: string, b: string): boolean {
	const [left, right] = [a, b].map((version) => version.split(".").map(Number));
	for (let at = 0; at < right!.length; at++) {
		const difference = (left![at] ?? 0) - right![at]!;
		if (difference !== 0) return difference < 0;
	}
	return false;
}

/** How long a command on the machine may take. */
const COMMAND_SECONDS = 30;

/** Runs `command` on a machine: its exit code and what it wrote. Throws when it could not run. */
export async function run(
	env: ExecutionEnv,
	command: readonly string[],
	context: Context,
): Promise<{ readonly code: number; readonly out: string }> {
	let out = "";
	const result = await env.exec(
		command,
		{
			timeout: COMMAND_SECONDS,
			onOutput: (text) => {
				out += text;
			},
		},
		context,
	);
	if (!result.ok) throw result.error;
	return { code: result.value.exitCode, out: out.trim() };
}

/** Puts driver `bytes` where `system` keeps it on `host`, unless it is there; answers its path. */
export async function install(
	host: MachineHost,
	system: System,
	hash: string,
	bytes: () => Promise<Uint8Array>,
	context: Context,
): Promise<string> {
	const path = system.path(host, hash);
	if (await system.has(host.env, path, hash, context)) return path;
	const driver = await bytes();
	if (sha256(driver) !== hash) throw new Error("the driver changed while it was copied: try again");
	const folder = path.replace(/[\\/][^\\/]+$/, "");
	const made = await host.env.createDir(folder, { recursive: true }, context);
	if (!made.ok) throw made.error;
	// A name of its own: another Pi may put the same driver there at the same time, and the last move wins.
	const part = `${path}.${crypto.randomUUID()}`;
	const written = await host.env.writeFile(part, driver, context);
	if (!written.ok) throw written.error;
	try {
		await system.place(host.env, part, path, hash, context);
	} catch (error) {
		await host.env.remove(part, { force: true }, context);
		throw error;
	}
	return path;
}
