/* showdesktop: "Click wallpaper to reveal desktop" for pearOS (the WindowManager.app side).
 *
 * macOS 14+: a click on an empty part of the desktop moves every window of every application to the edge of the screen (the desktop shows), a
 * second click on the desktop brings them back.  The preference is com.apple.WindowManager EnableStandardClickToShowDesktop (Boolean, absent = YES =
 * "Always" in System Settings > Desktop & Dock; NO = "Only in Stage Manager", and Stage Manager does not exist on pearOS).
 * On the Mac AppKit sends -notifyClickDidEndOnDesktopBackgroundWindow: to WindowManager (WMXPCServerInterface of com.apple.windowmanager.server)
 * when a click ends on the desktop background window; our AppKit has no WindowManagement client, so the Finder's desktop view posts the notify(3)
 * name below instead (the same event: the mouse button went up on the desktop, nothing was dragged).  Notify name: OURS, not Apple's.
 *
 * The window server lets this process (executable WindowManager) change the windows of every connection (WindowServer wsd.c conn_is_dock).
 * Hidden windows: level 0 .. 8 (normal, floating, torn off menu, modal panel), on screen.  The desktop icons (-2147483603), widgets
 * (-2147483601), Dock (20), menu bar (24) and everything else stay.
 * Own code, BSD-2-Clause. */
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
#define RTLD_NOW 0x2
#define RTLD_DEFAULT ((void *)-2)
typedef struct dispatch_queue_s *dispatch_queue_t;
typedef uint64_t dispatch_time_t;
extern struct dispatch_queue_s _dispatch_main_q;
extern dispatch_time_t dispatch_time(dispatch_time_t when, int64_t delta);
extern void dispatch_after(dispatch_time_t when, dispatch_queue_t queue, void (^block)(void));
extern uint32_t notify_register_dispatch(const char *name, int *token, dispatch_queue_t queue, void (^handler)(int token));
extern int dprintf(int fd, const char *fmt, ...);
extern int vdprintf(int fd, const char *fmt, va_list ap);
extern char *getenv(const char *);
#define NOW 0ull
#define MS(n) ((int64_t)(n) * 1000000)

#define WM_DESKTOP_CLICK "com.apple.WindowManager.desktopBackgroundClickEnd"
#define MAXWIN 256
#define STEPS 14			/* 14 frames of 28 ms: 0.4 s, the VM draws 9 to 20 frames a second */
#define STEP_MS 28
#define SLIVER 48			/* how much of a hidden window stays on the screen (points).  NOT measured on a Mac: documented in docs/development/DESKTOP-REVEAL.md */

typedef struct { double x, y; } Pt;
typedef struct { double x, y, w, h; } Rc;
typedef struct { uint32_t wid; Pt from, to; int follower; } Mv;		/* follower: it moves with another window of the list (WindowServer ordering group), never moved on its own */

static int (*f_cid)(void);
static int (*f_onscreen)(int cid, int owner, int max, uint32_t *list, int *count);
static int (*f_bounds)(int cid, uint32_t wid, Rc *r);
static int (*f_level)(int cid, uint32_t wid, int *level);
static int (*f_move)(int cid, uint32_t wid, const Pt *p);
typedef struct { double a, b, c, d, tx, ty; } Tf;
static int (*f_transform)(int cid, uint32_t wid, Tf t);
static int (*f_owner)(int cid, uint32_t wid, int *owner);
static int (*f_alpha)(int cid, uint32_t wid, float *alpha);
static Rc (*f_dbounds)(uint32_t);
static uint32_t (*f_mainid)(void);
static int (*f_boolpref)(void *key, void *app, unsigned char *valid);
static void *(*f_cfstr)(void *alloc, const char *s, uint32_t enc);
static int (*f_sync)(void *app);

static int logging;
static void L(const char *fmt, ...) { if (!logging) return; va_list a; va_start(a, fmt); dprintf(2, "WindowManager: "); vdprintf(2, fmt, a); dprintf(2, "\n"); va_end(a); }

static int hidden;			/* the desktop is revealed */
static Mv hid[MAXWIN]; static int nhid;
static int anim_gen;			/* a newer animation makes older steps stop */
static uint32_t front_at_hide;		/* the topmost shown window at the moment the windows went away */
static uint64_t hide_tick;

