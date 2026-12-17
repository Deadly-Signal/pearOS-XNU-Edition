/*
 * Socket-backed, listen-only CGEvent taps for pearOS's WindowServer.
 *
 * The public API describes a CFMachPort, but the pearOS compositor transport
 * is a Unix-domain socket. The returned CFData is an opaque retained handle;
 * callers install its source with CGEventTapCreateRunLoopSource().
 */
#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "ws_evrec.h"

#define PEAROS_TAP_NOTE_DATA 0x54415044u
#define PEAROS_TAP_DATA_MAX 768

typedef struct {
	int (*create)(uint32_t, uint32_t, uint32_t, uint32_t, void **, uint32_t *);
	int (*eventFD)(void *);
	int (*nextNotification)(void *, int, uint32_t *, uint8_t *, uint32_t *);
	int (*acknowledge)(void *, uint32_t, uint32_t);
	int (*enable)(void *, uint32_t, bool);
	int (*isEnabled)(void *, uint32_t, bool *);
	void (*destroy)(void *, uint32_t);
} pd_tap_api;

typedef struct {
	atomic_uint references;
	atomic_bool closing;
	pthread_mutex_t lock;
	unsigned activeCallbacks;
	bool cleanupStarted;
	atomic_bool enabled;
	void *connection;
	uint32_t tapID;
	CGEventMask mask;
	CGEventTapCallBack callback;
	void *userInfo;
	CFRunLoopSourceRef source;
	dispatch_source_t readSource;
} pd_event_tap;

static pd_tap_api gTapAPI;
static pthread_once_t gTapAPIOnce = PTHREAD_ONCE_INIT;

static void PDResolveTapAPI(void)
{
	void *framework = dlopen(
		"/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
		RTLD_LAZY);
	if (!framework) {
		framework = dlopen(
			"/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
			RTLD_LAZY);
	}
	if (!framework) return;

	gTapAPI.create = (int (*)(uint32_t, uint32_t, uint32_t, uint32_t, void **, uint32_t *))
		dlsym(framework, "WSEventTapCreate");
	gTapAPI.eventFD = (int (*)(void *))
		dlsym(framework, "WSEventTapEventFD");
	gTapAPI.nextNotification = (int (*)(void *, int, uint32_t *, uint8_t *, uint32_t *))
		dlsym(framework, "WSEventTapNextNotification");
	gTapAPI.acknowledge = (int (*)(void *, uint32_t, uint32_t))
		dlsym(framework, "WSEventTapAcknowledge");
	gTapAPI.enable = (int (*)(void *, uint32_t, bool))
		dlsym(framework, "WSEventTapEnable");
	gTapAPI.isEnabled = (int (*)(void *, uint32_t, bool *))
		dlsym(framework, "WSEventTapIsEnabled");
	gTapAPI.destroy = (void (*)(void *, uint32_t))
		dlsym(framework, "WSEventTapDestroy");
}

static bool PDHasTapAPI(void)
{
	pthread_once(&gTapAPIOnce, PDResolveTapAPI);
	return gTapAPI.create && gTapAPI.eventFD && gTapAPI.nextNotification &&
		gTapAPI.acknowledge && gTapAPI.enable && gTapAPI.isEnabled &&
		gTapAPI.destroy;
}

static void PDReleaseTapState(pd_event_tap *state)
{
	if (atomic_fetch_sub_explicit(&state->references, 1,
		memory_order_acq_rel) != 1) return;
	pthread_mutex_destroy(&state->lock);
	free(state);
}

static pd_event_tap *PDRetainTapState(pd_event_tap *state)
{
	atomic_fetch_add_explicit(&state->references, 1, memory_order_relaxed);
	return state;
}

static const void *PDRetainTapContext(const void *info)
{
	pd_event_tap *state = (pd_event_tap *)info;
	PDRetainTapState(state);
	return info;
}

static void PDReleaseTapContext(const void *info)
{
	PDReleaseTapState((pd_event_tap *)info);
}

