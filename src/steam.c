// Steam bridge: the game's own 32-bit libsteam_api talks to the real 64-bit
// Steam client. Steam keeps doing every check (login, ownership of the app).
//
// - dlopen("...steamclient.dylib") from the guest returns STEAM_HANDLE; its
//   symbols (CreateInterface, Steam_BGetCallback, ...) are host thunks into
//   the x86_64 steamclient.dylib inside the running Steam app.
// - Interface objects reach the guest as proxies: a guest block whose vptr is a
//   guest vtable of host stubs, one per method, in the i386 vtable order taken
//   from libsteam_api's flat wrappers (tools/gen_steam.py).
// - Callback payloads use #pragma pack(4) on macOS, the same layout in 32 and
//   64-bit, so they are copied as bytes; only CallbackMsg_t itself is converted.
#include "steam.h"
#include <dlfcn.h>
#include <string.h>
#include <pthread.h>
#include <setjmp.h>

void call_sig(void *fn, const char *sig, const char *name, uint32_t *a, struct hres *r);
g32 hobj_wrap_block(void *h, uint32_t size, g32 first_word);
g32 hfn_stub(struct hfn *f);

static void *steamclient;
static pthread_mutex_t lk = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

static void *sc_sym(const char *name)
{
	if (!steamclient) {
		char p[1024];
		snprintf(p, sizeof p, "%s/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib",
			 getenv("HOME"));
		steamclient = dlopen(p, RTLD_NOW | RTLD_LOCAL);
		if (!steamclient) die("cannot load the Steam client library: %s", dlerror());
		LOG("steam: loaded host %s\n", p);
	}
	void *f = dlsym(steamclient, name);
	if (!f) die("steamclient.dylib has no %s", name);
	return f;
}

