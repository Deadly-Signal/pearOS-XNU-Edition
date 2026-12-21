/*
 * CoreGraphics file-backed data provider for the PureDarwin API surface.
 *
 * The selected ravynos implementation does not expose the URL constructor
 * used by PureDarwin's CGExtras. Keep file access here, in the CoreGraphics
 * compatibility layer, and let Onyx2D retain the resulting CFData provider.
 */
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFURL.h>
#include <CoreGraphics/CGDataProvider.h>

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

CGDataProviderRef
CGDataProviderCreateWithURL(CFURLRef url)
{
	if (url == NULL || CFGetTypeID(url) != CFURLGetTypeID())
		return NULL;

	CFStringRef scheme = CFURLCopyScheme(url);
	bool is_file_url = scheme != NULL &&
	    CFStringCompare(scheme, CFSTR("file"), kCFCompareCaseInsensitive) ==
	    kCFCompareEqualTo;
	if (scheme != NULL)
		CFRelease(scheme);
	if (!is_file_url)
		return NULL;

	/*
	 * Size the buffer from CoreFoundation's path representation rather than
	 * imposing a fixed path limit on callers.
	 */
	CFStringRef file_path = CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle);
	if (file_path == NULL)
		return NULL;
	CFIndex max_path_bytes = CFStringGetMaximumSizeForEncoding(
	    CFStringGetLength(file_path), kCFStringEncodingUTF8);
	if (max_path_bytes < 0 || (uint64_t)max_path_bytes >= SIZE_MAX) {
		CFRelease(file_path);
		return NULL;
	}
	size_t path_capacity = (size_t)max_path_bytes + 1;
	char *path = malloc(path_capacity);
	if (path == NULL ||
	    !CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path,
	        (CFIndex)path_capacity)) {
		free(path);
		CFRelease(file_path);
		return NULL;
	}
	CFRelease(file_path);

	FILE *file = fopen(path, "rb");
	free(path);
	if (file == NULL)
		return NULL;

	if (fseek(file, 0, SEEK_END) != 0) {
		fclose(file);
		return NULL;
	}
	long file_length = ftell(file);
	if (file_length < 0 || fseek(file, 0, SEEK_SET) != 0) {
		fclose(file);
		return NULL;
	}

	CFMutableDataRef data = CFDataCreateMutable(kCFAllocatorDefault,
	    (CFIndex)file_length);
	if (data == NULL) {
		fclose(file);
		return NULL;
	}
	CFDataSetLength(data, (CFIndex)file_length);
	if (file_length > 0 &&
	    fread(CFDataGetMutableBytePtr(data), 1, (size_t)file_length, file) !=
	        (size_t)file_length) {
		fclose(file);
		CFRelease(data);
		return NULL;
	}
	fclose(file);

	CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
	CFRelease(data);
	return provider;
}