static void PDFinishTapClose(pd_event_tap *state)
{
	CFRunLoopSourceRef source = NULL;
	dispatch_source_t readSource = NULL;
	void *connection = NULL;
	uint32_t tapID = 0;

	pthread_mutex_lock(&state->lock);
	if (!atomic_load_explicit(&state->closing, memory_order_acquire) ||
		state->activeCallbacks || state->cleanupStarted) {
		pthread_mutex_unlock(&state->lock);
		return;
	}
	state->cleanupStarted = true;
	source = state->source;
	readSource = state->readSource;
	connection = state->connection;
	tapID = state->tapID;
	state->source = NULL;
	state->readSource = NULL;
	state->connection = NULL;
	pthread_mutex_unlock(&state->lock);

	/* Stop delivery and break the source's state retain before closing its
	 * dedicated WindowServer connection. */
	if (readSource) {
		dispatch_source_cancel(readSource);
		dispatch_release(readSource);
	}
	if (source) {
		CFRunLoopSourceInvalidate(source);
		CFRelease(source);
	}
	if (connection) gTapAPI.destroy(connection, tapID);
}

static void PDRequestTapClose(pd_event_tap *state)
{
	atomic_store_explicit(&state->closing, true, memory_order_release);
	PDFinishTapClose(state);
}

static void PDDeallocateTapBytes(void *bytes, void *info)
{
	(void)info;
	pd_event_tap *state = bytes;
	PDRequestTapClose(state);
	PDReleaseTapState(state); /* release the handle's state reference */
}

static CFMutableDictionaryRef PDCreateEventFromTapRecord(const uint8_t *bytes,
	size_t length)
{
	ws_evrec record;
	if (ws_evrec_parse(bytes, length, &record) != 0) return NULL;
	int type = ws_evrec_type(&record);
	if (type < 0) return NULL;

	CFMutableDictionaryRef event = PDCreateDict();
	CFMutableDictionaryRef integers = PDCreateDict();
	CFMutableDictionaryRef doubles = PDCreateDict();
	if (!event || !integers || !doubles) {
		if (event) CFRelease(event);
		if (integers) CFRelease(integers);
		if (doubles) CFRelease(doubles);
		return NULL;
	}

	float x = 0, y = 0;
	if (ws_evrec_location(&record, &x, &y) == 0) {
		PDSetDouble(event, PD_KEY_LOCATION_X, x);
		PDSetDouble(event, PD_KEY_LOCATION_Y, y);
	}
	PDSetInt(event, PD_KEY_TYPE, type);
	PDSetInt(event, PD_KEY_TIMESTAMP, (int64_t)ws_evrec_timestamp(&record));
	PDSetInt(event, PD_KEY_FLAGS, ws_evrec_flags(&record));

	for (int i = 0; i < record.n; i++) {
		const ws_evfield *field = &record.f[i];
		CFNumberRef key = PDFieldKey((CGEventField)field->id);
		CFNumberRef value = NULL;
		CFMutableDictionaryRef table = integers;
		if (field->kind == 1) {
			int64_t integer;
			if (field->wide) {
				uint64_t raw = ((uint64_t)field->v[0] << 32) | field->v[1];
				memcpy(&integer, &raw, sizeof integer);
			} else {
				integer = (int32_t)field->v[0];
			}
			value = CFNumberCreate(NULL, kCFNumberSInt64Type, &integer);
		} else {
			double number;
			table = doubles;
			if (field->wide) {
				uint64_t raw = ((uint64_t)field->v[0] << 32) | field->v[1];
				memcpy(&number, &raw, sizeof number);
			} else {
				float single;
				memcpy(&single, &field->v[0], sizeof single);
				number = single;
			}
			value = CFNumberCreate(NULL, kCFNumberDoubleType, &number);
		}
		if (key && value) CFDictionarySetValue(table, key, value);
		if (key) CFRelease(key);
		if (value) CFRelease(value);
	}

	CFDictionarySetValue(event, PD_KEY_INTEGERS, integers);
	CFDictionarySetValue(event, PD_KEY_DOUBLES, doubles);
	CFRelease(integers);
	CFRelease(doubles);
	return event;
}

