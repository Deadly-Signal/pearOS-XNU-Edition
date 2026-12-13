/* pbs for pearOS: the Services menu server of macOS 26.7.2 (/System/Library/CoreServices/pbs, the user's job com.apple.pbs, Mach service
 * com.apple.pbs.fetch_services) and its command line.  Written from the decompiled program (research/docs, docs/development/FINDER-PARITY.md 7).
 *
 * The server (NSRunningFromLaunchd=1 in the environment, as the job of the Mac sets it): raw XPC dictionaries.
 *   {command "get_services_plist"}              -> {data: the Services property list}
 *   {command "get_and_update_services_plist"}   -> look at everything again, then {data}   (AppKit's _NSServicesModificationBarrier)
 *   {command "flush"}                           -> forget the caches, no data
 *   {localizations: ["en", ...]}                -> {data}  (what AppKit's NSServicesManager sends; the first language is remembered: the menu
 *                                                  names of every application are looked up in it)
 *   {debug: true} in a request adds {debug_output: the log of the work} to the reply.
 * The data is a binary property list: an NSArray of service dictionaries, one per NSServices entry of every application, service bundle and
 * workflow that Launch Services knows or that sits in a Services folder (~/Library, /Library, /Network/Library, /System/Library, their
 * cryptex twins and /AppleInternal), keys NSBundlePath, NSBundleIdentifier, NSMessage, NSPortName, NSMenuItem {default, <language>},
 * NSKeyEquivalent, NSSendTypes, NSReturnTypes, NSSendFileTypes, NSRequiredContext, NSForbiddenContext, NSRestricted, NSUUID (HMAC-SHA1 of
 * the index with the SHA1 of the bundle path), ..., sorted by bundle identifier; one entry per bundle identifier (the one in the Services
 * folder that comes first, then the one not on /Volumes, then the one with the shorter path wins).  NSRestricted is set for the services of
 * com.apple.* bundles that com.apple.NSServicesRestrictions.plist (CoreServices) does not list as NSUnrestricted, and for those it lists as
 * NSRestricted.  Spell checkers outside the Services folders are dropped.
 * The same list goes to the preferences domain com.apple.ServicesMenu.Services, key NSServices (CFVersion 2, CFPrincipalLocalizations,
 * CFVendedServices: CoreFoundation's _CFServiceControllerSetServicesEntries), the user's seed notify name user.uid.<uid>.com.apple.nsservices.seed
 * changes whenever the list does, and the work is cached in ~/Library/Caches/com.apple.nsservicescache.plist (NSServicesBuildVersion,
 * NSServicesSessionID, NSServicesLastEventID, NSServicesRestrictionLists, NSServicesLSPaths, NSServicesExplicitDirectoryCache, ServicesCache
 * {path: {bundle_id, name, vers, service_dicts, loc_to_menu_strings}}).
 *
 * Differences from Apple's program (it listens to FSEvents and to launchd's event streams, which pearOS does not have):
 *  - every request looks at the Services folders and at the modification times of the bundles it knows (cheap) instead of waiting for an FSEvents
 *    notification; the key NSServicesPBSMTimes of the cache file holds the times (an addition, Apple's file has none);
 *  - the applications come from _LSCopyApplicationURLsWithInfoFlags (as Apple's) and from the usual application folders, because the Launch
 *    Services database of pearOS does not know every application yet;
 *  - com.apple.LaunchServices.DatabaseChange (notify) makes the next request ask Launch Services again, after Apple's 6 s of coalescing.
 * No sandbox check (pearOS has none): every client may flush and update.
 *
 * The command line (any other time): pbs [-debug] [-dump] [-dump_cache] [-read_bundle file] [-update] [-flush] language1 language2...
 *   -dump / -dump_pboard   print the list the server has; -dump_cache  print the cache file; -update  command get_and_update_services_plist;
 *   -flush  command flush; -read_bundle file  print the services of one bundle (and write them to PBS_DUMP_FILE); -mockls  post com.apple.LaunchServices.DatabaseChange;
 *   languages  ask the server for them (it prints the list)
 * PBS_LOG=1 logs to stderr; PBS_SERVICE=name serves (or asks) another Mach name, PBS_DUMP_FILE=path keeps the raw data of an answer (tests).  Our own code (BSD-2-Clause). */
#import "pbs-decl.h"

static int logging;
static NSMutableString *dbg;	/* the log of the request that asked for debug output */

static void pbs_log(NSString *s)
{
	if (dbg) { [dbg appendString:s]; [dbg appendString:@"\n"]; }
	if (logging) dprintf(2, "pbs: %s\n", s.UTF8String);
}
#define DBG(...) do { if (dbg || logging) pbs_log([NSString stringWithFormat:__VA_ARGS__]); } while (0)

/* SHA1 and HMAC-SHA1 (the NSUUID of a service is CCHmac(SHA1, key = SHA1(bundle path), message = the index as 4 bytes)) */
static void sha1(const unsigned char *d, unsigned long n, unsigned char out[20])
{
	unsigned int h[5] = { 0x67452301u, 0xefcdab89u, 0x98badcfeu, 0x10325476u, 0xc3d2e1f0u };
	unsigned long total = ((n + 8) / 64 + 1) * 64, i;
	unsigned char buf[64];

	for (i = 0; i < total; i += 64) {
		unsigned int w[80], a, b, c, dd, e, t, k, f;
		int j;

		for (j = 0; j < 64; j++) {
			unsigned long p = i + (unsigned long)j;
			unsigned char v;
			if (p < n) v = d[p];
			else if (p == n) v = 0x80;
			else if (p >= total - 8) v = (unsigned char)(((unsigned long long)n * 8) >> (8 * (total - 1 - p)));
			else v = 0;
			buf[j] = v;
		}
		for (j = 0; j < 16; j++) w[j] = ((unsigned int)buf[4 * j] << 24) | ((unsigned int)buf[4 * j + 1] << 16) | ((unsigned int)buf[4 * j + 2] << 8) | buf[4 * j + 3];
		for (j = 16; j < 80; j++) { t = w[j - 3] ^ w[j - 8] ^ w[j - 14] ^ w[j - 16]; w[j] = (t << 1) | (t >> 31); }
		a = h[0]; b = h[1]; c = h[2]; dd = h[3]; e = h[4];
		for (j = 0; j < 80; j++) {
			if (j < 20) { f = (b & c) | (~b & dd); k = 0x5a827999u; }
			else if (j < 40) { f = b ^ c ^ dd; k = 0x6ed9eba1u; }
			else if (j < 60) { f = (b & c) | (b & dd) | (c & dd); k = 0x8f1bbcdcu; }
			else { f = b ^ c ^ dd; k = 0xca62c1d6u; }
			t = ((a << 5) | (a >> 27)) + f + e + k + w[j];
			e = dd; dd = c; c = (b << 30) | (b >> 2); b = a; a = t;
		}
		h[0] += a; h[1] += b; h[2] += c; h[3] += dd; h[4] += e;
	}
	for (i = 0; i < 5; i++) { out[4 * i] = (unsigned char)(h[i] >> 24); out[4 * i + 1] = (unsigned char)(h[i] >> 16); out[4 * i + 2] = (unsigned char)(h[i] >> 8); out[4 * i + 3] = (unsigned char)h[i]; }
}

static void hmac_sha1(const unsigned char key[20], const unsigned char *msg, unsigned long n, unsigned char out[20])
{
	unsigned char ib[64 + 16], ob[64 + 20], ih[20];
	int i;

	if (n > 16) n = 16;
	for (i = 0; i < 64; i++) { ib[i] = i < 20 ? key[i] ^ 0x36 : 0x36; ob[i] = i < 20 ? key[i] ^ 0x5c : 0x5c; }
	for (i = 0; i < (int)n; i++) ib[64 + i] = msg[i];
	sha1(ib, 64 + n, ih);
	for (i = 0; i < 20; i++) ob[64 + i] = ih[i];
	sha1(ob, 84, out);
}

/* ---- the places ---- */

