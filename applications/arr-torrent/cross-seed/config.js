"use strict";

function env(name, fallback = "") {
	const value = process.env[name];
	return typeof value === "string" ? value.trim() : fallback;
}

function splitCsv(value) {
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
const qbitUser = env("CROSS_SEED_QBIT_USER");
const qbitPassword = env("CROSS_SEED_QBIT_PASSWORD");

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

const torrentClients =
	qbitUser && qbitPassword
		? [
				`qbittorrent:http://${encodeURIComponent(qbitUser)}:${encodeURIComponent(qbitPassword)}@qbittorrent:8080`,
			]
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

const blockList = splitCsv(env("CROSS_SEED_BLOCKLIST"));
const notificationWebhookUrls = splitCsv(
	env("CROSS_SEED_NOTIFICATION_WEBHOOK_URLS"),
);

// Official cross-seed v6 configuration (https://www.cross-seed.org/docs/basics/options)
// Secrets are injected exclusively at runtime via environment variables (secrets.sops.env).
module.exports = {
	delay: 30,
	torznab,
	useClientTorrents: true,
	dataDirs: [],
	linkCategory: "cross-seed-link",
	linkDirs: ["/data/torrents/cross-seed"],
	linkType: "hardlink",
	flatLinking: false,
	maxDataDepth: 3,
	outputDir: null,
	torrentDir: null,
	includeSingleEpisodes: false,
	includeNonVideos: false,
	fuzzySizeThreshold: 0.02,
	excludeOlder: "2 weeks",
	excludeRecentSearch: "3 days",
	action: "inject",
	torrentClients,
	duplicateCategories: false,
	notificationWebhookUrls,
	port: 2468,
	host: undefined,
	rssCadence: torznab.length > 0 ? "30 minutes" : null,
	searchCadence: torznab.length > 0 ? "1 day" : null,
	snatchTimeout: "30 seconds",
	searchTimeout: "2 minutes",
	searchLimit: 400,
	blockList,
	apiKey: apiKey || undefined,
	sonarr,
	radarr,
	matchMode: "partial",
	skipRecheck: true,
	autoResumeMaxDownload: 52428800,
	ignoreNonRelevantFilesToResume: false,
	seasonFromEpisodes: 1,
};
