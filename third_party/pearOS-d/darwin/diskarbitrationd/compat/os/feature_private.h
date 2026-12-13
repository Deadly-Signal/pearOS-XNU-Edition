/* feature flags: all off (libsystem_featureflags reads them from /System/Library/FeatureFlags on a Mac) */
#pragma once
#define os_feature_enabled(domain, feature) (false)
