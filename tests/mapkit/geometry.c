#include "geometry.h"
#include <assert.h>
#include <math.h>

int main(void)
{
    assert(pear_mapkit_coordinate_valid(0, 0));
    assert(pear_mapkit_coordinate_valid(-90, 180));
    assert(pear_mapkit_coordinate_valid(90, -180));
    assert(!pear_mapkit_coordinate_valid(90.01, 0));
    assert(!pear_mapkit_coordinate_valid(0, -180.01));
    assert(!pear_mapkit_coordinate_valid(NAN, 0));
    assert(!pear_mapkit_coordinate_valid(0, INFINITY));
    assert(pear_mapkit_region_valid(10, 15, 110, 140));
    assert(pear_mapkit_region_valid(0, 0, 180, 360));
    assert(!pear_mapkit_region_valid(0, 0, 0, 1));
    assert(!pear_mapkit_region_valid(0, 0, -1, 1));
    assert(!pear_mapkit_region_valid(0, 0, 181, 1));
    assert(!pear_mapkit_region_valid(0, 0, 1, 361));
    assert(!pear_mapkit_region_valid(0, 0, NAN, 1));
    assert(!pear_mapkit_region_valid(0, 0, 1, INFINITY));
    return 0;
}