// ---- interface proxies -------------------------------------------------------
// ---- older interface versions ------------------------------------------------
// Layouts from older Steamworks SDKs, in vtable order, for interfaces whose
// order changed later (ISteamGameServer 014 moved its deprecated calls and
// dropped the heartbeat ones). Signatures come from the newest table by name.
struct legacy { const char *version, *from; const char *names[72]; };
static const struct legacy legacy_ifaces[] = {
	{ "SteamClient011", "SteamClient020", {
		"CreateSteamPipe", "BReleaseSteamPipe", "ConnectToGlobalUser", "CreateLocalUser",
		"ReleaseUser", "GetISteamUser", "GetISteamGameServer", "SetLocalIPBinding011",
		"GetISteamFriends", "GetISteamUtils", "GetISteamMatchmaking", "GetISteamMasterServerUpdater",
		"GetISteamMatchmakingServers", "GetISteamGenericInterface", "GetISteamUserStats", "GetISteamGameServerStats",
		"GetISteamApps", "GetISteamNetworking", "GetISteamRemoteStorage", "GetISteamScreenshots",
		"RunFrame", "GetIPCCallCount", "SetWarningMessageHook", "BShutdownIfAllPipesClosed",
		"GetISteamHTTP", "Unverified_SteamClient011_25", "Unverified_SteamClient011_26", "Unverified_SteamClient011_27",
		"Unverified_SteamClient011_28", "Unverified_SteamClient011_29", "Unverified_SteamClient011_30", "Unverified_SteamClient011_31",
		"Unverified_SteamClient011_32", "Unverified_SteamClient011_33", "Unverified_SteamClient011_34", "Unverified_SteamClient011_35",
		"Unverified_SteamClient011_36", "Unverified_SteamClient011_37", "Unverified_SteamClient011_38", "Unverified_SteamClient011_39",
		"Unverified_SteamClient011_40", "Unverified_SteamClient011_41",
		NULL } },
	{ "SteamUtils005", "SteamUtils010", {
		"GetSecondsSinceAppActive", "GetSecondsSinceComputerActive", "GetConnectedUniverse", "GetServerRealTime",
		"GetIPCountry", "GetImageSize", "GetImageRGBA", "GetCSERIPPort",
		"GetCurrentBatteryPower", "GetAppID", "SetOverlayNotificationPosition", "IsAPICallCompleted",
		"GetAPICallFailureReason", "GetAPICallResult", "RunFrame", "GetIPCCallCount",
		"SetWarningMessageHook", "IsOverlayEnabled", "BOverlayNeedsPresent", "CheckFileSignature",
		"Unverified_SteamUtils005_20", "Unverified_SteamUtils005_21", "Unverified_SteamUtils005_22", "Unverified_SteamUtils005_23",
		"Unverified_SteamUtils005_24", "Unverified_SteamUtils005_25", "Unverified_SteamUtils005_26", "Unverified_SteamUtils005_27",
		"Unverified_SteamUtils005_28", "Unverified_SteamUtils005_29", "Unverified_SteamUtils005_30", "Unverified_SteamUtils005_31",
		"Unverified_SteamUtils005_32", "Unverified_SteamUtils005_33", "Unverified_SteamUtils005_34", "Unverified_SteamUtils005_35",
		"Unverified_SteamUtils005_36", "Unverified_SteamUtils005_37",
		NULL } },
	// Steamworks 1.42-1.47 (the last SDKs with the SteamGameServer() accessor)
	{ "SteamGameServer012", "SteamGameServer014", {
		"InitGameServer", "SetProduct", "SetGameDescription", "SetModDir", "SetDedicatedServer", "LogOn",
		"LogOnAnonymous", "LogOff", "BLoggedOn", "BSecure", "GetSteamID", "WasRestartRequested",
		"SetMaxPlayerCount", "SetBotPlayerCount", "SetServerName", "SetMapName", "SetPasswordProtected",
		"SetSpectatorPort", "SetSpectatorServerName", "ClearAllKeyValues", "SetKeyValue", "SetGameTags",
		"SetGameData", "SetRegion", "SendUserConnectAndAuthenticate", "CreateUnauthenticatedUserConnection",
		"SendUserDisconnect", "BUpdateUserData", "GetAuthSessionTicket", "BeginAuthSession", "EndAuthSession",
		"CancelAuthTicket", "UserHasLicenseForApp", "RequestUserGroupStatus", "GetGameplayStats",
		"GetServerReputation", "GetPublicIP", "HandleIncomingPacket", "GetNextOutgoingPacket",
		"EnableHeartbeats", "SetHeartbeatInterval", "ForceHeartbeat", "AssociateWithClan",
		"ComputeNewPlayerCompatibility", NULL } },
	// Half-Life/Counter-Strike 1.6 (client.dylib, hw.dylib, engine.dylib, serverbrowser_osx.dylib)
	// import the SteamFriends() accessor. Their SDK is older than 017, which put
	// GetFriendSteamLevel and five FriendsGroup calls before HasFriend, and
	// 014 already had GetPlayerNickname. Measured from steamclient's own
	// CAdapterSteamFriends014 thunks (each forwards to one slot of the current
	// object, so its order is the order of 017 minus those six calls). The
	// game calls slot 28 with a SteamID, followed by SteamUtils()->GetImageSize:
	// GetSmallFriendAvatar here. 013 would put GetMediumFriendAvatar there.
	{ "SteamFriends014", "SteamFriends017", {
		"GetPersonaName", "SetPersonaName", "GetPersonaState", "GetFriendCount", "GetFriendByIndex",
		"GetFriendRelationship", "GetFriendPersonaState", "GetFriendPersonaName", "GetFriendGamePlayed",
		"GetFriendPersonaNameHistory", "GetPlayerNickname", "HasFriend", "GetClanCount", "GetClanByIndex",
		"GetClanName", "GetClanTag", "GetClanActivityCounts", "DownloadClanActivityCounts",
		"GetFriendCountFromSource", "GetFriendFromSourceByIndex", "IsUserInSource", "SetInGameVoiceSpeaking",
		"ActivateGameOverlay", "ActivateGameOverlayToUser", "ActivateGameOverlayToWebPage",
		"ActivateGameOverlayToStore", "SetPlayedWith", "ActivateGameOverlayInviteDialog",
		"GetSmallFriendAvatar", "GetMediumFriendAvatar", "GetLargeFriendAvatar", "RequestUserInformation",
		"RequestClanOfficerList", "GetClanOwner", "GetClanOfficerCount", "GetClanOfficerByIndex",
		"GetUserRestrictions", "SetRichPresence", "ClearRichPresence", "GetFriendRichPresence",
		"GetFriendRichPresenceKeyCount", "GetFriendRichPresenceKeyByIndex", "RequestFriendRichPresence",
		"InviteUserToGame", "GetCoplayFriendCount", "GetCoplayFriend", "GetFriendCoplayTime",
		"GetFriendCoplayGame", "JoinClanChatRoom", "LeaveClanChatRoom", "GetClanChatMemberCount",
		"GetChatMemberByIndex", "SendClanChatMessage", "GetClanChatMessage", "IsClanChatAdmin",
		"IsClanChatWindowOpenInSteam", "OpenClanChatWindowInSteam", "CloseClanChatWindowInSteam",
		"SetListenForFriendsMessages", "ReplyToFriendMessage", "GetFriendMessage", "GetFollowerCount",
		"IsFollowing", "EnumerateFollowingList", NULL } },
	// Steam Cloud in Steamworks 1.31. Newer interfaces insert async methods
	// before file enumeration, shifting the signatures used to load saves.
	{ "STEAMREMOTESTORAGE_INTERFACE_VERSION012", "STEAMREMOTESTORAGE_INTERFACE_VERSION016", {
		"FileWrite", "FileRead", "FileForget", "FileDelete", "FileShare", "SetSyncPlatforms",
		"FileWriteStreamOpen", "FileWriteStreamWriteChunk", "FileWriteStreamClose",
		"FileWriteStreamCancel", "FileExists", "FilePersisted", "GetFileSize", "GetFileTimestamp",
		"GetSyncPlatforms", "GetFileCount", "GetFileNameAndSize", "GetQuota",
		"IsCloudEnabledForAccount", "IsCloudEnabledForApp", "SetCloudEnabledForApp", "UGCDownload",
		"GetUGCDownloadProgress", "GetUGCDetails", "UGCRead", "GetCachedUGCCount",
		"GetCachedUGCHandle", "PublishWorkshopFile", "CreatePublishedFileUpdateRequest",
		"UpdatePublishedFileFile", "UpdatePublishedFilePreviewFile", "UpdatePublishedFileTitle",
		"UpdatePublishedFileDescription", "UpdatePublishedFileVisibility", "UpdatePublishedFileTags",
		"CommitPublishedFileUpdate", "GetPublishedFileDetails", "DeletePublishedFile",
		"EnumerateUserPublishedFiles", "SubscribePublishedFile", "EnumerateUserSubscribedFiles",
		"UnsubscribePublishedFile", "UpdatePublishedFileSetChangeDescription",
		"GetPublishedItemVoteDetails", "UpdateUserPublishedItemVote",
		"GetUserPublishedItemVoteDetails", "EnumerateUserSharedWorkshopFiles", "PublishVideo",
		"SetUserPublishedFileAction", "EnumeratePublishedFilesByUserAction",
		"EnumeratePublishedWorkshopFiles", "UGCDownloadToLocation", NULL } },
	// Steamworks 1.39-1.41 (Counter-Strike: Source's client.dylib)
	{ "SteamClient017", "SteamClient020", {
		"CreateSteamPipe", "BReleaseSteamPipe", "ConnectToGlobalUser", "CreateLocalUser", "ReleaseUser",
		"GetISteamUser", "GetISteamGameServer", "SetLocalIPBinding", "GetISteamFriends", "GetISteamUtils",
		"GetISteamMatchmaking", "GetISteamMatchmakingServers", "GetISteamGenericInterface",
		"GetISteamUserStats", "GetISteamGameServerStats", "GetISteamApps", "GetISteamNetworking",
		"GetISteamRemoteStorage", "GetISteamScreenshots", "RunFrame", "GetIPCCallCount",
		"SetWarningMessageHook", "BShutdownIfAllPipesClosed", "GetISteamHTTP",
		"DEPRECATED_GetISteamUnifiedMessages", "GetISteamController", "GetISteamUGC", "GetISteamAppList",
		"GetISteamMusic", "GetISteamMusicRemote", "GetISteamHTMLSurface",
		"DEPRECATED_Set_SteamAPI_CPostAPIResultInProcess", "DEPRECATED_Remove_SteamAPI_CPostAPIResultInProcess",
		"Set_SteamAPI_CCheckCallbackRegisteredInProcess", "GetISteamInventory", "GetISteamVideo",
		"GetISteamParentalSettings", NULL } },
	// Steamworks 1.2x (Deus Ex: Human Revolution); order from the Open Steamworks headers
	{ "SteamClient012", "SteamClient020", {
		"CreateSteamPipe", "BReleaseSteamPipe", "ConnectToGlobalUser", "CreateLocalUser", "ReleaseUser",
		"GetISteamUser", "GetISteamGameServer", "SetLocalIPBinding", "GetISteamFriends", "GetISteamUtils",
		"GetISteamMatchmaking", "GetISteamMatchmakingServers", "GetISteamGenericInterface", "GetISteamUserStats",
		"GetISteamGameServerStats", "GetISteamApps", "GetISteamNetworking", "GetISteamRemoteStorage",
		"GetISteamScreenshots", "RunFrame", "GetIPCCallCount", "SetWarningMessageHook", "BShutdownIfAllPipesClosed",
		"GetISteamHTTP", "DEPRECATED_GetISteamUnifiedMessages", "GetISteamController", NULL } },
	{ "SteamUser016", "SteamUser021", {
		"GetHSteamUser", "BLoggedOn", "GetSteamID", "InitiateGameConnection", "TerminateGameConnection",
		"TrackAppUsageEvent", "GetUserDataFolder", "StartVoiceRecording", "StopVoiceRecording", "GetAvailableVoice",
		"GetVoice", "DecompressVoice", "GetVoiceOptimalSampleRate", "GetAuthSessionTicket", "BeginAuthSession",
		"EndAuthSession", "CancelAuthTicket", "UserHasLicenseForApp", "BIsBehindNAT", "AdvertiseGame",
		"RequestEncryptedAppTicket", "GetEncryptedAppTicket", NULL } },
	{ "SteamFriends013", "SteamFriends017", {
		"GetPersonaName", "SetPersonaName", "GetPersonaState", "GetFriendCount", "GetFriendByIndex",
		"GetFriendRelationship", "GetFriendPersonaState", "GetFriendPersonaName", "GetFriendGamePlayed",
		"GetFriendPersonaNameHistory", "HasFriend", "GetClanCount", "GetClanByIndex", "GetClanName", "GetClanTag",
		"GetClanActivityCounts", "DownloadClanActivityCounts", "GetFriendCountFromSource",
		"GetFriendFromSourceByIndex", "IsUserInSource", "SetInGameVoiceSpeaking", "ActivateGameOverlay",
		"ActivateGameOverlayToUser", "ActivateGameOverlayToWebPage", "ActivateGameOverlayToStore", "SetPlayedWith",
		"ActivateGameOverlayInviteDialog", "GetSmallFriendAvatar", "GetMediumFriendAvatar", "GetLargeFriendAvatar",
		"RequestUserInformation", "RequestClanOfficerList", "GetClanOwner", "GetClanOfficerCount",
		"GetClanOfficerByIndex", "GetUserRestrictions", "SetRichPresence", "ClearRichPresence",
		"GetFriendRichPresence", "GetFriendRichPresenceKeyCount", "GetFriendRichPresenceKeyByIndex",
		"RequestFriendRichPresence", "InviteUserToGame", "GetCoplayFriendCount", "GetCoplayFriend",
		"GetFriendCoplayTime", "GetFriendCoplayGame", "JoinClanChatRoom", "LeaveClanChatRoom",
		"GetClanChatMemberCount", "GetChatMemberByIndex", "SendClanChatMessage", "GetClanChatMessage",
		"IsClanChatAdmin", "IsClanChatWindowOpenInSteam", "OpenClanChatWindowInSteam", "CloseClanChatWindowInSteam",
		"SetListenForFriendsMessages", "ReplyToFriendMessage", "GetFriendMessage", "GetFollowerCount",
		"IsFollowing", "EnumerateFollowingList", NULL } },
	{ "SteamUtils005", "SteamUtils010", {
		"GetSecondsSinceAppActive", "GetSecondsSinceComputerActive", "GetConnectedUniverse", "GetServerRealTime",
		"GetIPCountry", "GetImageSize", "GetImageRGBA", "GetCSERIPPort", "GetCurrentBatteryPower", "GetAppID",
		"SetOverlayNotificationPosition", "IsAPICallCompleted", "GetAPICallFailureReason", "GetAPICallResult",
		"RunFrame", "GetIPCCallCount", "SetWarningMessageHook", "IsOverlayEnabled", "BOverlayNeedsPresent",
		"CheckFileSignature", "ShowGamepadTextInput", "GetEnteredGamepadTextLength", "GetEnteredGamepadTextInput",
		NULL } },
	{ "STEAMREMOTESTORAGE_INTERFACE_VERSION010", "STEAMREMOTESTORAGE_INTERFACE_VERSION016", {
		"FileWrite", "FileRead", "FileForget", "FileDelete", "FileShare", "SetSyncPlatforms", "FileWriteStreamOpen",
		"FileWriteStreamWriteChunk", "FileWriteStreamClose", "FileWriteStreamCancel", "FileExists", "FilePersisted",
		"GetFileSize", "GetFileTimestamp", "GetSyncPlatforms", "GetFileCount", "GetFileNameAndSize", "GetQuota",
		"IsCloudEnabledForAccount", "IsCloudEnabledForApp", "SetCloudEnabledForApp", "UGCDownload",
		"GetUGCDownloadProgress", "GetUGCDetails", "UGCRead", "GetCachedUGCCount", "GetCachedUGCHandle",
		"PublishWorkshopFile", "CreatePublishedFileUpdateRequest", "UpdatePublishedFileFile",
		"UpdatePublishedFilePreviewFile", "UpdatePublishedFileTitle", "UpdatePublishedFileDescription",
		"UpdatePublishedFileVisibility", "UpdatePublishedFileTags", "CommitPublishedFileUpdate",
		"GetPublishedFileDetails", "DeletePublishedFile", "EnumerateUserPublishedFiles", "SubscribePublishedFile",
		"EnumerateUserSubscribedFiles", "UnsubscribePublishedFile", "UpdatePublishedFileSetChangeDescription",
		"GetPublishedItemVoteDetails", "UpdateUserPublishedItemVote", "GetUserPublishedItemVoteDetails",
		"EnumerateUserSharedWorkshopFiles", "PublishVideo", "SetUserPublishedFileAction",
		"EnumeratePublishedFilesByUserAction", "EnumeratePublishedWorkshopFiles", "UGCDownloadToLocation", NULL } },
	{ 0 }
};
// methods only old versions have
static const struct smethod legacy_extra[] = {
	{ "GetISteamMasterServerUpdater", NULL, "I:oiip", 3, -1 },
	{ "SetLocalIPBinding011", NULL, "v:ouu", 0, -1 },
	{ "EnableHeartbeats", NULL, "v:oB", 0, -1 }, { "SetHeartbeatInterval", NULL, "v:oi", 0, -1 },
	{ "ForceHeartbeat", NULL, "v:o", 0, -1 }, { "RunFrame", NULL, "v:o", 0, -1 },
	{ "GetIPCCallCount", NULL, "u:o", 0, -1 },
	{ "DEPRECATED_GetISteamUnifiedMessages", NULL, "o:oiip", 3, -1 },
	{ NULL }
};