static NSArray *serviceDirs(void)	/* FUN_10000578f: every Library's Services folder, with the internal ones at both ends */
{
	NSMutableArray *a = [NSMutableArray array];
	NSArray *libs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSAllDomainsMask, YES);
	NSUInteger i;

	for (i = 0; i < libs.count; i++) [a addObject:[[libs objectAtIndex:i] stringByAppendingString:@"/Services/"]];
	[a insertObject:@"/AppleInternal/Applications/" atIndex:0];
	[a addObject:@"/AppleInternal/Library/Services/"];
	return a;
}

static NSArray *validPathsForSpellCheckers(void)
{
	NSMutableArray *a = [NSMutableArray arrayWithCapacity:4];
	NSArray *libs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSAllDomainsMask, YES);
	NSUInteger i;

	for (i = 0; i < libs.count; i++) [a addObject:[[libs objectAtIndex:i] stringByAppendingPathComponent:@"Services"]];
	return a;
}

static NSArray *appFolders(void)	/* the application folders scanned besides Launch Services (see the header) */
{
	NSString *h = NSHomeDirectory();

	return [NSArray arrayWithObjects:(const id[]){ @"/Applications", @"/Applications/Utilities", @"/System/Applications", @"/System/Applications/Utilities",
		@"/System/Library/CoreServices", @"/System/Library/CoreServices/Applications", [h stringByAppendingPathComponent:@"Applications"] } count:7];
}

static NSString *cacheFilePath(void)
{
	NSArray *a = NSSearchPathForDirectoriesInDomains(13, 1, YES);	/* NSCachesDirectory, user domain */
	NSString *dir = a.count ? [a objectAtIndex:a.count - 1] : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];

	return [dir stringByAppendingPathComponent:@"com.apple.nsservicescache.plist"];
}

static double mtimeOf(NSString *path)
{
	NSDictionary *d = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:0];
	NSDate *t = d ? [d objectForKey:NSFileModificationDate] : nil;

	return t ? t.timeIntervalSinceReferenceDate : 0;
}

static double bundleMTime(NSString *path)	/* the bundle folder, its Info.plist (either place) */
{
	double m = mtimeOf(path), t;

	t = mtimeOf([path stringByAppendingPathComponent:@"Contents/Info.plist"]); if (t > m) m = t;
	t = mtimeOf([path stringByAppendingPathComponent:@"Info.plist"]); if (t > m) m = t;
	return m;
}

static NSString *buildVersion(void)	/* NSServicesBuildVersion: ProductBuildVersion of SystemVersion.plist */
{
	static NSString *v;
	NSDictionary *d;

	if (v) return v;
	d = [NSDictionary dictionaryWithContentsOfFile:@"/System/Library/CoreServices/SystemVersion.plist"];
	v = [d objectForKey:@"ProductBuildVersion"];
	if (![v isKindOfClass:[NSString class]]) v = @"unknown";
	return v;
}

static NSString *bootSession(void)	/* sysctl kern.boottime as text: the cache of another boot gets Launch Services asked again */
{
	long tv[2] = { 0, 0 };	/* struct timeval: seconds, microseconds (an int) */
	size_t len = sizeof tv;

	if (sysctlbyname("kern.boottime", tv, &len, 0, 0) != 0) return @"0";
	return [NSString stringWithFormat:@"%ld,%d", tv[0], (int)tv[1]];
}

static NSDictionary *restrictionLists(void)	/* com.apple.NSServicesRestrictions.plist of the system CoreServices folder (NSRestricted, NSUnrestricted: {NSBundleID, NSMenuItem}) */
{
	NSArray *a = NSSearchPathForDirectoriesInDomains(NSCoreServiceDirectory, NSSystemDomainMask, YES);
	NSUInteger i;

	for (i = 0; i < a.count; i++) {
		NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[[a objectAtIndex:i] stringByAppendingPathComponent:@"com.apple.NSServicesRestrictions.plist"]];

		if (d) return d;
	}
	return nil;
}

static BOOL isKind(id o, Class c) { return o && [o isKindOfClass:c]; }
static BOOL eq(id a, id b) { return a == b || (a && b && [a isEqual:b]); }

/* ---- one application, service bundle or workflow ---- */

@interface PBSAppEntry : NSObject
@property (copy) NSString *bundlePath, *bundleID, *bundleName, *bundleVersion;
@property (copy) NSArray *services;	/* infoPlistServiceDictionaries: the NSServices of the Info.plist */
@property (strong) NSMutableDictionary *locMenu;	/* localizationToMenuStrings: language -> {menu title -> localized title}, or NO when the bundle has none */
@property (assign) BOOL valid;
@property (assign) double mtime;
@end

static int typeOK(NSString *key, id v, Class c, BOOL required, NSMutableArray *errors)	/* FUN_10000ba4e */
{
	if (!v) {
		if (required) { [errors addObject:[NSString stringWithFormat:@"the value for key %@ is missing", key]]; return 0; }
		return 1;
	}
	if (![v isKindOfClass:c]) {
		[errors addObject:[NSString stringWithFormat:@"The value for key %@ was supposed to be of type %@, but instead it was of type %@", key, NSStringFromClass(c), NSStringFromClass(object_getClass(v))]];
		return 0;
	}
	return 1;
}

static int stringArray(NSString *key, id v, NSMutableArray *errors)	/* FUN_10000c645: an array of strings */
{
	NSUInteger i;

	if (!typeOK(key, v, [NSArray class], 0, errors)) return 0;
	for (i = 0; i < [(NSArray *)v count]; i++)
		if (![[(NSArray *)v objectAtIndex:i] isKindOfClass:[NSString class]]) {
			[errors addObject:[NSString stringWithFormat:@"The value for key %@ was supposed to contain types %@, but instead it was found to contain type %@", key, @"NSString", NSStringFromClass(object_getClass([(NSArray *)v objectAtIndex:i]))]];
			return 0;
		}
	return 1;
}

static int stringMap(NSString *key, id v, NSMutableArray *errors)	/* NSMenuItem, NSKeyEquivalent: {language: string}, or one string */
{
	NSArray *k;
	NSUInteger i;

	if (isKind(v, [NSString class])) return 1;
	if (!typeOK(key, v, [NSDictionary class], 0, errors)) return 0;
	k = [(NSDictionary *)v allKeys];
	for (i = 0; i < k.count; i++)
		if (!typeOK(key, [k objectAtIndex:i], [NSString class], 1, errors) || !typeOK(key, [(NSDictionary *)v objectForKey:[k objectAtIndex:i]], [NSString class], 1, errors)) return 0;
	return 1;
}

