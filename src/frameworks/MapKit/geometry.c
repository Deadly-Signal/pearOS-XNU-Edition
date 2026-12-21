#include "geometry.h"
#include <math.h>

int pear_mapkit_coordinate_valid(double latitude, double longitude)
{
    return isfinite(latitude) && isfinite(longitude) &&
        latitude >= -90.0 && latitude <= 90.0 &&
        longitude >= -180.0 && longitude <= 180.0;
}

int pear_mapkit_region_valid(double latitude, double longitude,
                            double latitude_delta, double longitude_delta)
{
    return pear_mapkit_coordinate_valid(latitude, longitude) &&
        isfinite(latitude_delta) && isfinite(longitude_delta) &&
        latitude_delta > 0.0 && latitude_delta <= 180.0 &&
        longitude_delta > 0.0 && longitude_delta <= 360.0;
}