static const struct siface *exact_iface(const char *version)
{
	for (const struct siface *i = steam_ifaces; i->cls; i++)
		if (!strcmp(i->version, version)) return i;
	return NULL;
}

static const struct siface *legacy_iface(const char *version)
{
	static struct siface *made[16];
	for (int L = 0; legacy_ifaces[L].version; L++) {
		const struct legacy *lg = &legacy_ifaces[L];
		if (strcmp(lg->version, version)) continue;
		if (made[L]) return made[L];
		const struct siface *from = exact_iface(lg->from);
		if (!from) return NULL;
		int n = 0;
		while (lg->names[n]) n++;
		struct smethod *m = calloc((size_t)n, sizeof *m);
		for (int k = 0; k < n; k++) {
			const char *want = lg->names[k];
			const struct smethod *src = NULL;
			int nth = 0;	// an overload (GetStat for int32, then float) takes the same-numbered one
			for (int j = 0; j < k; j++) nth += !strcmp(lg->names[j], want);
			for (int j = 0; j < from->n && !src; j++) {
				const char *have = from->m[j].name;
				size_t wl = strlen(want);
				if ((!strcmp(have, want) || (!strncmp(have, want, wl) && !strcmp(have + wl, "_DEPRECATED"))) && nth-- == 0)
					src = &from->m[j];
			}
			for (int j = 0; legacy_extra[j].name && !src; j++) if (!strcmp(legacy_extra[j].name, want)) src = &legacy_extra[j];
			m[k] = src ? *src : (struct smethod){ want, NULL, "X:o", 0, -1 };
			m[k].name = want;
			m[k].flat = NULL;
			m[k].slot = k;		// fixed: the SDK order above
		}
		struct siface *in = calloc(1, sizeof *in);
		*in = (struct siface){ from->cls, lg->version, n, m };
		LOG("steam: %s laid out from the older SDK order (%d methods)\n", version, n);
		return made[L] = in;
	}
	return NULL;
}