@implementation PBSAppEntry
{
	unsigned char key[20];	/* SHA1 of the bundle path */
}
- (instancetype)initWithBundlePath:(NSString *)path
{
	NSData *d;

	if (!(self = [super init])) return nil;
	_bundlePath = [path copy];
	d = [path dataUsingEncoding:10];	/* NSUnicodeStringEncoding: UTF-16 with a byte order mark, as Apple's */
	sha1((const unsigned char *)d.bytes, d.length, key);
	return self;
}
- (instancetype)initFromCacheRepresentation:(NSDictionary *)r bundlePath:(NSString *)path
{
	id v;

	if (!isKind(r, [NSDictionary class]) || !(self = [self initWithBundlePath:path])) return nil;
	v = [r objectForKey:@"bundle_id"]; if (isKind(v, [NSString class])) _bundleID = [v copy];
	v = [r objectForKey:@"name"]; if (isKind(v, [NSString class])) _bundleName = [v copy];
	v = [r objectForKey:@"vers"]; if (isKind(v, [NSString class])) _bundleVersion = [v copy];
	v = [r objectForKey:@"service_dicts"]; if (isKind(v, [NSArray class])) _services = [v copy];
	v = [r objectForKey:@"loc_to_menu_strings"]; if (isKind(v, [NSDictionary class])) _locMenu = [v mutableCopy];
	return self;
}
- (NSDictionary *)cacheRepresentation
{
	NSMutableDictionary *d = [NSMutableDictionary dictionary];

	if (_bundleID) [d setObject:_bundleID forKey:@"bundle_id"];
	if (_bundleName) [d setObject:_bundleName forKey:@"name"];
	if (_bundleVersion) [d setObject:_bundleVersion forKey:@"vers"];
	if (_services) [d setObject:_services forKey:@"service_dicts"];
	if (_locMenu) [d setObject:_locMenu forKey:@"loc_to_menu_strings"];
	return d;
}
- (BOOL)validateFormat
{
	NSMutableArray *err = [NSMutableArray array];
	NSUInteger i, j;
	int ok = typeOK(@"CFBundleIdentifier", _bundleID, [NSString class], 0, err) & typeOK(@"CFBundleName", _bundleName, [NSString class], 0, err)
		& typeOK(@"CFBundleVersion", _bundleVersion, [NSString class], 0, err) & typeOK(@"NSServices", _services, [NSArray class], 0, err);

	for (i = 0; ok && i < _services.count; i++) {
		NSDictionary *s = [_services objectAtIndex:i];
		NSArray *keys;

		if (!typeOK(@"NSServices", s, [NSDictionary class], 1, err)) { ok = 0; break; }
		keys = s.allKeys;
		for (j = 0; j < keys.count; j++) {
			NSString *k = [keys objectAtIndex:j], *l = k.lowercaseString;
			id v = [s objectForKey:k];

			if ([l isEqualToString:@"nsmessage"] || [l isEqualToString:@"nsportname"] || [l isEqualToString:@"nshost"] || [l isEqualToString:@"nsuserdata"] || [l isEqualToString:@"nsiconname"] || [l isEqualToString:@"nsbackgroundcolorname"])
				ok &= typeOK(k, v, [NSString class], 0, err);
			else if ([l isEqualToString:@"nssendtypes"] || [l isEqualToString:@"nsreturntypes"] || [l isEqualToString:@"nssendfiletypes"] || [l isEqualToString:@"nslanguages"])
				ok &= stringArray(k, v, err);
			else if ([l isEqualToString:@"nsmenuitem"] || [l isEqualToString:@"nskeyequivalent"])
				ok &= stringMap(k, v, err);
			else if ([l isEqualToString:@"nsrequiredcontext"] || [l isEqualToString:@"nsforbiddencontext"])
				ok &= (isKind(v, [NSDictionary class]) || isKind(v, [NSArray class]) || !v);	/* a dictionary, or a list of them (Safari's) */
		}
	}
	if (err.count) NSLog(@"Malformed Services entries in Info.plist for Service at URL %@\n%@", _bundlePath, [err componentsJoinedByString:@"\n"]);
	return ok != 0;
}
- (void)refresh	/* refreshCache: read the bundle again unless the cached read is still the one on disk */
{
	NSBundle *b;
	NSDictionary *info;
	NSString *bid, *name, *vers;
	NSArray *svcs;
	BOOL isDir = NO;
	double m;

	m = bundleMTime(_bundlePath);
	if (_valid && m == _mtime) { DBG(@"Cache valid for %@", _bundlePath); return; }
	_valid = NO;
	if (![[NSFileManager defaultManager] fileExistsAtPath:_bundlePath isDirectory:&isDir] || !isDir) return;
	b = [NSBundle bundleWithPath:_bundlePath];
	if (!b) { DBG(@"Unable to create a bundle for path %@, skipping it", _bundlePath); return; }
	DBG(@"Loading Services from path %@", _bundlePath);
	info = b.infoDictionary;
	bid = b.bundleIdentifier; name = [info objectForKey:@"CFBundleName"]; vers = [info objectForKey:@"CFBundleVersion"]; svcs = [info objectForKey:@"NSServices"];
	if (!(eq(bid, _bundleID) && eq(name, _bundleName) && eq(vers, _bundleVersion) && eq(svcs, _services)))
		_locMenu = nil;	/* the bundle changed: the menu strings are looked up again */
	_bundleID = isKind(bid, [NSString class]) ? [bid copy] : nil;
	_bundleName = isKind(name, [NSString class]) ? [name copy] : nil;
	_bundleVersion = isKind(vers, [NSString class]) ? [vers copy] : nil;
	_services = isKind(svcs, [NSArray class]) ? [svcs copy] : nil;
	if (svcs && !_services) { NSLog(@"Malformed Services entries in Info.plist for Service at URL %@\nNSServices is not an array", _bundlePath); return; }
	if (![self validateFormat]) return;
	_mtime = m;
	_valid = YES;
}
- (void)loadLocalizations:(NSArray *)langs	/* the ServicesMenu.strings of the best localization of each language; the first language that has one ends the loop (as Apple's) */
{
	NSBundle *b = nil;
	NSUInteger i, j;

	if (!_services.count) return;
	if (!_locMenu) _locMenu = [NSMutableDictionary dictionary];
	for (i = 0; i < langs.count; i++) {
		NSString *lang = [langs objectAtIndex:i];
		id table = [_locMenu objectForKey:lang];

		if (!table) {
			NSArray *prefs;

			if (!b && !(b = [NSBundle bundleWithPath:_bundlePath])) return;
			/* CFBundleCopyLocalizationsForPreferences twice, as Apple's: the language the system prefers that fits the requested one, then the bundle's localization that fits that */
			prefs = [NSBundle preferredLocalizationsFromArray:[NSLocale preferredLanguages] forPreferences:[NSArray arrayWithObjects:(const id[]){ lang } count:1]];
			prefs = [NSBundle preferredLocalizationsFromArray:b.localizations forPreferences:prefs];
			for (j = 0; j < prefs.count && !table; j++) {
				NSString *p = [b pathForResource:@"ServicesMenu" ofType:@"strings" inDirectory:nil forLocalization:[prefs objectAtIndex:j]];
				NSDictionary *t = p ? [NSDictionary dictionaryWithContentsOfFile:p] : nil;

				if (t) { table = t; DBG(@"Read localization %@ in app %@", lang, _bundlePath); }
			}
			if (!table) { table = [NSNumber numberWithBool:NO]; DBG(@"No entry for localization %@ in app %@", lang, _bundlePath); }
			[_locMenu setObject:table forKey:lang];
		}
		if (![table isKindOfClass:[NSNumber class]]) break;
	}
}
- (void)applyLocalizations:(NSMutableDictionary *)menu	/* menu: {default: title} gets {<language>: localized title} */
{
	NSString *def = [menu objectForKey:@"default"];
	NSArray *langs = _locMenu.allKeys;
	NSUInteger i;

	if (!def) return;
	for (i = 0; i < langs.count; i++) {
		NSString *lang = [langs objectAtIndex:i];
		id t = [_locMenu objectForKey:lang], s;

		if (![t isKindOfClass:[NSDictionary class]]) continue;
		s = [(NSDictionary *)t objectForKey:def];
		if (s) [menu setObject:s forKey:lang];
	}
}
- (NSDictionary *)transform:(NSDictionary *)service index:(unsigned int)index	/* transformServiceDictionaryForPlist:index: */
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary], *lc = [NSMutableDictionary dictionary], *menu = [NSMutableDictionary dictionary], *keq = [NSMutableDictionary dictionary];
	NSArray *keys = service.allKeys;
	NSUInteger i;
	id v, sc, flt, msg;
	unsigned char mac[20], idx[4];

	for (i = 0; i < keys.count; i++) { NSString *k = [keys objectAtIndex:i]; [lc setObject:[service objectForKey:k] forKey:k.lowercaseString]; }
	sc = [lc objectForKey:@"nsspellchecker"];
	flt = sc ? nil : [lc objectForKey:@"nsfilter"];
	msg = nil;
	if (sc) { [out setObject:sc forKey:@"NSSpellChecker"]; msg = sc; }
	else if (flt) {
		[out setObject:flt forKey:@"NSFilter"];
		if ((v = [lc objectForKey:@"nssupportsfiletranslation"])) [out setObject:v forKey:@"NSSupportsFileTranslation"];
		if ((v = [lc objectForKey:@"nssupportsdatatranslation"])) [out setObject:v forKey:@"NSSupportsDataTranslation"];
		msg = flt;
	} else msg = [lc objectForKey:@"nsmessage"];
	if (isKind(msg, [NSString class])) [out setObject:msg forKey:@"NSMessage"];
	if (_bundlePath) [out setObject:_bundlePath forKey:@"NSBundlePath"];
	if (_bundleID) [out setObject:_bundleID forKey:@"NSBundleIdentifier"];
	if (isKind((v = [lc objectForKey:@"nsportname"]), [NSString class])) [out setObject:v forKey:@"NSPortName"];
	if ((v = [lc objectForKey:@"nsinputmechanism"])) [out setObject:v forKey:@"NSInputMechanism"];
	if (isKind((v = [lc objectForKey:@"nshost"]), [NSString class])) [out setObject:v forKey:@"NSHost"];
	if ((v = [lc objectForKey:@"nsrequiredcontext"])) [out setObject:v forKey:@"NSRequiredContext"];
	if ((v = [lc objectForKey:@"nsforbiddencontext"])) [out setObject:v forKey:@"NSForbiddenContext"];
	if (isKind((v = [lc objectForKey:@"nsuserdata"]), [NSString class])) [out setObject:v forKey:@"NSUserData"];
	if ((v = [lc objectForKey:@"nstimeout"])) [out setObject:v forKey:@"NSTimeout"];
	if ((v = [lc objectForKey:@"nssendtypes"] ?: [lc objectForKey:@"nslanguages"]) && isKind(v, [NSArray class])) {	/* sic: one array under NSSendTypes, or under NSLanguages when there is no NSSendTypes */
		if ([lc objectForKey:@"nssendtypes"] == v) [out setObject:v forKey:@"NSSendTypes"];
		if ([lc objectForKey:@"nslanguages"] == v) [out setObject:v forKey:@"NSLanguages"];
	}
	if ((v = [lc objectForKey:@"nssendfiletypes"])) [out setObject:v forKey:@"NSSendFileTypes"];
	if (isKind((v = [lc objectForKey:@"nsreturntypes"]), [NSArray class])) [out setObject:v forKey:@"NSReturnTypes"];
	v = [lc objectForKey:@"nsmenuitem"];
	if (isKind(v, [NSDictionary class])) {
		NSArray *k = [(NSDictionary *)v allKeys];
		for (i = 0; i < k.count; i++) { id s = [(NSDictionary *)v objectForKey:[k objectAtIndex:i]]; if (isKind([k objectAtIndex:i], [NSString class]) && isKind(s, [NSString class])) [menu setObject:s forKey:[k objectAtIndex:i]]; }
	} else if (isKind(v, [NSString class])) [menu setObject:v forKey:@"default"];
	v = [lc objectForKey:@"nskeyequivalent"];
	if (isKind(v, [NSDictionary class])) {
		NSArray *k = [(NSDictionary *)v allKeys];
		for (i = 0; i < k.count; i++) { id s = [(NSDictionary *)v objectForKey:[k objectAtIndex:i]]; if (isKind(s, [NSString class]) && [(NSString *)s length]) [keq setObject:s forKey:[k objectAtIndex:i]]; }
	} else if (isKind(v, [NSString class])) [keq setObject:v forKey:@"default"];
	if (isKind((v = [lc objectForKey:@"nsiconname"]), [NSString class])) [out setObject:v forKey:@"NSIconName"];
	if (isKind((v = [lc objectForKey:@"nsbackgroundcolorname"]), [NSString class])) [out setObject:v forKey:@"NSBackgroundColorName"];
	if ((v = [lc objectForKey:@"nsrestricted"])) [out setObject:[NSNumber numberWithBool:[v respondsToSelector:@selector(boolValue)] ? [(NSNumber *)v boolValue] : YES] forKey:@"NSRestricted"];
	if ((v = [lc objectForKey:@"nsshouldactivateforservicerequest"]) && [v respondsToSelector:@selector(boolValue)]) [out setObject:v forKey:@"NSShouldActivateForServiceRequest"];
	[self applyLocalizations:menu];
	[self applyLocalizations:keq];
	[out setObject:menu forKey:@"NSMenuItem"];
	[out setObject:keq forKey:@"NSKeyEquivalent"];
	idx[0] = (unsigned char)index; idx[1] = (unsigned char)(index >> 8); idx[2] = (unsigned char)(index >> 16); idx[3] = (unsigned char)(index >> 24);	/* host order of the Mac (little endian): the 4 bytes of &index */
	hmac_sha1(key, idx, 4, mac);
	[out setObject:[NSData dataWithBytes:mac length:20] forKey:@"NSUUID"];
	return out;
}
- (void)addPublicDictionaries:(NSMutableArray *)into
{
	NSUInteger i;

	for (i = 0; i < _services.count; i++) [into addObject:[self transform:[_services objectAtIndex:i] index:(unsigned int)i]];
}
@end

