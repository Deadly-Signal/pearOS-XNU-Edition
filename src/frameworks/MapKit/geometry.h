/* Internal, framework-independent validation of geographic view state. */
#ifndef PEAR_MAPKIT_GEOMETRY_H
#define PEAR_MAPKIT_GEOMETRY_H

int pear_mapkit_coordinate_valid(double latitude, double longitude);
int pear_mapkit_region_valid(double latitude, double longitude,
                             double latitude_delta, double longitude_delta);

#endif