static const struct siface *find_iface(const char *version)
{
	const struct siface *exact = exact_iface(version);
	if (exact) return exact;
	const struct siface *old = legacy_iface(version);
	if (old) return old;
	// A newer version than our tables know (SteamClient021): borrow the names
	// and signatures of the newest known one. Slots still come from probing
	// the game's own wrappers, which match the version it asked for; methods
	// only the newer version has stop the game with a clear message.
	size_t pl = strlen(version);
	while (pl && version[pl - 1] >= '0' && version[pl - 1] <= '9') pl--;
	const struct siface *best = NULL;
	int want = atoi(version + pl);
	for (const struct siface *i = steam_ifaces; i->cls; i++)
		if (!strncmp(i->version, version, pl) && strlen(i->version) > pl &&
		    i->version[pl] >= '0' && i->version[pl] <= '9' && atoi(i->version + pl) < want &&
		    (!best || atoi(i->version + pl) > atoi(best->version + pl)))
			best = i;	// older interfaces had other layouts: those stay unbridged
	if (best) {
		fprintf(stderr, "[mac32] steam: %s is newer than our tables; using %s's methods\n", version, best->version);
		return best;
	}
	// Older than our tables: most interfaces only ever gained methods at the
	// end, so the nearest newer layout begins with the older one. Copy it
	// under the old name, with SDK-order slots (the game's own wrappers, if
	// any, describe a different version).
	const struct siface *next = NULL;
	for (const struct siface *i = steam_ifaces; i->cls; i++)
		if (!strncmp(i->version, version, pl) && strlen(i->version) > pl &&
		    i->version[pl] >= '0' && i->version[pl] <= '9' && atoi(i->version + pl) > want &&
		    (!next || atoi(i->version + pl) < atoi(next->version + pl)))
			next = i;
	if (!next) return NULL;
	static struct siface older[32];
	static int nolder;
	for (int i = 0; i < nolder; i++) if (!strcmp(older[i].version, version)) return &older[i];
	if (nolder == 32) return NULL;
	struct smethod *m = calloc((size_t)next->n, sizeof *m);
	for (int k = 0; k < next->n; k++) { m[k] = next->m[k]; m[k].flat = NULL; m[k].slot = k; }
	older[nolder] = (struct siface){ next->cls, strdup(version), next->n, m };
	fprintf(stderr, "[mac32] steam: %s is older than our tables; using the start of %s's methods\n", version, next->version);
	return &older[nolder++];
}

// ---- vtable layout, measured from the game's own libsteam_api ---------------
// Each SteamAPI_<Interface>_<Method> flat wrapper does `this->vtbl[k](...)`.
// Calling it once with a probe object whose vtable slots record their index
// tells us k for the SDK version this game was built with.
#define PROBE_SLOTS 256
static void steam_method(struct hfn *h, uint32_t *args, struct hres *r);
static g32 probe_obj, probe_vt, probe_args;
static __thread int probe_hit;
static __thread jmp_buf *probe_jb;
uint64_t cpu_tsd_get(void);
void cpu_tsd_set(uint64_t v);
// Record the slot and leave the wrapper at once: running the rest of it could
// go wrong (a struct-returning slot is expected to pop its hidden pointer).
static void probe_slot(struct hfn *h, uint32_t *args, struct hres *r)
{
	(void)args;
	probe_hit = (int)h->size;
	r->rax = 0;
	if (probe_jb) _longjmp(*probe_jb, 1);
}
static int probe(g32 wrapper)
{
	if (!probe_obj) {
		g32 vt = gcalloc(PROBE_SLOTS, 4);
		for (int k = 0; k < PROBE_SLOTS; k++) {
			struct hfn *f = calloc(1, sizeof *f);
			f->name = "steam:probe";
			f->kind = 'C';
			f->fn = (void *)probe_slot;
			f->size = (uint32_t)k;
			((g32 *)G2H(vt))[k] = hfn_stub(f);
		}
		probe_obj = gcalloc(1, 64);
		probe_vt = vt;
		// args: this (or a struct-return pointer) then scratch pointers
		g32 scratch = gcalloc(1, 1024);
		probe_args = gcalloc(18, 4);
		uint32_t *a = G2H(probe_args);
		a[0] = a[1] = probe_obj;
		for (int i = 2; i < 18; i++) a[i] = scratch;
	}
	memset(G2H(probe_obj), 0, 64);
	*(g32 *)G2H(probe_obj) = probe_vt;	// a struct-returning wrapper may have written over it
	probe_hit = -1;
	jmp_buf jb;
	uint64_t saved = cpu_tsd_get();
	if (!_setjmp(jb)) {
		probe_jb = &jb;
		gcallv(wrapper, 18, G2H(probe_args), NULL);
	}
	probe_jb = NULL;
	cpu_tsd_set(saved);
	return probe_hit;
}