/* ---- the data store: every entry, the places, the caches ---- */

@interface PBSStore : NSObject
@property (strong) NSMutableDictionary *entries;	/* path -> PBSAppEntry */
@property (copy) NSArray *lsPaths;
@property (copy) NSDictionary *restrictions;
@property (strong) NSMutableDictionary *explicitDirs;	/* directory -> its paths */
@property (strong) NSMutableDictionary *mtimes;	/* path -> mtime recorded by the cache file */
@property (strong) NSMutableDictionary *empty;	/* path -> mtime of the bundles read that vend no service (not read again until they change) */
@property (copy) NSString *session;	/* NSServicesSessionID of the cache file */
@property (assign) BOOL loaded, built;
@property (copy) NSArray *publicDicts;
@end

@implementation PBSStore
- (instancetype)init
{
	if (!(self = [super init])) return nil;
	_entries = [NSMutableDictionary dictionary];
	_explicitDirs = [NSMutableDictionary dictionary];
	_mtimes = [NSMutableDictionary dictionary];
	_empty = [NSMutableDictionary dictionary];
	return self;
}
- (BOOL)cacheIsFromThisBootSession { return _session && [_session isEqualToString:bootSession()]; }
- (void)loadCache
{
	NSData *raw = [NSData dataWithContentsOfFile:cacheFilePath()];
	NSDictionary *c = raw ? [NSPropertyListSerialization propertyListWithData:raw options:0 format:0 error:0] : nil;
	NSDictionary *sc;
	NSArray *paths;
	NSUInteger i;
	id v;

	_loaded = YES;
	DBG(@"Loading cache from %@", cacheFilePath());
	if (!isKind(c, [NSDictionary class])) { DBG(@"Cache at %@ came back nil (file does%s exist) error:%@", cacheFilePath(), raw ? "" : " NOT", @"(null)"); return; }
	if (![[c objectForKey:@"NSServicesBuildVersion"] isEqual:buildVersion()]) { DBG(@"Ignoring cache because it has the wrong version"); return; }
	DBG(@"Cache read OK");
	DBG(@"Cache contains %lu keys", (unsigned long)c.count);
	v = [c objectForKey:@"NSServicesSessionID"]; if (isKind(v, [NSString class])) _session = [v copy];
	v = [c objectForKey:@"NSServicesRestrictionLists"]; if (isKind(v, [NSDictionary class])) _restrictions = [v copy];
	v = [c objectForKey:@"NSServicesLSPaths"]; if (isKind(v, [NSArray class]) && [self cacheIsFromThisBootSession]) _lsPaths = [v copy];
	v = [c objectForKey:@"NSServicesPBSMTimes"]; if (isKind(v, [NSDictionary class])) [_mtimes addEntriesFromDictionary:v];
	v = [c objectForKey:@"NSServicesPBSEmptyBundles"]; if (isKind(v, [NSDictionary class])) [_empty addEntriesFromDictionary:v];
	sc = [c objectForKey:@"ServicesCache"];
	if (!isKind(sc, [NSDictionary class])) return;
	paths = sc.allKeys;
	for (i = 0; i < paths.count; i++) {
		NSString *p = [paths objectAtIndex:i];
		PBSAppEntry *e = [[PBSAppEntry alloc] initFromCacheRepresentation:[sc objectForKey:p] bundlePath:p];
		NSNumber *m = [_mtimes objectForKey:p];

		if (!e) continue;
		if (m) { e.mtime = m.doubleValue; e.valid = YES; } else e.mtime = -1;	/* unknown time: read again */
		DBG(@"Loaded cached entry %@ for path %@", e, p);
		[_entries setObject:e forKey:p];
	}
}
- (void)writeCaches
{
	NSMutableDictionary *c = [NSMutableDictionary dictionary], *sc = [NSMutableDictionary dictionary], *mt = [NSMutableDictionary dictionary];
	NSArray *paths = _entries.allKeys;
	NSString *path = cacheFilePath();
	NSData *d;
	NSUInteger i;

	for (i = 0; i < paths.count; i++) {
		PBSAppEntry *e = [_entries objectForKey:[paths objectAtIndex:i]];

		if (!e.valid) continue;
		[sc setObject:e.cacheRepresentation forKey:[paths objectAtIndex:i]];
		[mt setObject:[NSNumber numberWithDouble:e.mtime] forKey:[paths objectAtIndex:i]];
	}
	[c setObject:buildVersion() forKey:@"NSServicesBuildVersion"];
	[c setObject:bootSession() forKey:@"NSServicesSessionID"];
	[c setObject:[NSNumber numberWithUnsignedLongLong:0] forKey:@"NSServicesLastEventID"];	/* no FSEvents here */
	if (_restrictions) [c setObject:_restrictions forKey:@"NSServicesRestrictionLists"];
	if (_lsPaths) [c setObject:_lsPaths forKey:@"NSServicesLSPaths"];
	[c setObject:_explicitDirs forKey:@"NSServicesExplicitDirectoryCache"];
	[c setObject:sc forKey:@"ServicesCache"];
	[c setObject:mt forKey:@"NSServicesPBSMTimes"];
	[c setObject:_empty forKey:@"NSServicesPBSEmptyBundles"];
	d = [NSPropertyListSerialization dataWithPropertyList:c format:NSPropertyListBinaryFormat_v1_0 options:0 error:0];
	if (!d) { NSLog(@"Failed to make property list"); return; }
	[[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:0];
	if ([d writeToFile:path atomically:YES]) DBG(@"Wrote out cache file (%lu bytes)", (unsigned long)d.length);
	else NSLog(@"Failed to write cache file: %@", path);
}
- (void)flush
{
	[_entries removeAllObjects];
	[_explicitDirs removeAllObjects];
	[_mtimes removeAllObjects];
	[_empty removeAllObjects];
	_lsPaths = nil; _restrictions = nil; _session = nil; _publicDicts = nil; _built = NO; _loaded = NO;
	[[NSFileManager defaultManager] removeItemAtPath:cacheFilePath() error:0];	/* flushCaches: the cache file goes too */
}
- (NSArray *)copyLSPaths	/* _LSCopyApplicationURLsWithInfoFlags(0x200000, 0x200000): the applications that vend services, without the ones inside an .xcarchive */
{
	NSArray *(*fn)(unsigned int, unsigned int) = (NSArray *(*)(unsigned int, unsigned int))dlsym(RTLD_DEFAULT, "_LSCopyApplicationURLsWithInfoFlags");
	NSMutableArray *out = [NSMutableArray array];
	NSArray *urls;
	NSUInteger i;

	if (!fn) { DBG(@"_LSCopyApplicationURLsWithInfoFlags is not there"); return out; }
	urls = fn(0x200000, 0x200000);
	for (i = 0; i < urls.count; i++) {
		NSString *p = [(NSURL *)[urls objectAtIndex:i] path];

		if (!p) continue;
		if ([p containsString:@".xcarchive/"]) { DBG(@"Skipping file inside .xcarchive: %@", p); continue; }
		[out addObject:p];
	}
	DBG(@"Service providing paths:\n%@", [out componentsJoinedByString:@"\n"]);
	return out;
}
- (NSArray *)listDirectory:(NSString *)dir onlyApps:(BOOL)apps	/* PBSServicesProviderLocator refreshCache: everything not starting with a dot */
{
	NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:0];
	NSMutableArray *out = [NSMutableArray array];
	NSUInteger i;

	for (i = 0; i < names.count; i++) {
		NSString *n = [names objectAtIndex:i];

		if (!n.length || [n characterAtIndex:0] == '.') continue;
		if (apps && ![n hasSuffix:@".app"]) continue;
		[out addObject:apps ? [[dir stringByAppendingPathComponent:n] stringByResolvingSymlinksInPath] : [dir stringByAppendingPathComponent:n]];	/* an application folder may hold links (Safari's cryptex): the real path, as Launch Services has it */
	}
	return out;
}
- (NSArray *)priorityDirs	/* the order of the folders decides which of two bundles with one identifier is used: the user's Services folder first */
{
	static NSArray *p;

	if (!p) {
		NSMutableArray *a = [NSMutableArray arrayWithArray:serviceDirs()];
		NSString *u = [@"~/Library/Services/" stringByExpandingTildeInPath];

		[a insertObject:[u stringByAppendingString:@"/"] atIndex:0];
		p = a;
	}
	return p;
}
- (NSUInteger)priorityOf:(NSString *)path
{
	NSArray *d = [self priorityDirs];
	NSUInteger i;

	for (i = 0; i < d.count; i++) if ([path hasPrefix:[d objectAtIndex:i]]) return i;
	return (NSUInteger)-1;
}
- (BOOL)entry:(PBSAppEntry *)a takesPriorityOver:(PBSAppEntry *)b	/* shouldTakePriorityOverEntry: */
{
	NSUInteger ia = [self priorityOf:a.bundlePath], ib = [self priorityOf:b.bundlePath];
	BOOL va, vb, r;
	const char *why;

	if (ia != ib) { r = ia < ib; why = "directory precedence"; }
	else {
		va = [a.bundlePath hasPrefix:@"/Volumes/"]; vb = [b.bundlePath hasPrefix:@"/Volumes/"];
		if (va != vb) { r = !va; why = "boot volume"; }
		else { r = a.bundlePath.length <= b.bundlePath.length; why = "path length"; }
	}
	DBG(@"Collision resolution: preferring %@ to %@ due to %s", r ? a.bundlePath : b.bundlePath, r ? b.bundlePath : a.bundlePath, why);
	return r;
}
- (NSArray *)uniquedEntries	/* one entry per bundle identifier, sorted by it (the order of the Mac's list) */
{
	NSMutableArray *paths = [NSMutableArray arrayWithArray:_entries.allKeys], *out = [NSMutableArray array];
	NSMutableDictionary *byID = [NSMutableDictionary dictionary];
	NSUInteger i;

	[paths sortWithOptions:0 usingComparator:^NSComparisonResult_(id x, id y) { return [(NSString *)x compare:(NSString *)y]; }];
	for (i = 0; i < paths.count; i++) {
		PBSAppEntry *e = [_entries objectForKey:[paths objectAtIndex:i]], *cur;

		if (!e.bundleID) { [out addObject:e]; continue; }
		cur = [byID objectForKey:e.bundleID];
		if (!cur || [self entry:e takesPriorityOver:cur]) [byID setObject:e forKey:e.bundleID];
	}
	[out addObjectsFromArray:byID.allValues];
	[out sortWithOptions:0x10 usingComparator:^NSComparisonResult_(id x, id y) {	/* NSSortStable */
		NSString *a = [(PBSAppEntry *)x bundleID] ?: @"(null)", *b = [(PBSAppEntry *)y bundleID] ?: @"(null)";
		return [a compare:b];
	}];
	return out;
}
static NSString *restrictionKey(NSString *bid, NSString *title) { return bid && title ? [NSString stringWithFormat:@"%@\n%@", bid, title] : nil; }
- (NSArray *)currentPublicDictionaries
{
	NSMutableArray *all = [NSMutableArray array], *kept = [NSMutableArray array];
	NSArray *entries, *valid = validPathsForSpellCheckers();
	NSMutableSet *unres = [NSMutableSet set], *res = [NSMutableSet set];
	NSUInteger i, j;
	id l;

	if (_built && _publicDicts) return _publicDicts;
	if (!_loaded) [self loadCache];
	entries = [self uniquedEntries];
	for (i = 0; i < entries.count; i++) [(PBSAppEntry *)[entries objectAtIndex:i] addPublicDictionaries:all];
	for (i = 0; i < all.count; i++) {	/* removeInvalidSpellCheckers: a spell checker has to come from a Services folder */
		NSDictionary *d = [all objectAtIndex:i];
		NSString *bp = [d objectForKey:@"NSBundlePath"];
		BOOL ok = ![d objectForKey:@"NSSpellChecker"];

		for (j = 0; !ok && j < valid.count; j++) if ([bp hasPrefix:[valid objectAtIndex:j]]) ok = YES;
		if (ok) [kept addObject:d];
	}
	l = [_restrictions objectForKey:@"NSUnrestricted"];
	for (i = 0; isKind(l, [NSArray class]) && i < [(NSArray *)l count]; i++) { NSDictionary *e = [(NSArray *)l objectAtIndex:i]; NSString *k = restrictionKey([e objectForKey:@"NSBundleID"], [e objectForKey:@"NSMenuItem"]); if (k) [unres addObject:k]; }
	l = [_restrictions objectForKey:@"NSRestricted"];
	for (i = 0; isKind(l, [NSArray class]) && i < [(NSArray *)l count]; i++) { NSDictionary *e = [(NSArray *)l objectAtIndex:i]; NSString *k = restrictionKey([e objectForKey:@"NSBundleID"], [e objectForKey:@"NSMenuItem"]); if (k) [res addObject:k]; }
	for (i = 0; i < kept.count; i++) {	/* FUN_10000d0a4: NSRestricted for what the list restricts and for the com.apple.* services it does not free */
		NSMutableDictionary *d = [[kept objectAtIndex:i] mutableCopy];
		NSString *bid, *title, *k;
		NSDictionary *m;

		if ([d objectForKey:@"NSRestricted"]) { [kept replaceObjectAtIndex:i withObject:d]; continue; }
		bid = [d objectForKey:@"NSBundleIdentifier"];
		m = [d objectForKey:@"NSMenuItem"];
		title = [m objectForKey:@"default"] ?: [m objectForKey:@"English"];
		k = restrictionKey(bid, title);
		if (k && ([res containsObject:k] || ([bid hasPrefix:@"com.apple."] && ![unres containsObject:k]))) [d setObject:[NSNumber numberWithBool:YES] forKey:@"NSRestricted"];
		[kept replaceObjectAtIndex:i withObject:d];
	}
	_publicDicts = kept;
	_built = YES;
	return kept;
}
- (BOOL)updateRefreshingLS:(BOOL)ls langs:(NSArray *)langs	/* updateServicesCache:; YES when the list may have changed */
{
	NSMutableSet *set = [NSMutableSet set];
	NSMutableDictionary *dirs = [NSMutableDictionary dictionary], *fresh = [NSMutableDictionary dictionary];
	NSArray *sd = serviceDirs(), *af = appFolders(), *ps;
	BOOL changed = !_built;
	NSUInteger i, j;

	DBG(@"Updating Services cache");
	if (!_loaded) [self loadCache];
	if (ls || !_lsPaths) { _lsPaths = [self copyLSPaths]; changed = YES; }
	if (!_restrictions) { _restrictions = restrictionLists() ?: [NSDictionary dictionary]; changed = YES; }
	for (i = 0; i < sd.count; i++) {
		DBG(@"Scanning directory: %@", [sd objectAtIndex:i]);
		ps = [self listDirectory:[sd objectAtIndex:i] onlyApps:NO];
		[dirs setObject:ps forKey:[sd objectAtIndex:i]];
		if (![ps isEqual:[_explicitDirs objectForKey:[sd objectAtIndex:i]]]) changed = YES;
		[set addObjectsFromArray:ps];
	}
	_explicitDirs = dirs;
	for (i = 0; i < af.count; i++) [set addObjectsFromArray:[self listDirectory:[af objectAtIndex:i] onlyApps:YES]];
	[set addObjectsFromArray:_lsPaths];
	ps = set.allObjects;
	for (i = 0; i < ps.count; i++) {
		NSString *p = [ps objectAtIndex:i];
		PBSAppEntry *e = [_entries objectForKey:p];
		BOOL was;
		double m;

		if ([p containsString:@".xcarchive/"]) continue;
		if (!e && [_empty objectForKey:p] && [[_empty objectForKey:p] doubleValue] == bundleMTime(p)) continue;
		if (!e) { e = [[PBSAppEntry alloc] initWithBundlePath:p]; DBG(@"Creating entry %@ for path %@", e, p); }
		else DBG(@"Found entry %@ for path %@", e, p);
		was = e.valid; m = e.mtime;
		[e refresh];
		if (!e.valid) { if (was) changed = YES; continue; }
		if (!e.services.count) { [_empty setObject:[NSNumber numberWithDouble:e.mtime] forKey:p]; if (was && [_entries objectForKey:p]) changed = YES; continue; }
		[_empty removeObjectForKey:p];
		if (!was || e.mtime != m) changed = YES;
		[e loadLocalizations:langs];
		[fresh setObject:e forKey:p];
	}
	if (fresh.count != _entries.count) changed = YES;
	else { NSArray *k = _entries.allKeys; for (j = 0; j < k.count; j++) if (![fresh objectForKey:[k objectAtIndex:j]]) { changed = YES; break; } }
	_entries = fresh;
	if (changed) { _built = NO; _publicDicts = nil; }
	return changed;
}
- (void)fetchLocalizations:(NSArray *)langs
{
	NSArray *v = _entries.allValues;
	NSUInteger i;

	DBG(@"Fetching localization(s): %@", [langs componentsJoinedByString:@", "]);
	for (i = 0; i < v.count; i++) [(PBSAppEntry *)[v objectAtIndex:i] loadLocalizations:langs];
	_built = NO; _publicDicts = nil;
}
@end

