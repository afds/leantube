import { mkdir } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

import { $ } from "bun";

interface ShowcaseChannel {
	id: string;
	name: string;
	avatar: string;
}

interface ShowcaseConfig {
	selected: number;
	channels: Record<string, ShowcaseChannel>;
	videos: {
		id: string;
		channel: string;
		title: string;
		duration: string;
		meta: string;
		watched?: number;
	}[];
	player: {
		channel: string;
		title: string;
		duration_ms: number;
		position_s: number;
		buffered_ahead_s: number;
		rate: number;
		width: number;
		height: number;
		audio_tracks?: string[];
		subtitles?: string[];
		sponsors: { start_ms: number; end_ms: number }[];
	};
}

const expandHome = (path: string) =>
	path.startsWith("~/") ? join(homedir(), path.slice(2)) : path;

async function downloadIfMissing(url: string, path: string): Promise<void> {
	if (await Bun.file(path).exists()) return;
	const res = await fetch(url);
	if (!res.ok) throw new Error(`failed to fetch ${url}: ${res.status}`);
	await Bun.write(path, new Uint8Array(await res.arrayBuffer()));
}

async function resolveInput(arg: string | undefined, cached: string, label: string) {
	if (arg) {
		const source = expandHome(arg);
		if (!(await Bun.file(source).exists())) {
			throw new Error(`${label} not found: ${source}`);
		}
		await Bun.write(cached, Bun.file(source));
		return cached;
	}
	if (!(await Bun.file(cached).exists())) {
		throw new Error(`missing ${label}; run: just showcase <avatar> <player-frame>`);
	}
	return cached;
}

const config = (await Bun.file("scripts/showcase.json").json()) as ShowcaseConfig;
const cacheDir = ".cache/showcase";
const outDir = ".github/screenshots";
const buildDir = "build/showcase";
await Promise.all([
	mkdir(cacheDir, { recursive: true }),
	mkdir(outDir, { recursive: true }),
	mkdir(buildDir, { recursive: true }),
]);

const [avatarArg, frameArg] = process.argv.slice(2);
const [accountAvatar, framePath] = await Promise.all([
	resolveInput(avatarArg, join(cacheDir, "account-avatar"), "account avatar"),
	resolveInput(frameArg, join(cacheDir, "player-frame"), "player frame"),
]);

const downloads: Promise<void>[] = [];
const avatarPaths = new Map<string, string>();
for (const [key, ch] of Object.entries(config.channels)) {
	const path = join(cacheDir, `avatar-${ch.id}.jpg`);
	avatarPaths.set(key, path);
	downloads.push(downloadIfMissing(ch.avatar, path));
}

const videos = config.videos.map((v) => {
	const ch = config.channels[v.channel];
	if (!ch) throw new Error(`unknown channel: ${v.channel}`);
	const thumbnail_path = join(cacheDir, `thumb-${v.id}.jpg`);
	downloads.push(
		downloadIfMissing(`https://i.ytimg.com/vi/${v.id}/hq720.jpg`, thumbnail_path),
	);
	return {
		title: v.title,
		channel: ch.name,
		channel_id: ch.id,
		duration_label: v.duration,
		meta: v.meta,
		watched_percent: v.watched ?? 0,
		thumbnail_path,
		avatar_path: avatarPaths.get(v.channel) ?? "",
	};
});

const playerChannel = config.channels[config.player.channel];
if (!playerChannel) throw new Error(`unknown player channel: ${config.player.channel}`);
await Promise.all(downloads);

const subsPng = join(buildDir, "subscriptions.png");
const playerPng = join(buildDir, "player.png");
const manifestPath = join(buildDir, "manifest.json");
await Bun.write(
	manifestPath,
	`${JSON.stringify(
		{
			account_avatar: accountAvatar,
			selected: config.selected,
			subscriptions_out: subsPng,
			player_out: playerPng,
			videos,
			player: {
				...config.player,
				channel_id: playerChannel.id,
				avatar_path: avatarPaths.get(config.player.channel) ?? "",
				frame_path: framePath,
			},
		},
		null,
		"\t",
	)}\n`,
);

const binary = join(buildDir, "leantube");
await $`${binary} ${manifestPath}`;

const subsWebp = join(outDir, "subscriptions.webp");
const playerWebp = join(outDir, "player.webp");
await Promise.all([
	Bun.file(subsPng).image().webp({ quality: 92 }).write(subsWebp),
	Bun.file(playerPng).image().webp({ quality: 92 }).write(playerWebp),
]);
console.log(`showcase written: ${subsWebp}, ${playerWebp}`);