struct layout { const struct siface *in; int n; const struct smethod **slot; g32 vtable; };
static struct layout layouts[256];
static int nlayouts;

static struct layout *layout_for(const struct siface *in)
{
	for (int i = 0; i < nlayouts; i++) if (layouts[i].in == in) return &layouts[i];
	if (nlayouts == 256) die("too many Steam interfaces");
	struct layout *L = &layouts[nlayouts++];
	L->in = in;
	const struct smethod **slot = calloc(PROBE_SLOTS, sizeof *slot);
	int n = 0, probed = 0, flat = 0;
	// the game's wrappers describe the version its libsteam_api was built for;
	// if that library has the accessor of some other version only (Timeline
	// v001 vs the engine's V004), its layout says nothing about this one
	int may_probe = 1;
	{
		const char *v = in->version + strlen(in->version);
		while (v > in->version && v[-1] >= '0' && v[-1] <= '9') v--;
		int want = atoi(v), other = 0, same = 0;
		char acc[128];
		for (int k = 1; k < 40 && *v; k++) {
			snprintf(acc, sizeof acc, "_SteamAPI_%s_v%03d", in->cls + 1, k);
			if (macho_find_any(acc)) { if (k == want) same = 1; else other = 1; }
		}
		if (other && !same) {
			may_probe = 0;
			LOG("steam: %s: the game's libsteam_api has another version; SDK order\n", in->version);
		}
	}
	for (int k = 0; k < in->n; k++) {
		const struct smethod *m = &in->m[k];
		int idx = m->slot;
		if (idx < 0 && m->flat && may_probe) {
			flat++;
			char name[256];
			snprintf(name, sizeof name, "_%s", m->flat);
			g32 w = macho_find_any(name);
			if (w && host_lookup(name) != w) {		// a guest wrapper, not one of our stubs
				idx = probe(w);
				if (idx >= 0) probed++;
			}
		}
		if (idx < 0 && probed == 0 && m->slot < 0) idx = k;	// no wrappers in this game: JSON order
		if (idx < 0 || idx >= PROBE_SLOTS) continue;
		if (getenv("MAC32_STEAMDUMP")) fprintf(stderr, "[steamdump] %s %d %s\n", in->version, idx, m->name);
		if (!slot[idx]) slot[idx] = m;
		if (idx + 1 > n) n = idx + 1;
	}
	// methods the game's library has no wrapper for (SetTimelineGameMode...):
	// JSON order is vtable order, so put one at its JSON position when that
	// slot is free and a neighbour sits at its own JSON position too
	for (int k = 0; probed && k < in->n && k < PROBE_SLOTS; k++) {
		const struct smethod *m = &in->m[k];
		int placed = 0;
		for (int j = 0; j < n && !placed; j++) placed = slot[j] == m;
		if (placed || slot[k] || m->slot >= 0) continue;
		if ((k > 0 && slot[k - 1] == &in->m[k - 1]) || (k + 1 < in->n && slot[k + 1] == &in->m[k + 1])) {
			slot[k] = m;
			if (k + 1 > n) n = k + 1;
			if (getenv("MAC32_STEAMDUMP")) fprintf(stderr, "[steamdump] %s %d %s (by order)\n", in->version, k, m->name);
		}
	}
	if (flat && !probed)
		fprintf(stderr, "[mac32] steam: %s: this libsteam_api has no flat wrappers; layout taken from "
			"the SDK description and not verified\n", in->version);
	LOG("steam: %s: %d slots, %d placed by probing\n", in->version, n, probed);
	L->n = n;
	L->slot = slot;
	return L;
}

static g32 guest_vtable(const struct siface *in)
{
	struct layout *L = layout_for(in);
	if (L->vtable) return L->vtable;
	g32 vt = gcalloc((uint32_t)(L->n ? L->n : 1), 4);
	static const struct smethod unbridged = { "private", NULL, "X:o", 0, -1 };
	for (int k = 0; k < L->n; k++) {
		const struct smethod *m = L->slot[k] ? L->slot[k] : &unbridged;
		struct hfn *f = calloc(1, sizeof *f);
		char *nm = malloc(strlen(in->version) + strlen(m->name) + 24);
		sprintf(nm, "steam:%s::%s#%d", in->version, m->name, k);
		f->name = nm;
		f->kind = 'C';
		f->fn = (void *)steam_method;
		f->sig = m->sig;
		f->size = (uint32_t)k;
		f->ctx = m;
		((g32 *)G2H(vt))[k] = hfn_stub(f);
	}
	L->vtable = vt;
	return vt;
}

static g32 wrap_iface(void *host, const char *version)
{
	if (!host) return 0;
	const struct siface *in = find_iface(version);
	if (!in) {
		fprintf(stderr, "[mac32] steam: interface %s is not bridged; calls into it will stop the game\n", version);
		struct smethod *unknown = calloc(64, sizeof *unknown);
		struct siface *u = calloc(1, sizeof *u);
		for (int k = 0; k < 64; k++) {
			char *n = malloc(32);
			snprintf(n, 32, "method_%d", k);
			unknown[k] = (struct smethod){ n, NULL, "X:o", 0, k };
		}
		*u = (struct siface){ "unknown", strdup(version), 64, unknown };
		in = u;
	}
	pthread_mutex_lock(&lk);
	g32 g = hobj_wrap_block(host, 16, guest_vtable(in));
	pthread_mutex_unlock(&lk);
	LOG("steam: %s -> proxy %#x\n", version, g);
	return g;
}

// guest stack slot of 1-based parameter n (after this), given the signature
static uint32_t slot_of(const char *sig, int n)
{
	uint32_t s = 1;			// slot 0 is this
	const char *a = strchr(sig, ':') + 2;
	for (int i = 1; i < n; i++, a++) s += (*a == 'l' || *a == 'd') ? 2 : 1;
	return s;
}