/* ---- the server ---- */

@interface PBSServer : NSObject
@property (strong) PBSStore *store;
@property (strong) NSData *currentData;
@property (strong) NSMutableSet *known;	/* knownLoadedLocalizations */
@property (assign) int seedToken;
@property (assign) uint64 seed;
@property (assign) dispatch_queue_t queue;
@end

@implementation PBSServer
- (instancetype)init
{
	char name[96];

	if (!(self = [super init])) return nil;
	_store = [PBSStore new];
	_known = [NSMutableSet set];
	_queue = dispatch_queue_create("PBS XPC Server", 0);
	snprintf(name, sizeof name, "user.uid.%lu.com.apple.nsservices.seed", (unsigned long)getuid());
	notify_register_check(name, &_seedToken);
	notify_get_state(_seedToken, &_seed);
	while (_seed == 0) _seed = ((uint64)arc4random() << 32) | arc4random();
	return self;
}
- (void)incrementServicesSeed
{
	char name[96];

	snprintf(name, sizeof name, "user.uid.%lu.com.apple.nsservices.seed", (unsigned long)getuid());
	do { _seed++; } while (_seed == 0);
	notify_set_state(_seedToken, _seed);
	notify_post(name);
}
- (void)pushToCoreFoundation:(NSArray *)services	/* schmutzItUpForCF: the list for CFServiceController, the preferences com.apple.ServicesMenu.Services / NSServices */
{
	NSDictionary *d = [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithLongLong:2], @"CFVersion", _known.allObjects, @"CFPrincipalLocalizations", services, @"CFVendedServices", (id)nil];
	void (*set)(id) = (void (*)(id))dlsym(RTLD_DEFAULT, "_CFServiceControllerSetServicesEntries");

	if (set) { set(d); return; }
	{
		void (*sv)(void *, void *, void *, void *, void *) = (void (*)(void *, void *, void *, void *, void *))dlsym(RTLD_DEFAULT, "CFPreferencesSetValue");
		int (*sy)(void *, void *, void *) = (int (*)(void *, void *, void *))dlsym(RTLD_DEFAULT, "CFPreferencesSynchronize");
		void **cu = (void **)dlsym(RTLD_DEFAULT, "kCFPreferencesCurrentUser"), **ah = (void **)dlsym(RTLD_DEFAULT, "kCFPreferencesAnyHost");

		if (sv && sy && cu && ah) { sv((__bridge void *)@"NSServices", (__bridge void *)d, (__bridge void *)@"com.apple.ServicesMenu.Services", *cu, *ah); sy((__bridge void *)@"com.apple.ServicesMenu.Services", *cu, *ah); }
	}
}
- (void)setCurrentPublicDictionaries:(NSArray *)arr	/* setCurrentPublicDictionariesAllowingNotification: */
{
	NSData *d = arr ? [NSPropertyListSerialization dataWithPropertyList:arr format:NSPropertyListBinaryFormat_v1_0 options:0 error:0] : nil;

	if (arr && !d) { DBG(@"Error generating Services plist: %@", @"property list data"); return; }
	if (_currentData == d || (d && _currentData && [_currentData isEqual:d])) return;
	_currentData = d;
	[self pushToCoreFoundation:arr ?: [NSArray array]];
	[self incrementServicesSeed];
}
/* look at everything again when something changed (and, with `ls`, ask Launch Services again), then publish */
- (void)refreshAskingLS:(BOOL)ls newLocalization:(BOOL)nl
{
	BOOL changed;

	if (nl) [_store fetchLocalizations:_known.allObjects];
	changed = [_store updateRefreshingLS:ls langs:_known.allObjects];
	if (changed || nl || !_currentData) {
		[self setCurrentPublicDictionaries:[_store currentPublicDictionaries]];
		[_store writeCaches];
	}
}
- (void)preload	/* the first look at everything, as the first request of a program would make it (English: the language of the Finder and of every program of the lab; another language is read at its first request) */
{
	[_known addObject:@"en"];
	[self refreshAskingLS:YES newLocalization:YES];
}
static int classify(xpc_object_t m)	/* 1 is not used (Apple's number for a request that needs no work); 0 invalid */
{
	const char *c = xpc_dictionary_get_string(m, "command");
	xpc_object_t l;
	size_t i, n;

	if (c) {
		if (!strcmp(c, "flush")) return 2;
		if (!strcmp(c, "get_services_plist")) return 3;
		if (!strcmp(c, "get_and_update_services_plist")) return 4;
	}
	l = xpc_dictionary_get_value(m, "localizations");
	if (!l || xpc_get_type(l) != &_xpc_type_array) return 0;
	n = xpc_array_get_count(l);
	for (i = 0; i < n; i++) if (!xpc_array_get_string(l, i)) return 0;
	return 5;
}
- (void)handle:(xpc_object_t)msg from:(xpc_object_t)conn	/* performCommand:withMessage:shouldDebug:remoteIsSandboxed: */
{
	int cmd = classify(msg);
	xpc_object_t r;

	dbg = xpc_dictionary_get_bool(msg, "debug") ? [NSMutableString string] : nil;
	switch (cmd) {
	case 2:
		[_store flush];
		[_known removeAllObjects];
		[self setCurrentPublicDictionaries:nil];
		break;
	case 3:
	case 5: {
		BOOL nl = NO;

		if (cmd == 5) {
			xpc_object_t l = xpc_dictionary_get_value(msg, "localizations");

			if (xpc_array_get_count(l)) {
				NSString *first = [NSString stringWithUTF8String:xpc_array_get_string(l, 0)];

				if (first && ![_known containsObject:first]) { [_known addObject:first]; nl = YES; }
			}
		}
		/* a published list is answered as it is: looking at everything again costs 440 ms on the VM (stat of every bundle of the application and Services folders), AppKit waits 0.4 s for the answer while
		 * it fills the Services menu and then takes pbs for missing for the life of the program (_sPBSIsMIA).  Changes come from watchFolders (the folders), the database change notification and get_and_update. */
		if (_currentData && !nl) break;
		[self refreshAskingLS:!_currentData newLocalization:nl];
		break;
	}
	case 4:
		[self refreshAskingLS:YES newLocalization:NO];
		break;
	default: {
		char *s = xpc_copy_description(msg);

		NSLog(@"-[PBSServer performCommand:withMessage:shouldDebug:remoteIsSandboxed:]: unknown or invalid XPC message: %s", s);
		free(s);
	}
	}
	if ((r = xpc_dictionary_create_reply(msg))) {
		if (_currentData) xpc_dictionary_set_data(r, "data", _currentData.bytes, _currentData.length);
		if (dbg) xpc_dictionary_set_string(r, "debug_output", dbg.UTF8String);
		xpc_connection_send_message(conn, r);
		xpc_release(r);
	}
	dbg = nil;
}
@end