static int init_sky(void)
{
	static int done, ok; if (done) return ok; done = 1;
	dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW);
	dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW);
	dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW);
	void (*ini)(void) = dlsym(RTLD_DEFAULT, "CGSInitialize"); if (ini) ini();
	f_cid = dlsym(RTLD_DEFAULT, "SLSMainConnectionID"); f_onscreen = dlsym(RTLD_DEFAULT, "SLSGetOnScreenWindowList");
	f_bounds = dlsym(RTLD_DEFAULT, "SLSGetWindowBounds"); f_level = dlsym(RTLD_DEFAULT, "SLSGetWindowLevel"); f_move = dlsym(RTLD_DEFAULT, "SLSMoveWindow");
	f_transform = dlsym(RTLD_DEFAULT, "SLSSetWindowTransform"); f_owner = dlsym(RTLD_DEFAULT, "SLSGetWindowOwner"); f_alpha = dlsym(RTLD_DEFAULT, "SLSGetWindowAlpha");
	f_dbounds = dlsym(RTLD_DEFAULT, "CGDisplayBounds"); f_mainid = dlsym(RTLD_DEFAULT, "CGMainDisplayID");
	f_boolpref = dlsym(RTLD_DEFAULT, "CFPreferencesGetAppBooleanValue"); f_cfstr = dlsym(RTLD_DEFAULT, "CFStringCreateWithCString"); f_sync = dlsym(RTLD_DEFAULT, "CFPreferencesAppSynchronize");
	ok = f_cid && f_onscreen && f_bounds && f_level && (f_move || f_transform);
	L("skylight: cid %d onscreen %p bounds %p level %p move %p display %p pref %p", f_cid ? f_cid() : -1, f_onscreen, f_bounds, f_level, f_move, f_dbounds, f_boolpref);
	return ok;
}

static Rc screen(void)
{
	Rc r = { 0, 0, 1280, 800 };
	if (f_dbounds && f_mainid) { Rc d = f_dbounds(f_mainid()); if (d.w >= 64 && d.h >= 64) r = d; }
	return r;
}

/* the preference: absent = YES */
static int click_enabled(void)
{
	if (!f_boolpref || !f_cfstr) return 1;
	unsigned char valid = 0;
	void *key = f_cfstr(0, "EnableStandardClickToShowDesktop", 0x08000100), *app = f_cfstr(0, "com.apple.WindowManager", 0x08000100);
	if (f_sync) f_sync(app);			/* the Finder / System Settings write it in another process: read it again */
	int v = f_boolpref(key, app, &valid);
	return valid ? v != 0 : 1;
}

/* the windows that go away: on screen, level 0..8, not the size of the screen */
static int verbose;
static int collect(Mv *out, int max, uint32_t *front)
{
	uint32_t ids[MAXWIN]; int n = 0, c = f_cid(), k = 0; Rc s = screen();
	if (f_onscreen(c, 0, MAXWIN, ids, &n) != 0) return 0;
	if (front) *front = 0;
	for (int i = 0; i < n && k < max; i++) {
		int lv = 0; Rc b;
		if (f_level(c, ids[i], &lv) != 0 || lv < 0 || lv > 8) { if (verbose) L("  skip %u: level %d", ids[i], lv); continue; }
		if (f_bounds(c, ids[i], &b) != 0 || b.w < 80 || b.h < 80) { if (verbose) L("  skip %u: size %gx%g", ids[i], b.w, b.h); continue; }			/* the bar-like and tiny windows of the system (menu bar pieces, Dock helpers) stay */
		if (b.w >= s.w && b.h >= s.h) continue;
		int ow = -1; float al = 1;
		/* an AppKit window shows as two windows of the window server with the same bounds: the application's own (alpha 0) and one owned by the window server (owner 0) that carries the picture; both move */
		if (f_owner) f_owner(c, ids[i], &ow);
		if (f_alpha) f_alpha(c, ids[i], &al);
		if (verbose) L("  window %u owner %d level %d alpha %g at %g,%g %gx%g", ids[i], ow, lv, (double)al, b.x, b.y, b.w, b.h);
		if (front && !*front) *front = ids[i];
		out[k].wid = ids[i]; out[k].from = (Pt){ b.x, b.y }; out[k].to = out[k].from; out[k].follower = 0;
		/* the nearest side edge of the screen (windows slide left or right, as on the Mac: the menu bar and the Dock keep the top and the bottom) */
		double cx = b.x + b.w / 2 - (s.x + s.w / 2);
		out[k].to.x = cx < 0 ? s.x - b.w + SLIVER : s.x + s.w - SLIVER;
		k++;
	}
	return k;
}

static double ease(double t) { double u = 1 - t; return 1 - u * u * u; }		/* ease out */