// ---- server browser (ISteamMatchmakingServers) ---------------------------------
// The game passes its own response objects (C++ objects with i386 vtables)
// that Steam calls back as servers answer. Steam gets a host stand-in per
// object whose methods call the game's vtable slots.
enum { LIST_RESP, PING_RESP, PLAYERS_RESP, RULES_RESP };
struct rproxy { void **vtbl; g32 guest; };
#define GSLOT(p, k) (*(g32 *)G2H(*(g32 *)G2H((p)->guest) + 4 * (k)))

// gameserveritem_t: the same on both sides up to m_szGameTags; m_steamID
// (uint64) is 4-aligned on i386 (offset 364) and 8-aligned here (368)
enum { GSI_HEAD = 364, GSI_SIZE32 = 372 };
static g32 gsi_to_guest(const void *host)
{
	static g32 ring[64];
	static unsigned next;
	if (!host) return 0;
	g32 *slot = &ring[next++ % 64];
	if (!*slot) *slot = gcalloc(1, GSI_SIZE32);
	memcpy(G2H(*slot), host, GSI_HEAD);
	memcpy(G2H(*slot + GSI_HEAD), (const char *)host + 368, 8);
	return *slot;
}
static g32 gstr_tmp(const char *s)
{
	static __thread g32 buf[2];
	static __thread uint32_t cap[2];
	static __thread int which;
	int w = which++ & 1;
	uint32_t n = (uint32_t)strlen(s ? s : "") + 1;
	if (n > cap[w]) { gfree(buf[w]); cap[w] = n + 64; buf[w] = gmalloc(cap[w]); }
	memcpy(G2H(buf[w]), s ? s : "", n);
	return buf[w];
}
static void lr_responded(struct rproxy *p, void *req, int i) { gcall(GSLOT(p, 0), 3, p->guest, hobj_wrap(req), (uint32_t)i); }
static void lr_failed(struct rproxy *p, void *req, int i) { gcall(GSLOT(p, 1), 3, p->guest, hobj_wrap(req), (uint32_t)i); }
static void lr_complete(struct rproxy *p, void *req, int resp) { gcall(GSLOT(p, 2), 3, p->guest, hobj_wrap(req), (uint32_t)resp); }
static void pr_responded(struct rproxy *p, const void *item) { gcall(GSLOT(p, 0), 2, p->guest, gsi_to_guest(item)); }
static void pr_failed(struct rproxy *p) { gcall(GSLOT(p, 1), 1, p->guest); }
static void pl_add(struct rproxy *p, const char *name, int score, float played)
{
	uint32_t f;
	memcpy(&f, &played, 4);
	gcall(GSLOT(p, 0), 4, p->guest, gstr_tmp(name), (uint32_t)score, f);
}
static void pl_failed(struct rproxy *p) { gcall(GSLOT(p, 1), 1, p->guest); }
static void pl_complete(struct rproxy *p) { gcall(GSLOT(p, 2), 1, p->guest); }
static void ru_responded(struct rproxy *p, const char *k, const char *v)
{
	g32 gk = gstr_tmp(k), gv = gstr_tmp(v);
	gcall(GSLOT(p, 0), 3, p->guest, gk, gv);
}
static void ru_failed(struct rproxy *p) { gcall(GSLOT(p, 1), 1, p->guest); }
static void ru_complete(struct rproxy *p) { gcall(GSLOT(p, 2), 1, p->guest); }
static void *resp_vtables[4][3] = {
	{ (void *)lr_responded, (void *)lr_failed, (void *)lr_complete },
	{ (void *)pr_responded, (void *)pr_failed, NULL },
	{ (void *)pl_add, (void *)pl_failed, (void *)pl_complete },
	{ (void *)ru_responded, (void *)ru_failed, (void *)ru_complete },
};
static void *resp_proxy(g32 guest, int kind)
{
	if (!guest) return NULL;
	static struct { g32 guest; int kind; struct rproxy *p; } made[256];
	static int n;
	pthread_mutex_lock(&lk);
	for (int i = 0; i < n; i++)
		if (made[i].guest == guest && made[i].kind == kind) { pthread_mutex_unlock(&lk); return made[i].p; }
	struct rproxy *p = calloc(1, sizeof *p);
	p->vtbl = resp_vtables[kind];
	p->guest = guest;
	if (n < 256) made[n++] = (typeof(made[0])){ guest, kind, p };
	pthread_mutex_unlock(&lk);
	return p;
}

// returns 1 when it handled the call
static int server_browser(const struct smethod *m, void *fn, void *self, uint32_t *args, struct hres *r)
{
	const char *n = m->name;
	if (!strncmp(n, "Request", 7) && strstr(n, "ServerList")) {
		void *req;
		if (!strcmp(n, "RequestLANServerList")) {
			req = ((void *(*)(void *, uint32_t, void *))fn)(self, args[1], resp_proxy(args[2], LIST_RESP));
		} else {
			// (app, MatchMakingKeyValuePair_t **filters, count, response): the
			// pairs (two char[256]) are the same on both sides, the array is not
			uint32_t cnt = args[3];
			void **filters = cnt ? calloc(cnt, sizeof *filters) : NULL;
			for (uint32_t i = 0; i < cnt; i++) filters[i] = G2H(((g32 *)G2H(args[2]))[i]);
			req = ((void *(*)(void *, uint32_t, void **, uint32_t, void *))fn)(self, args[1], filters, cnt,
										 resp_proxy(args[4], LIST_RESP));
			free(filters);
		}
		r->rax = req ? hobj_wrap(req) : 0;
		return 1;
	}
	if (!strcmp(n, "GetServerDetails")) {
		void *item = ((void *(*)(void *, void *, int))fn)(self, hobj_unwrap(args[1]), (int)args[2]);
		r->rax = gsi_to_guest(item);
		return 1;
	}
	int kind = !strcmp(n, "PingServer") ? PING_RESP : !strcmp(n, "PlayerDetails") ? PLAYERS_RESP :
		   !strcmp(n, "ServerRules") ? RULES_RESP : -1;
	if (kind >= 0) {	// (ip, port, response) -> HServerQuery
		r->rax = (uint32_t)((int (*)(void *, uint32_t, uint16_t, void *))fn)(self, args[1], (uint16_t)args[2],
										      resp_proxy(args[3], kind));
		return 1;
	}
	return 0;
}