/* What the Mac's job gets from launchd: LaunchEvents of FSEvents matching on the application and Services folders (the job's plist), which wake pbs and make it look at everything again when an application
 * or a Services bundle is added or removed (Launch Services registers it and posts com.apple.LaunchServices.DatabaseChange, the list changes, the seed moves, and the AppKit of every running program asks again).
 * pearOS has no FSEvents and Launch Services does not watch the folders (an application that is copied into ~/Applications stays unknown to it), so nothing told a program that was already running (the
 * Finder) about the new service: its Services menu kept the old list until it was restarted.  The stand-in: pbs looks at the modification times of the folders themselves (an entry added or removed changes them;
 * a missing folder counts as time 0, so one that appears is seen) every 3 s and, on a change, does what its answer to the database change does. */
static NSString *folderSignature(void)
{
	NSMutableString *sig = [NSMutableString string];
	NSMutableArray *all = [NSMutableArray arrayWithArray:serviceDirs()];
	NSUInteger i;

	[all addObjectsFromArray:appFolders()];
	for (i = 0; i < all.count; i++) {
		NSString *p = [all objectAtIndex:i];

		[sig appendString:[NSString stringWithFormat:@"%.6f,", mtimeOf(p)]];
	}
	return sig;
}
static void watchFolders(PBSServer *srv, dispatch_queue_t q, NSString *last)
{
	dispatch_after(dispatch_time(0, 3 * NSEC_PER_SEC), q, ^{
		NSString *now = last;

		@autoreleasepool {
			now = folderSignature();
			if (![now isEqualToString:last]) { DBG(@"a folder changed: looking at everything again"); [srv refreshAskingLS:YES newLocalization:NO]; }
		}
		watchFolders(srv, q, now);
	});
}