static void PDTapDrainNotifications(pd_event_tap *state)
{
	pthread_mutex_lock(&state->lock);
	if (atomic_load_explicit(&state->closing, memory_order_acquire)) {
		pthread_mutex_unlock(&state->lock);
		return;
	}
	state->activeCallbacks++;
	pthread_mutex_unlock(&state->lock);

	uint8_t data[PEAROS_TAP_DATA_MAX];
	uint32_t noteType = 0, length = 0;
	while (!atomic_load_explicit(&state->closing, memory_order_acquire) &&
		gTapAPI.nextNotification(state->connection, 0, &noteType, data, &length) > 0) {
		if (noteType != PEAROS_TAP_NOTE_DATA || length < 24) continue;

		uint32_t sequence, tapID, eventLength;
		memcpy(&sequence, data + 4, sizeof sequence);
		memcpy(&tapID, data + 8, sizeof tapID);
		memcpy(&eventLength, data + 20, sizeof eventLength);
		if (tapID != state->tapID) continue;
		if (eventLength > length - 24) {
			(void)gTapAPI.acknowledge(state->connection, state->tapID, sequence);
			continue;
		}

		CFMutableDictionaryRef event = PDCreateEventFromTapRecord(data + 24,
			eventLength);
		if (event) {
			CGEventType type = CGEventGetType((CGEventRef)event);
			if (type < 32 &&
				((state->mask >> type) & 1) && state->callback) {
				/* Listen-only taps observe but never replace or suppress input. */
				(void)state->callback(NULL, type, (CGEventRef)event,
					state->userInfo);
			}
			CFRelease(event);
		}
		/* Ack malformed records as well as successfully delivered records so
		 * one bad event cannot stall the compositor's pointer-motion window. */
		(void)gTapAPI.acknowledge(state->connection, state->tapID, sequence);
	}

	pthread_mutex_lock(&state->lock);
	state->activeCallbacks--;
	bool closing = atomic_load_explicit(&state->closing, memory_order_acquire);
	pthread_mutex_unlock(&state->lock);
	if (closing) {
		PDFinishTapClose(state);
	}
}

static void PDTapRunLoopSourcePerform(void *info)
{
	(void)info;
}

CFMachPortRef CGEventTapCreate(CGEventTapLocation tap,
	CGEventTapPlacement place, CGEventTapOptions options,
	CGEventMask eventsOfInterest, CGEventTapCallBack callback, void *userInfo)
{
	if (!callback || options != kCGEventTapOptionListenOnly ||
		(tap != kCGSessionEventTap && tap != kCGAnnotatedSessionEventTap) ||
		(place != kCGHeadInsertEventTap && place != kCGTailAppendEventTap) ||
		(eventsOfInterest >> 32) != 0 ||
		!PDHasTapAPI()) return NULL;

	void *connection = NULL;
	uint32_t tapID = 0;
	int rc = gTapAPI.create((uint32_t)tap, (uint32_t)place,
		(uint32_t)options, (uint32_t)eventsOfInterest, &connection, &tapID);
	if (rc || !connection || !tapID) {
		if (connection) gTapAPI.destroy(connection, tapID);
		return NULL;
	}

	pd_event_tap *state = calloc(1, sizeof *state);
	if (!state) {
		gTapAPI.destroy(connection, tapID);
		return NULL;
	}
	atomic_init(&state->references, 1);
	atomic_init(&state->closing, false);
	if (pthread_mutex_init(&state->lock, NULL) != 0) {
		free(state);
		gTapAPI.destroy(connection, tapID);
		return NULL;
	}
	atomic_init(&state->enabled, true);
	state->connection = connection;
	state->tapID = tapID;
	state->mask = eventsOfInterest;
	state->callback = callback;
	state->userInfo = userInfo;

	CFAllocatorContext allocatorContext = { 0 };
	allocatorContext.deallocate = PDDeallocateTapBytes;
	CFAllocatorRef bytesAllocator = CFAllocatorCreate(NULL,
		&allocatorContext);
	if (!bytesAllocator) {
		PDRequestTapClose(state);
		PDReleaseTapState(state);
		return NULL;
	}
	CFDataRef handle = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault,
		(const UInt8 *)state, sizeof *state, bytesAllocator);
	CFRelease(bytesAllocator);
	if (!handle) {
		PDRequestTapClose(state);
		PDReleaseTapState(state);
		return NULL;
	}
	return (CFMachPortRef)handle;
}