static void steam_method(struct hfn *h, uint32_t *args, struct hres *r)
{
	const struct smethod *m = h->ctx;
	if (strchr(m->sig, 'X') && !strstr(h->name, "SteamMatchMakingServers"))
		die("Steam method %s is not bridged yet (signature %s)", h->name, m->sig);
	void *self = hobj_unwrap(args[0]);
	void *fn = (*(void ***)self)[h->size];
	if (strstr(h->name, "SteamMatchMakingServers") && server_browser(m, fn, self, args, r)) return;
	if (strchr(m->sig, 'X')) die("Steam method %s is not bridged yet (signature %s)", h->name, m->sig);
	if (getenv("MAC32_STEAMARGS") && strstr(m->name, getenv("MAC32_STEAMARGS")))
		fprintf(stderr, "[steamargs] %s: %08x %08x %08x %08x %08x %08x\n", m->name, args[1], args[2], args[3], args[4], args[5], args[6]);
	if (m->sig[0] == 'I') {
		char s2[64];
		snprintf(s2, sizeof s2, "h%s", m->sig + 1);	// raw host pointer back
		call_sig(fn, s2, h->name, args, r);
		const char *ver = m->ver_arg ? G2H(args[slot_of(m->sig, m->ver_arg)]) : "?";
		r->rax = wrap_iface((void *)(uintptr_t)r->rax, ver);
		return;
	}
	call_sig(fn, m->sig, h->name, args, r);
}

// ---- steamclient exports -------------------------------------------------------
static void t_CreateInterface(uint32_t *args, struct hres *r)
{
	void *(*f)(const char *, int *) = sc_sym("CreateInterface");
	const char *v = G2H(A(0));
	void *o = f(v, A(1) ? G2H(A(1)) : NULL);
	LOG("steam: CreateInterface(%s) -> %p\n", v, o);
	RET(wrap_iface(o, v));
}
// CallbackMsg_t: {HSteamUser user; int id; uint8 *param; int size} (pointer 8 bytes on host)
struct host_msg { int32_t user, id; uint8_t *param; int32_t size; };
static __thread g32 cb_buf;
static __thread uint32_t cb_cap;
static void t_Steam_BGetCallback(uint32_t *args, struct hres *r)
{
	int (*f)(int32_t, struct host_msg *) = sc_sym("Steam_BGetCallback");
	struct host_msg m;
	int ok = f((int32_t)A(0), &m) & 0xff;
	if (ok) {
		if ((uint32_t)m.size > cb_cap) {
			gfree(cb_buf);
			cb_cap = (uint32_t)m.size + 256;
			cb_buf = gmalloc(cb_cap);
		}
		memcpy(G2H(cb_buf), m.param, (size_t)m.size);
		uint32_t *g = G2H(A(1));
		g[0] = (uint32_t)m.user; g[1] = (uint32_t)m.id; g[2] = cb_buf; g[3] = (uint32_t)m.size;
	}
	RET(ok);
}
static void t_Steam_FreeLastCallback(uint32_t *args, struct hres *r)
{
	int (*f)(int32_t) = sc_sym("Steam_FreeLastCallback");
	RET(f((int32_t)A(0)) & 0xff);
}
static void t_Steam_GetAPICallResult(uint32_t *args, struct hres *r)
{
	// pipe, SteamAPICall_t (2 words), void *buf, int size, int expected, bool *failed
	int (*f)(int32_t, uint64_t, void *, int, int, uint8_t *) = sc_sym("Steam_GetAPICallResult");
	uint64_t call = A(1) | (uint64_t)A(2) << 32;
	RET(f((int32_t)A(0), call, G2H(A(3)), (int)A(4), (int)A(5), A(6) ? G2H(A(6)) : NULL) & 0xff);
}
static void t_Steam_ReleaseThreadLocalMemory(uint32_t *args, struct hres *r)
{
	void (*f)(int) = sc_sym("Steam_ReleaseThreadLocalMemory");
	f(A(0) & 0xff);
	(void)r;
}
static void t_breakpad(uint32_t *args, struct hres *r) { (void)args; RET(0); }

// ---- the old global accessors -----------------------------------------------
// Games built with Steamworks 1.47 or older import SteamApps(), SteamUser()...
// from libsteam_api; newer libraries (Half-Life's is from 2026) export only
// the versioned SteamAPI_SteamApps_v008() style. Steam only appends methods to
// these interfaces, so the newest version serves an older caller.
static g32 call_guest(const char *const *names, int nargs, const uint32_t *args)
{
	for (; *names; names++) {
		g32 f = macho_find_any(*names);
		if (f) return (g32)gcallv(f, nargs, args, NULL);
	}
	return 0;
}
#define ACCESSOR(fn, ...) static void fn(uint32_t *args, struct hres *r) { \
	(void)args; static const char *const n[] = { __VA_ARGS__, NULL }; RET(call_guest(n, 0, NULL)); }
