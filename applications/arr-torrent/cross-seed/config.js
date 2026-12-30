"use strict";

function env(name, fallback = "") {
	const value = process.env[name];
	if (typeof value !== "string") {
		return fallback;
	}
	// Strip accidental surrounding quotes preserved by dotenv/SOPS interpolation
	return value.trim().replace(/^(['"])(.*)\1$/, "$2").trim();
}

function splitCsv(value, defaultValues = []) {
	if (!value) {
		return defaultValues;
	}
	return value
		.split(",")
		.map((entry) => entry.trim())
		.filter(Boolean);
}

const domain = env("CROSS_SEED_DOMAIN");
const apiKey = env("CROSS_SEED_API_KEY");
const prowlarrApiKey = env("CROSS_SEED_PROWLARR_API_KEY");
const sonarrApiKey = env("CROSS_SEED_SONARR_API_KEY");
const radarrApiKey = env("CROSS_SEED_RADARR_API_KEY");
const radarrListApiKey = env("CROSS_SEED_RADARR_LIST_API_KEY");
const qbitUrl = env("CROSS_SEED_QBIT_URL");
const qbitUser = env("CROSS_SEED_QBIT_USER");
const qbitPassword = env("CROSS_SEED_QBIT_PASSWORD");
const qbitApiKey = env("CROSS_SEED_QBIT_API_KEY");

const explicitTorznab = splitCsv(env("CROSS_SEED_TORZNAB_URLS"));
const prowlarrIds = splitCsv(env("CROSS_SEED_PROWLARR_IDS"));
const torznab =
	explicitTorznab.length > 0
		? explicitTorznab
		: domain && prowlarrApiKey
			? prowlarrIds.map(
					(id) =>
						`https://prowlarr.srv.${domain}/${id}/api?apikey=${encodeURIComponent(prowlarrApiKey)}`,
				)
			: [];

const torrentClients = qbitUrl
	? [qbitUrl]
	: qbitUser && qbitPassword
		? [
				`qbittorrent:http://${encodeURIComponent(qbitUser)}:${encodeURIComponent(qbitPassword)}@qbittorrent-vpn:8080`,
			]
		: qbitApiKey
			? [`qbittorrent:http://qbittorrent-vpn:8080/?apikey=${encodeURIComponent(qbitApiKey)}`]
			: [];

const sonarr =
	domain && sonarrApiKey
		? [`https://sonarr.srv.${domain}/?apikey=${encodeURIComponent(sonarrApiKey)}`]
		: [];

const radarr = [
	...(domain && radarrApiKey
		? [`https://radarr.srv.${domain}/?apikey=${encodeURIComponent(radarrApiKey)}`]
		: []),
	...(domain && radarrListApiKey
		? [
				`https://radarr-list.srv.${domain}/?apikey=${encodeURIComponent(radarrListApiKey)}`,
			]
		: []),
];

const dataDirs = splitCsv(env("CROSS_SEED_DATA_DIRS"), [
	"/data/content/movies",
	"/data/content/tv",
	"/data/content/movies-kids",
	"/data/content/tv-kids",
	"/data/content/trending",
	"/data/content/anime",
	"/data/torrent/reseed",
	"/data/torrent/upload",
]);

const blockList = splitCsv(env("CROSS_SEED_BLOCKLIST"));
const notificationWebhookUrls = splitCsv(
	env("CROSS_SEED_NOTIFICATION_WEBHOOK_URLS"),
);

// Official cross-seed v6 configuration (https://www.cross-seed.org/docs/basics/options)
// Secrets are injected exclusively at runtime via environment variables (secrets.sops.env).
module.exports = {
	delay: 120,
	torznab,
	useClientTorrents: true,
	dataDirs,
	linkCategory: "cross-seed",
	linkDirs: ["/data/torrent/cross-seed"],
	linkType: "hardlink",
	flatLinking: false,
	maxDataDepth: 3,
	outputDir: null,
	torrentDir: null,
	includeSingleEpisodes: true,
	includeNonVideos: false,
	fuzzySizeThreshold: 0.02,
	excludeOlder: "14 days",
	excludeRecentSearch: "7 days",
	action: "inject",
	torrentClients,
	duplicateCategories: false,
	notificationWebhookUrls,
	port: 2468,
	host: "0.0.0.0",
	// Hybrid mode: autobrr (POST /api/announce) handles real-time IRC announces,
	// while RSS/search remain enabled for trackers without IRC announce.
	// Override via CROSS_SEED_RSS_CADENCE / CROSS_SEED_SEARCH_CADENCE if needed.
	rssCadence: env("CROSS_SEED_RSS_CADENCE") || (torznab.length > 0 ? "30 minutes" : null),
	searchCadence: env("CROSS_SEED_SEARCH_CADENCE") || (torznab.length > 0 ? "1 day" : null),
	snatchTimeout: "30 seconds",
	searchTimeout: "2 minutes",
	searchLimit: 50,
	blockList,
	apiKey: apiKey || undefined,
	sonarr,
	radarr,
	matchMode: "partial",
	skipRecheck: true,
	autoResumeMaxDownload: 1048576,
	ignoreNonRelevantFilesToResume: false,
	seasonFromEpisodes: 1,
};
