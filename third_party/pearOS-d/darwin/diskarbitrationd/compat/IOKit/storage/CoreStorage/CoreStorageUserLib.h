/* CoreStorage is closed and is loaded with dlopen (it is absent here); the types its calls use. */
#pragma once
#include <CoreFoundation/CoreFoundation.h>
typedef CFStringRef CoreStorageLogicalRef;
typedef CFStringRef CoreStorageFamilyRef;
#define kCoreStorageLogicalFamilyUUIDKey "CoreStorageLogicalFamilyUUID"
