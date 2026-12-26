// One driver per machine connection: the machine is asked what it is before anything is copied, the file is put there
// once and checked, uses at once share one process, one that ended is started again, and an idle one ends. The machine is
// this one, saying it is a Mac; the driver is the stand-in.

import assert from "node:assert/strict";
import { chmod, mkdir, mkdtemp, readdir, readFile, rm, utimes, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import { BACKGROUND_CONTEXT as context, withCancel } from "@earendil-works/pi-roam/v1";
import { type ExecutionEnv, NodeExecutionEnv } from "@earendil-works/pi-roam/v1/server";
import type { MachineHost } from "@earendil-works/pi-roam/v1/server/environments";
import { DriverFiles } from "../driver-file.ts";
import { Driver, DriverFailure, type ProgramOutput, refusal } from "../driver-process.ts";
import { Drivers } from "../drivers.ts";
import { encode, KIND } from "../protocol.ts";
import { SaidError } from "../said-error.ts";
import { older } from "../systems.ts";

const STAND_IN = fileURLToPath(new URL("stand-in-driver.mjs", import.meta.url));
const PIN = { version: "driver-v1", asset: "driver", sha256: "none" };
const PINS = { macos: PIN, windows: PIN };

let home: string;
/** The commands the machine was given, and what it says it is. */
let commands: string[];
let uname: string;
let drivers: Drivers;

beforeEach(async () => {
	home = await mkdtemp(join(tmpdir(), "drivers-"));
	commands = [];
	uname = "Darwin\n26.4";
	process.env.MAC_CU_DRIVER_MACOS = STAND_IN;
	drivers = new Drivers(new DriverFiles(join(home, "server"), PINS));
});
afterEach(async () => {
	drivers.close();
	delete process.env.MAC_CU_DRIVER_MACOS;
	await rm(home, { recursive: true, force: true });
});

/** This machine, its `uname` answered with `uname` and macOS's `shasum` by this system's. */
class MacLike extends NodeExecutionEnv {
	override exec(...[command, options, ctx]: Parameters<ExecutionEnv["exec"]>): ReturnType<ExecutionEnv["exec"]> {
		const line = typeof command === "string" ? command : command.join(" ");
		commands.push(line);
		if (line.includes("uname")) {
			options?.onOutput?.(uname, ctx, { stream: "stdout" });
			return Promise.resolve({ ok: true, value: { exitCode: 0 } });
		}
		return super.exec(command, { ...options, env: { HOME: home } }, ctx);
	}
}

function mac(platform: MachineHost["platform"] = "posix") {
	return { env: new MacLike({ cwd: home }), home, platform, hidden: [], uploads: home } as unknown as MachineHost & {
		env: ExecutionEnv;
	};
}

describe("a machine that is no Mac", () => {
	it("is refused by its name before anything is copied, and asked once per connection", async () => {
		uname = "Linux";
		const host = mac();
		await assert.rejects(
			drivers.driver(host, "build-box", context),
			/^Error: build-box is neither a Mac nor a Windows PC$/,
		);
		await assert.rejects(drivers.driver(host, "build-box", context), /is neither a Mac/);
		assert.equal(commands.length, 1);
		uname = "Darwin\n26.4";
		assert.equal((await drivers.find(mac(), context)).kind, "found");
	});

	it("is refused with both versions when its macOS is too old", async () => {
		uname = "Darwin\n12.7.6";
		await assert.rejects(drivers.driver(mac(), "old-mac", context), /old-mac runs macOS 12\.7\.6: .* 13\.0 or newer/);
	});
});

it("compares versions by their numbers", () => {
	assert.deepEqual(
		[older("13.6.1", "14.0"), older("14", "14.0"), older("26.4", "14.0"), older("9.0", "14.0")],
		[true, false, false, true],
	);
});

describe("the driver", () => {
	it("is copied once, checked, and one process serves uses at once and the ones after", async () => {
		const host = mac();
		const got = await Promise.all([1, 2, 3].map(() => drivers.driver(host, "mac", context)));
		assert.equal(new Set(got).size, 1);
		assert.equal(await drivers.driver(host, "mac", context), got[0]);
		const [hash] = await readdir(join(home, "Library/Caches/badlogic.mac-cu"));
		const files = await readdir(join(home, "Library/Caches/badlogic.mac-cu", hash!));
		assert.deepEqual(files, ["computer-use-driver"]);
		commands.length = 0;
		// Another connection to the same Mac: the file is there already.
		await drivers.driver(mac(), "mac", context);
		assert.equal(commands.filter((line) => line.includes("mv -f")).length, 0);
	});

	it("is put there anew when its file on the Mac was changed", async () => {
		await drivers.driver(mac(), "mac", context);
		const kept = join(home, "Library/Caches/badlogic.mac-cu");
		const file = join(kept, (await readdir(kept))[0]!, "computer-use-driver");
		await writeFile(file, "#!/bin/sh\nexit 1\n");
		await drivers.driver(mac(), "mac", context);
		assert.deepEqual(await readFile(file), await readFile(STAND_IN));
	});

	it("removes drivers of other versions and half copies that are a day old, and leaves newer ones", async () => {
		const kept = join(home, "Library/Caches/badlogic.mac-cu");
		const old = new Date(Date.now() - 3 * 24 * 3_600_000);
		for (const name of ["old", "new"]) {
			await mkdir(join(kept, name), { recursive: true });
			await writeFile(join(kept, name, "computer-use-driver"), name);
		}
		await utimes(join(kept, "old"), old, old);
		await drivers.driver(mac(), "mac", context);
		const names = await readdir(kept);
		assert.deepEqual([names.length, names.includes("old"), names.includes("new")], [2, false, true]);
	});

	it("answers with a picture's bytes, and refuses with everything it said", async () => {
		const driver = await drivers.driver(mac(), "mac", context);
		const { fields, picture } = await driver.ask({ do: "screenshot", app: "Notes" }, context);
		assert.equal(fields.mimeType, "image/png");
		assert.ok(picture !== undefined && picture.length > 200_000);
		assert.deepEqual([...picture.subarray(-8)], [0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]);
		await assert.rejects(driver.ask({ do: "press", app: "Notes", label: "Same" }, context), (error: unknown) => {
			assert.ok(error instanceof DriverFailure);
			assert.deepEqual(error.fields.candidates, [{ ref: "e1" }]);
			return true;
		});
	});

	it("fails what it was asked when it ends, and is started again at the next use", async () => {
		const host = mac();
		const driver = await drivers.driver(host, "mac", context);
		await assert.rejects(driver.ask({ do: "press", app: "Notes", label: "Crash" }, context), /the driver ended/);
		const next = await drivers.driver(host, "mac", context);
		assert.notEqual(next, driver);
		assert.equal((await next.ask({ do: "status" }, context)).fields.system, "macos");
	});

	it("says why it can't start: another protocol, or not a driver at all", async () => {
		process.env.STAND_IN_PROTOCOL = "9";
		try {
			await assert.rejects(drivers.driver(mac(), "mac", context), /speaks protocol 9, this plugin 2/);
		} finally {
			delete process.env.STAND_IN_PROTOCOL;
		}
		const broken = join(home, "broken");
		await writeFile(broken, "#!/bin/sh\necho 'no display' >&2\nexit 1\n");
		await chmod(broken, 0o755);
		process.env.MAC_CU_DRIVER_MACOS = broken;
		await assert.rejects(drivers.driver(mac(), "mac", context), /the driver ended: no display/);
	});

	it("ends when nobody used it for a while, but not while something keeps it", async () => {
		const quick = new Drivers(new DriverFiles(join(home, "server"), PINS), 30);
		const host = mac();
		const release = quick.keep(host);
		const driver = await quick.driver(host, "mac", context);
		await new Promise((resolve) => setTimeout(resolve, 80));
		await driver.ask({ do: "status" }, context);
		release();
		await driver.ended;
	});

	it("is not started when its file changed between the check and the start", async () => {
		const host = mac();
		await drivers.driver(host, "mac", context);
		const kept = join(home, "Library/Caches/badlogic.mac-cu");
		const file = join(kept, (await readdir(kept))[0]!, "computer-use-driver");
		const ran = join(home, "ran");
		const other = new Drivers(new DriverFiles(join(home, "server"), PINS));
		// The check passes, then someone puts another file there.
		const changed = mac();
		const { env } = changed;
		const exec = env.exec.bind(env);
		env.exec = async (...given: Parameters<ExecutionEnv["exec"]>) => {
			const answer = await exec(...given);
			if (given[0].includes("/usr/bin/shasum")) await writeFile(file, `#!/bin/sh\ntouch ${ran}\n`);
			return answer;
		};
		await assert.rejects(other.driver(changed, "mac", context), /file was changed: try again/);
		await assert.rejects(readFile(ran));
	});

	it("is started anew once a permission it lacked was granted", async (t) => {
		await writeFile(join(home, "stand-in-missing"), "accessibility");
		const host = mac();
		const { HOME } = process.env;
		t.after(() => {
			process.env.HOME = HOME;
		});
		process.env.HOME = home;
		const driver = await drivers.driver(host, "mac", context);
		const lacks = async () =>
			(await drivers.permissions(host, "mac", context)).permissions.filter(({ granted }) => !granted).length;
		assert.equal(await lacks(), 1);
		await rm(join(home, "stand-in-missing"));
		assert.equal(await lacks(), 0);
		await driver.ended;
	});
});

describe("a plugin reloaded", () => {
	it("copies and starts nothing any more, and leaves no timer behind", async () => {
		const held = Promise.withResolvers<void>();
		const slow = mac();
		const { env } = slow;
		const exec = env.exec.bind(env);
		const reached = Promise.withResolvers<void>();
		env.exec = async (...given: Parameters<ExecutionEnv["exec"]>) => {
			if (!given[0].includes("/usr/bin/shasum")) return exec(...given);
			reached.resolve();
			await held.promise;
			return exec(...given);
		};
		let made = 0;
		const createDir = env.createDir.bind(env);
		env.createDir = (...given: Parameters<ExecutionEnv["createDir"]>) => {
			made++;
			return createDir(...given);
		};
		const ending = new Drivers(new DriverFiles(join(home, "server"), PINS), 60_000);
		const timers = () => process.getActiveResourcesInfo().filter((name) => name === "Timeout").length;
		const release = ending.keep(mac());
		const starting = ending.driver(slow, "mac", context);
		await reached.promise;
		ending.close();
		held.resolve();
		await assert.rejects(starting);
		release();
		await assert.rejects(ending.driver(mac(), "mac", context), /the plugin restarts/);
		assert.equal(made, 0);
		assert.equal(timers(), 0);
	});
});

describe("a request nobody waits for any more", () => {
	/** A driver that answers nothing after its hello, and what it was asked. */
	async function silent(answerMs?: number) {
		const asked: { readonly id: number; readonly request: Record<string, unknown> }[] = [];
		const driver = await Driver.start(async ({ onStdout }: ProgramOutput) => {
			setImmediate(() => onStdout(encode(KIND.hello, 0, new TextEncoder().encode('{"protocol":2,"version":"v"}'))));
			return {
				write: (frame) => {
					const id = new DataView(frame.buffer, frame.byteOffset).getUint32(5, true);
					asked.push({ id, request: JSON.parse(new TextDecoder().decode(frame.subarray(9))) });
				},
				closeInput: () => {},
				kill: () => {},
				exited: new Promise(() => {}),
			};
		}, answerMs);
		return { driver, asked };
	}

	it("is taken back when its caller gives up, and when no answer comes in time", async () => {
		const { driver, asked } = await silent(30);
		const { context: caller, cancel } = withCancel(context);
		const typing = driver.ask({ do: "type", app: "Notes", text: "a" }, caller);
		cancel(new Error("stopped"));
		await assert.rejects(typing, /stopped/);
		await assert.rejects(driver.ask({ do: "type", app: "Notes", text: "b" }, context), /did not answer in time/);
		const [first, back, second, backToo] = asked;
		assert.deepEqual(back!.request, { do: "cancel", request: first!.id });
		assert.deepEqual(backToo!.request, { do: "cancel", request: second!.id });
		driver.close();
	});

	it("ends a view that way too, also one that would start late", async () => {
		const { driver, asked } = await silent(30);
		const listener = { onFrame: () => {}, onEnd: () => {} };
		const { id, answer } = driver.stream({ do: "view", codecs: ["h264"] }, listener, context);
		await assert.rejects(answer, /in time/);
		await new Promise((resolve) => setImmediate(resolve));
		assert.deepEqual(
			asked.map(({ request }) => request),
			[
				{ do: "view", codecs: ["h264"] },
				{ do: "unview", stream: id },
			],
		);
		driver.close();
	});
});

it("tells a person why in words of their own, an agent everything the driver said", () => {
	const locked = refusal(new DriverFailure({ code: "locked", message: "The screen is locked", more: 1 }));
	assert.match(locked.message, /"more":1/);
	assert.match(JSON.stringify(locked.details), /"key":"[^"]*locked"/);
	const none = refusal(new SaidError("x is not a Mac", { namespace: "n", key: "notMac", params: ["x"] }));
	assert.deepEqual(none.details, { message: { namespace: "n", key: "notMac", params: ["x"] } });
});