CFMachPortRef CGEventTapCreateForPid(pid_t pid, CGEventTapPlacement place,
	CGEventTapOptions options, CGEventMask eventsOfInterest,
	CGEventTapCallBack callback, void *userInfo)
{
	(void)pid; (void)place; (void)options; (void)eventsOfInterest;
	(void)callback; (void)userInfo;
	return NULL; /* the current compositor exposes session-wide taps only */
}

CFMachPortRef CGEventTapCreateForPSN(void *processSerialNumber,
	CGEventTapPlacement place, CGEventTapOptions options,
	CGEventMask eventsOfInterest, CGEventTapCallBack callback, void *userInfo)
{
	(void)processSerialNumber; (void)place; (void)options;
	(void)eventsOfInterest; (void)callback; (void)userInfo;
	return NULL; /* the current compositor exposes session-wide taps only */
}

CFRunLoopSourceRef CGEventTapCreateRunLoopSource(CFAllocatorRef allocator,
	CFMachPortRef tap, CFIndex order)
{
	if (!tap || CFGetTypeID(tap) != CFDataGetTypeID() ||
		CFDataGetLength((CFDataRef)tap) != (CFIndex)sizeof(pd_event_tap))
		return NULL;
	pd_event_tap *state = (pd_event_tap *)CFDataGetBytePtr((CFDataRef)tap);

	pthread_mutex_lock(&state->lock);
	if (atomic_load_explicit(&state->closing, memory_order_acquire)) {
		pthread_mutex_unlock(&state->lock);
		return NULL;
	}
	if (!state->source) {
		int fd = gTapAPI.eventFD(state->connection);
		if (fd < 0) {
			pthread_mutex_unlock(&state->lock);
			return NULL;
		}
		state->readSource = dispatch_source_create(
			DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0,
			dispatch_get_main_queue());
		if (!state->readSource) {
			pthread_mutex_unlock(&state->lock);
			return NULL;
		}
		pd_event_tap *retainedState = PDRetainTapState(state);
		dispatch_source_set_event_handler(state->readSource, ^{
			PDTapDrainNotifications(retainedState);
		});
		dispatch_source_set_cancel_handler(state->readSource, ^{
			PDReleaseTapState(retainedState);
		});
		CFRunLoopSourceContext context = { 0 };
		context.info = state;
		context.retain = PDRetainTapContext;
		context.release = PDReleaseTapContext;
		context.perform = PDTapRunLoopSourcePerform;
		state->source = CFRunLoopSourceCreate(allocator, order, &context);
		if (!state->source) {
			dispatch_source_cancel(state->readSource);
			dispatch_release(state->readSource);
			state->readSource = NULL;
			pthread_mutex_unlock(&state->lock);
			return NULL;
		}
		dispatch_resume(state->readSource);
	}
	CFRunLoopSourceRef result = (CFRunLoopSourceRef)CFRetain(state->source);
	pthread_mutex_unlock(&state->lock);
	return result;
}

void CGEventTapEnable(CFMachPortRef tap, bool enable)
{
	if (!tap || CFGetTypeID(tap) != CFDataGetTypeID() ||
		CFDataGetLength((CFDataRef)tap) != (CFIndex)sizeof(pd_event_tap) ||
		!PDHasTapAPI()) return;
	pd_event_tap *state = (pd_event_tap *)CFDataGetBytePtr((CFDataRef)tap);
	if (gTapAPI.enable(state->connection, state->tapID, enable) == 0)
		atomic_store_explicit(&state->enabled, enable, memory_order_release);
}

bool CGEventTapIsEnabled(CFMachPortRef tap)
{
	if (!tap || CFGetTypeID(tap) != CFDataGetTypeID() ||
		CFDataGetLength((CFDataRef)tap) != (CFIndex)sizeof(pd_event_tap) ||
		!PDHasTapAPI()) return false;
	pd_event_tap *state = (pd_event_tap *)CFDataGetBytePtr((CFDataRef)tap);
	bool enabled = false;
	if (gTapAPI.isEnabled(state->connection, state->tapID, &enabled) == 0)
		atomic_store_explicit(&state->enabled, enabled, memory_order_release);
	return atomic_load_explicit(&state->enabled, memory_order_acquire);
}