/* Moving a window also moves the windows that hang on it (WindowServer ordering parent / child groups: the picture, shadow and glass windows of an AppKit window).  Those must not be moved on their own: the
 * first frame finds them (a window of the list that moved with the one just moved is a follower), and only the others are moved from then on. */
static void place(int forward, double t, int detect)
{
	int c = f_cid(); Rc before[MAXWIN];
	if (f_transform) {			/* the way WindowManager moves windows for Mission Control and Show Desktop: a translation of the window's picture, the frame (what the application knows) does not change, so nothing has to be put back */
		double p = forward ? t : 1 - t;
		for (int m = 0; m < nhid; m++) { Tf x = { 1, 0, 0, 1, (hid[m].to.x - hid[m].from.x) * p, (hid[m].to.y - hid[m].from.y) * p }; f_transform(c, hid[m].wid, x); }
		return;
	}
	for (int m = 0; m < nhid; m++) {
		if (detect) for (int k = 0; k < nhid; k++) if (f_bounds(c, hid[k].wid, &before[k]) != 0) before[k].x = before[k].y = -1e9;
		if (hid[m].follower) continue;
		Pt a = forward ? hid[m].from : hid[m].to, b = forward ? hid[m].to : hid[m].from;
		Pt p = { (double)(int)(a.x + (b.x - a.x) * t), (double)(int)(a.y + (b.y - a.y) * t) };
		f_move(c, hid[m].wid, &p);
		if (detect) for (int k = 0; k < nhid; k++) {
			Rc now; if (k == m || hid[k].follower || f_bounds(c, hid[k].wid, &now) != 0) continue;
			if ((int)now.x != (int)before[k].x || (int)now.y != (int)before[k].y) { hid[k].follower = 1; L("  window %u follows window %u", hid[k].wid, hid[m].wid); }
		}
	}
}

static void step(int gen, int i, int forward)
{
	if (gen != anim_gen) return;
	place(forward, ease((double)i / STEPS), forward && i == 1);
	if (i < STEPS) dispatch_after(dispatch_time(NOW, MS(STEP_MS)), &_dispatch_main_q, ^{ step(gen, i + 1, forward); });
}

static void watch(int gen);
static void reveal_off(const char *why);

static void reveal_on(void)
{
	verbose = 1; nhid = collect(hid, MAXWIN, &front_at_hide); verbose = 0;
	if (nhid == 0) { L("no window to hide"); return; }
	hidden = 1; anim_gen++; hide_tick = 0;
	L("hide %d windows (front %u)", nhid, front_at_hide);
	step(anim_gen, 1, 1);
	int g = anim_gen;
	dispatch_after(dispatch_time(NOW, MS(1200)), &_dispatch_main_q, ^{ watch(g); });
}

/* a window that was not hidden appears on screen, or another window is now in front: an application came to the front (a click on its Dock tile,
 * Command-Tab, a new window): the windows come back, as on the Mac */
static void watch(int gen)
{
	if (gen != anim_gen || !hidden) return;
	Mv now[MAXWIN]; uint32_t front = 0; int n = collect(now, MAXWIN, &front), changed = front != front_at_hide;
	for (int i = 0; i < n && !changed; i++) {
		int known = 0; for (int m = 0; m < nhid; m++) if (hid[m].wid == now[i].wid) known = 1;
		if (!known) changed = 1;
	}
	if (changed) { reveal_off("a window came to the front"); return; }
	dispatch_after(dispatch_time(NOW, MS(250)), &_dispatch_main_q, ^{ watch(gen); });
}

static void reveal_off(const char *why)
{
	if (!hidden) return;
	L("show %d windows again: %s", nhid, why);
	hidden = 0; anim_gen++; step(anim_gen, 1, 0);
}

static void on_click(void)
{
	if (!init_sky()) { L("no SkyLight"); return; }
	if (!click_enabled()) { L("click to show desktop is off"); return; }
	if (hidden) reveal_off("second click"); else reveal_on();
}

static void register_click(int tries)
{
	static int token;
	uint32_t rc = notify_register_dispatch(WM_DESKTOP_CLICK, &token, &_dispatch_main_q, ^(int t) { (void)t; on_click(); });
	L("showdesktop: %s registered (%u)", WM_DESKTOP_CLICK, rc);
	if (rc != 0 && tries > 0) dispatch_after(dispatch_time(NOW, MS(2000)), &_dispatch_main_q, ^{ register_click(tries - 1); });		/* notifyd not there yet (it starts with the session) */
}

/* called by the program at start (main queue) */
void wm_showdesktop_start(void)
{
	logging = getenv("WM_LOG") != 0;
	register_click(60);
}