ACCESSOR(t_SteamApps, "_SteamAPI_SteamApps_v008")
ACCESSOR(t_SteamUser, "_SteamAPI_SteamUser_v023", "_SteamAPI_SteamUser_v022", "_SteamAPI_SteamUser_v021", "_SteamAPI_SteamUser_v020")
ACCESSOR(t_SteamHTTP, "_SteamAPI_SteamHTTP_v003")
ACCESSOR(t_SteamUtils, "_SteamAPI_SteamUtils_v010")
// the rest of the old accessors, on this libsteam_api's versioned ones
ACCESSOR(t_SteamMatchmaking, "_SteamAPI_SteamMatchmaking_v009")
ACCESSOR(t_SteamMatchmakingServers, "_SteamAPI_SteamMatchmakingServers_v002")
ACCESSOR(t_SteamNetworking, "_SteamAPI_SteamNetworking_v006")
ACCESSOR(t_SteamRemoteStorage, "_SteamAPI_SteamRemoteStorage_v016")
ACCESSOR(t_SteamScreenshots, "_SteamAPI_SteamScreenshots_v003")
ACCESSOR(t_SteamUGC, "_SteamAPI_SteamUGC_v016")
ACCESSOR(t_SteamAppList, "_SteamAPI_SteamAppList_v001")
ACCESSOR(t_SteamController, "_SteamAPI_SteamController_v008")
ACCESSOR(t_SteamMusic, "_SteamAPI_SteamMusic_v001")
ACCESSOR(t_SteamMusicRemote, "_SteamAPI_SteamMusicRemote_v001")
ACCESSOR(t_SteamHTMLSurface, "_SteamAPI_SteamHTMLSurface_v005")
ACCESSOR(t_SteamInventory, "_SteamAPI_SteamInventory_v003")
ACCESSOR(t_SteamVideo, "_SteamAPI_SteamVideo_v002")
ACCESSOR(t_SteamParentalSettings, "_SteamAPI_SteamParentalSettings_v001")
ACCESSOR(t_SteamGameServerUtils, "_SteamAPI_SteamGameServerUtils_v010")
ACCESSOR(t_SteamGameServerNetworking, "_SteamAPI_SteamGameServerNetworking_v006")
ACCESSOR(t_SteamGameServerStats, "_SteamAPI_SteamGameServerStats_v001")
ACCESSOR(t_SteamGameServerHTTP, "_SteamAPI_SteamGameServerHTTP_v003")
ACCESSOR(t_SteamGameServerUGC, "_SteamAPI_SteamGameServerUGC_v016")
ACCESSOR(t_SteamGameServerInventory, "_SteamAPI_SteamGameServerInventory_v003")
ACCESSOR(t_SteamUserStats, "_SteamAPI_SteamUserStats_v013", "_SteamAPI_SteamUserStats_v012", "_SteamAPI_SteamUserStats_v011")
// ISteamFriends 017 has six calls before HasFriend that 014 lacks (steam level,
// five friend groups), so Half-Life's SteamFriends() callers (avatars at slot
// 28) get the 014 layout, not 017's
static void t_SteamFriends(uint32_t *args, struct hres *r)
{
	(void)args;
	static g32 user, find, ver;
	if (!find) {
		user = macho_find_any("_SteamAPI_GetHSteamUser");
		find = macho_find_any("_SteamInternal_FindOrCreateUserInterface");
		ver = gstrdup("SteamFriends014");
		if (!user || !find) die("this libsteam_api cannot make a SteamFriends014 interface");
	}
	uint32_t h = (uint32_t)gcall(user, 0);
	RET(h ? (uint32_t)gcall(find, 2, h, ver) : 0);	// libsteam_api keeps one per user
}
// ISteamGameServer changed order in 013/014, so a game that imports the
// old SteamGameServer() accessor gets the version its SDK had: 012
static void t_SteamGameServer(uint32_t *args, struct hres *r)
{
	(void)args;
	static g32 user, find, ver;
	if (!find) {
		user = macho_find_any("_SteamGameServer_GetHSteamUser");
		find = macho_find_any("_SteamInternal_FindOrCreateGameServerInterface");
		ver = gstrdup("SteamGameServer012");
		if (!user || !find) die("this libsteam_api cannot make a SteamGameServer012 interface");
	}
	uint32_t h = (uint32_t)gcall(user, 0);
	RET(h ? (uint32_t)gcall(find, 2, h, ver) : 0);	// libsteam_api keeps one per user
}
// old SteamGameServer_Init(ip, steamPort, gamePort, queryPort, mode, version)
// has the arguments of the new SteamInternal_GameServer_Init
static void t_SteamGameServer_Init(uint32_t *args, struct hres *r)
{
	static const char *const n[] = { "_SteamInternal_GameServer_Init", NULL };
	RET(call_guest(n, 6, args) & 0xff);
}

static struct hfn sc[] = {
	R("_SteamMatchmaking", t_SteamMatchmaking),
	R("_SteamMatchmakingServers", t_SteamMatchmakingServers),
	R("_SteamNetworking", t_SteamNetworking),
	R("_SteamRemoteStorage", t_SteamRemoteStorage),
	R("_SteamScreenshots", t_SteamScreenshots),
	R("_SteamUGC", t_SteamUGC),
	R("_SteamAppList", t_SteamAppList),
	R("_SteamController", t_SteamController),
	R("_SteamMusic", t_SteamMusic),
	R("_SteamMusicRemote", t_SteamMusicRemote),
	R("_SteamHTMLSurface", t_SteamHTMLSurface),
	R("_SteamInventory", t_SteamInventory),
	R("_SteamVideo", t_SteamVideo),
	R("_SteamParentalSettings", t_SteamParentalSettings),
	R("_SteamGameServerUtils", t_SteamGameServerUtils),
	R("_SteamGameServerNetworking", t_SteamGameServerNetworking),
	R("_SteamGameServerStats", t_SteamGameServerStats),
	R("_SteamGameServerHTTP", t_SteamGameServerHTTP),
	R("_SteamGameServerUGC", t_SteamGameServerUGC),
	R("_SteamGameServerInventory", t_SteamGameServerInventory),
	R("_SteamApps", t_SteamApps), R("_SteamUser", t_SteamUser), R("_SteamFriends", t_SteamFriends),
	R("_SteamHTTP", t_SteamHTTP), R("_SteamUtils", t_SteamUtils), R("_SteamUserStats", t_SteamUserStats),
	R("_SteamGameServer", t_SteamGameServer), R("_SteamGameServer_Init", t_SteamGameServer_Init),
	R("_mac32steam_CreateInterface", t_CreateInterface),
	R("_mac32steam_Steam_BGetCallback", t_Steam_BGetCallback),
	R("_mac32steam_Steam_FreeLastCallback", t_Steam_FreeLastCallback),
	R("_mac32steam_Steam_GetAPICallResult", t_Steam_GetAPICallResult),
	R("_mac32steam_Steam_ReleaseThreadLocalMemory", t_Steam_ReleaseThreadLocalMemory),
	R("_mac32steam_Breakpad_SteamMiniDumpInit", t_breakpad),
	R("_mac32steam_Breakpad_SteamSetAppID", t_breakpad),
	R("_mac32steam_Breakpad_SteamSetSteamID", t_breakpad),
	R("_mac32steam_Breakpad_SteamWriteMiniDumpSetComment", t_breakpad),
	R("_mac32steam_Breakpad_SteamWriteMiniDumpUsingExceptionInfoWithBuildId", t_breakpad),
};

// dlsym(STEAM_HANDLE, name) lands here
g32 steamclient_sym(const char *name)
{
	char n[256];
	snprintf(n, sizeof n, "_mac32steam_%s", name);
	g32 a = host_lookup(n);
	if (!a) fprintf(stderr, "[mac32] steam: libsteam_api asked steamclient for %s, which is not bridged\n", name);
	return a;
}

void thunks_steam_init(void) { REGISTER(sc); }