static void serve(const char *name)
{
	PBSServer *srv = [PBSServer new];
	dispatch_queue_t q = srv.queue;
	xpc_object_t l = xpc_connection_create_mach_service(name, q, XPC_CONNECTION_MACH_SERVICE_LISTENER);
	int tok;

	signal(15, (void (*)(int))_exit);
	xpc_connection_set_event_handler(l, ^(xpc_object_t c) {
		if (xpc_get_type(c) == &_xpc_type_error) { NSLog(@"void run_as_server(void)_block_invoke pbs message error: %s", xpc_dictionary_get_string(c, _xpc_error_key_description)); return; }
		if (xpc_get_type(c) != &_xpc_type_connection) return;
		xpc_retain(c);
		xpc_connection_set_target_queue(c, q);
		xpc_connection_set_event_handler(c, ^(xpc_object_t m) {
			if (xpc_get_type(m) == &_xpc_type_error) {
				if (m != &_xpc_error_connection_invalid) NSLog(@"void accept_xpc_connection(PBSServer *__strong, xpc_connection_t)_block_invoke pbs message error: %s", xpc_dictionary_get_string(m, _xpc_error_key_description));
				else xpc_release(c);
				return;
			}
			if (xpc_get_type(m) == &_xpc_type_dictionary) @autoreleasepool { [srv handle:m from:c]; }
		});
		xpc_connection_resume(c);
	});
	xpc_connection_resume(l);
	/* Launch Services changed: ask it again, after Apple's 6 s of coalescing (reactToLaunchServicesDatabaseChange) */
	notify_register_dispatch("com.apple.LaunchServices.DatabaseChange", &tok, q, ^(int t) {
		static int pending;

		if (pending) return;
		pending = 1;
		dispatch_after(dispatch_time(0, 6 * NSEC_PER_SEC), q, ^{ pending = 0; @autoreleasepool { [srv refreshAskingLS:YES newLocalization:NO]; } });
	});
	/* AppKit waits 0.4 s for the answer while it builds the Services menu and, when it does not come, takes pbs for missing (_sPBSIsMIA) for the rest of the life of the program: its Services menu then says
	 * "No Services Apply" for ever, whatever pbs publishes later.  The Mac's pbs is always running when a program asks (its job wakes with the Launch Services database and the folders at login); a pbs that starts
	 * on the first request needs about 1.8 s (measured on the pearOS VM) and costs the program its Services menu.  So the job runs at load (launchd/com.apple.pbs.plist) and looks at everything, for the
	 * language of the first request, before it answers anyone (the requests wait in the queue behind it). */
	dispatch_async(q, ^{ @autoreleasepool { [srv preload]; } });
	watchFolders(srv, q, folderSignature());
	DBG(@"serving %s", name);
	dispatch_main();
}

