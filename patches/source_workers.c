// The Source engine's worker threads start on a job at once.
//
// A worker of CThreadPool gets work from three places: the queue all workers share, a queue of
// its own, and calls to the thread. On Windows it sleeps on all three at once. The Mac version
// waits for one after the other, up to 100 ms for the first, and a queue gives its signal only
// when it was empty. So a job often waits until the thread that asked for it gives up and does
// the work itself, and several jobs in a row wake one worker. Here a worker sleeps until any job
// is added, at most 10 ms, and each job wakes one.
// From 32Silicon by Jackson Dam, https://github.com/JacksonDam/32Silicon (MIT),
// src/fixes/source_workers.c; its license is in third_party/LICENSE-32Silicon.txt.
#include "../src/patches.h"
#include <pthread.h>
#include <string.h>
#include <time.h>

struct sleeper {
	struct sleeper *next;
	pthread_cond_t wake;
	uint32_t event;
	int woken;
};
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static struct sleeper *sleepers;
static uint64_t added;			// how many jobs so far
static __thread uint64_t seen;		// and how many when this worker last looked
static g32 set_event;			// CThreadEvent::Set

static void t_wait_for_work(uint32_t *args, struct hres *r)
{
	const struct timespec at_most = { 0, 10 * 1000000 };
	pthread_mutex_lock(&lock);
	if (seen == added) {
		struct sleeper me = { sleepers, PTHREAD_COND_INITIALIZER, A(0), 0 };
		sleepers = &me;
		while (!me.woken && !pthread_cond_timedwait_relative_np(&me.wake, &lock, &at_most)) {}
		struct sleeper **at = &sleepers;
		while (*at != &me) at = &(*at)->next;
		*at = me.next;
		pthread_cond_destroy(&me.wake);
	}
	seen = added;
	pthread_mutex_unlock(&lock);
	RET(1);
}

static void wake(struct sleeper *s)
{
	s->woken = 1;
	pthread_cond_signal(&s->wake);
}

static void t_job_added(uint32_t *args, struct hres *r)
{
	const g32 event = A(0);
	gcall(set_event, 1, event);
	int shared = 0;
	pthread_mutex_lock(&lock);
	added++;
	for (struct sleeper *s = sleepers; s; s = s->next) {
		if (s->event != event) continue;
		shared = 1;
		if (s->woken) continue;
		wake(s);
		break;
	}
	if (!shared)		// one worker's own queue: they all look
		for (struct sleeper *s = sleepers; s; s = s->next) wake(s);
	pthread_mutex_unlock(&lock);
	RET(1);
}
static struct hfn h_wait = R("Source engine: wait for work (mac32 patch)", t_wait_for_work);
static struct hfn h_added = R("Source engine: a job was added (mac32 patch)", t_job_added);

static g32 called(g32 at)
{
	int32_t rel;
	memcpy(&rel, G2H(at + 1), 4);
	return *(uint8_t *)G2H(at) == 0xe8 ? at + 5 + (g32)rel : 0;
}
static void call(g32 at, struct hfn *h)
{
	const uint32_t rel = hfn_stub(h) - (at + 5);
	memcpy(G2H(at + 1), &rel, 4);
}

// offsets from the start of CJobThread::Run and CJobQueue::Push
struct where { uint32_t idle, wait, skip, signal; };
static int patch(struct image *img, const struct where *w)
{
	const g32 run = macho_local_sym(img, "__ZN10CJobThread3RunEv");
	const g32 push = macho_local_sym(img, "__ZN9CJobQueue4PushEP4CJobi");
	if (!run || !push) return 0;
	set_event = called(run + w->idle);
	const uint8_t *skip = G2H(push + w->skip);
	if (!set_event || !called(run + w->wait) || called(push + w->signal) != set_event || skip[0] != 0x75 ||
	    push + w->skip + 2 + skip[1] != push + w->signal + 5) return 0;
	call(run + w->wait, &h_wait);
	call(push + w->signal, &h_added);
	memset(G2H(push + w->skip), 0x90, 2);	// signal for a queue that is not empty too
	return 1;
}
static int apply_2024(struct image *img)
{
	return patch(img, &(struct where){ .idle = 0x2b, .wait = 0x84, .skip = 0x193, .signal = 0x19b });
}
static int apply_portal2(struct image *img)
{
	return patch(img, &(struct where){ .idle = 0x25, .wait = 0x76, .skip = 0x150, .signal = 0x15b });
}

const struct guest_patch patch_source2024_workers = {
	.library = "libvstdlib.dylib",
	.sha256 = "0305b99d8d3ce20b47aa07356cced03c3e9383be9b20b06cd474c75a7e2a079f",
	.game = "Half-Life 2, Portal (Nov 25 2024 builds)",
	.what = "worker threads start on a job at once",
	.apply = apply_2024,
};
const struct guest_patch patch_portal2_workers = {
	.library = "libvstdlib.dylib",
	.sha256 = "23197c1814e24e3b0afdb17fe602df743bc4f805c4017674b7945a123342b77c",
	.game = "Portal 2",
	.what = "worker threads start on a job at once",
	.apply = apply_portal2,
};