/* ---- the command line ---- */

static void answer(xpc_object_t r, int printPlist)	/* FUN_10000123c */
{
	size_t len = 0;
	const void *bytes;
	const char *dbgout;

	if (xpc_get_type(r) == &_xpc_type_error) { printf("XPC message error: %s\n", xpc_dictionary_get_string(r, _xpc_error_key_description)); return; }
	if (xpc_get_type(r) != &_xpc_type_dictionary) { printf("%s: unknown XPC message type for reply\n", "void parse_arguments(int, char **)_block_invoke"); return; }
	bytes = xpc_dictionary_get_data(r, "data", &len);
	if ((dbgout = xpc_dictionary_get_string(r, "debug_output"))) puts(dbgout);
	if (bytes && getenv("PBS_DUMP_FILE")) [[NSData dataWithBytes:bytes length:len] writeToFile:[NSString stringWithUTF8String:getenv("PBS_DUMP_FILE")] atomically:YES];	/* tests: the raw data */
	if (printPlist && bytes) {
		NSError *err = nil;
		id pl = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:bytes length:len] options:0 format:0 error:&err];

		if (err) printf("Error decoding property list: %s\n", [[err description] UTF8String]);
		puts([[pl description] UTF8String]);
	}
}

static void ask(xpc_object_t msg, int printPlist)	/* send_pbs_payload */
{
	const char *name = getenv("PBS_SERVICE") ?: "com.apple.pbs.fetch_services";
	dispatch_queue_t q = dispatch_queue_create("pbs contact queue", 0);
	xpc_object_t c = xpc_connection_create_mach_service(name, q, 0), r;

	xpc_connection_set_event_handler(c, ^(xpc_object_t e) {
		if (xpc_get_type(e) == &_xpc_type_error) NSLog(@"void send_pbs_payload(xpc_object_t, __strong xpc_handler_t)_block_invoke pbs message error: %s", xpc_dictionary_get_string(e, _xpc_error_key_description));
	});
	xpc_connection_resume(c);
	r = xpc_connection_send_message_with_reply_sync(c, msg);
	if (r) { answer(r, printPlist); xpc_release(r); }
	xpc_release(c);
}

static void command(const char *cmd, int debug, int printPlist)
{
	xpc_object_t m = xpc_dictionary_create(0, 0, 0);

	xpc_dictionary_set_string(m, "command", cmd);
	if (debug) xpc_dictionary_set_bool(m, "debug", 1);
	ask(m, printPlist);
	xpc_release(m);
}

static const char usage[] = "Usage: pbs [-debug] [-dump] [-dump_cache] [-read_bundle file] [-update] [-flush] language1 language2...";

static int cli(int argc, char **argv)
{
	static const struct option opts[] = { { "help", 0, 0, 1 }, { "update", 0, 0, 4 }, { "dump", 0, 0, 2 }, { "dump_pboard", 0, 0, 2 }, { "dump_cache", 0, 0, 3 },
		{ "flush", 0, 0, 5 }, { "debug", 0, 0, 6 }, { "mockls", 0, 0, 7 }, { "generate_whitelist", 0, 0, 8 }, { "read_bundle", 1, 0, 9 }, { 0, 0, 0, 0 } };
	int o, dump = 0, dumpCache = 0, update = 0, flush = 0, debug = 0, mock = 0, gen = 0, any;
	const char *bundle = 0;
	NSMutableArray *langs = [NSMutableArray array];

	while ((o = getopt_long_only(argc, argv, "", opts, 0)) != -1) {
		switch (o) {
		case 1: puts(usage); return 0;
		case 2: dump = 1; break;
		case 3: dumpCache = 1; break;
		case 4: update = 1; break;
		case 5: flush = 1; break;
		case 6: debug = 1; break;
		case 7: mock = 1; break;
		case 8: gen = 1; break;
		case 9: bundle = optarg; break;
		default: puts(usage); exit(1);
		}
	}
	for (o = optind; o < argc; o++) {
		NSString *s;

		if (argv[o][0] == '-') { puts(usage); exit(1); }
		if ((s = [NSString stringWithUTF8String:argv[o]])) [langs addObject:s];
	}
	any = dump || dumpCache || update || flush || mock || gen || bundle;
	if (!any && !langs.count) { puts(usage); exit(1); }
	if (bundle) {
		NSString *p = [NSString stringWithUTF8String:bundle];
		PBSAppEntry *e = p ? [[PBSAppEntry alloc] initWithBundlePath:p] : nil;
		NSMutableArray *all = [NSMutableArray array];

		if (!e) { puts(usage); exit(1); }
		[e refresh];
		[e addPublicDictionaries:all];
		NSLog(@"Service entries: %@", all);
		if (getenv("PBS_DUMP_FILE")) [[NSPropertyListSerialization dataWithPropertyList:all format:NSPropertyListBinaryFormat_v1_0 options:0 error:0] writeToFile:[NSString stringWithUTF8String:getenv("PBS_DUMP_FILE")] atomically:YES];	/* tests */
	}
	if (dump) command("get_services_plist", debug, 1);
	if (update) command("get_and_update_services_plist", debug, 0);
	if (flush) command("flush", debug, 0);
	if (mock) { notify_post("com.apple.LaunchServices.DatabaseChange"); puts("Mocking complete"); }
	if (dumpCache) {
		NSData *d = [NSData dataWithContentsOfFile:cacheFilePath()];
		id pl = d ? [NSPropertyListSerialization propertyListWithData:d options:0 format:0 error:0] : nil;

		if (!pl) { printf("Couldn't read %s\n", cacheFilePath().UTF8String); NSLog(@"dump_cache failed with %@", @"(null)"); }
		else puts([[pl description] UTF8String]);
	}
	if (gen) puts("generate_whitelist is not available in release builds. If you need to use this, file a radar with 'Services (AppKit)'");
	if (langs.count) {
		xpc_object_t m = xpc_dictionary_create(0, 0, 0), a = xpc_array_create(0, 0);
		NSUInteger i;

		for (i = 0; i < langs.count; i++) xpc_array_set_string(a, XPC_ARRAY_APPEND, [[langs objectAtIndex:i] UTF8String]);
		xpc_dictionary_set_value(m, "localizations", a);
		xpc_release(a);
		if (debug) xpc_dictionary_set_bool(m, "debug", 1);
		ask(m, 1);
		xpc_release(m);
	}
	return 0;
}

int main(int argc, char **argv)
{
	@autoreleasepool {
		const char *l = getenv("NSRunningFromLaunchd");

		logging = getenv("PBS_LOG") != 0;
		if (l && l[0] == '1' && !l[1]) serve(getenv("PBS_SERVICE") ?: "com.apple.pbs.fetch_services");
		return cli(argc, argv);
	}
}
