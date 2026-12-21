/* A stateful MapKit view subset. No map provider is configured. */
#import <MapKit/MapKit.h>
#include "geometry.h"

@implementation MKMapView {
    __unsafe_unretained id _delegate;
    MKCoordinateRegion _region;
    MKMapType _mapType;
    BOOL _zoomEnabled;
    BOOL _scrollEnabled;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        _region = MKCoordinateRegionMake((CLLocationCoordinate2D){0, 0},
                                         MKCoordinateSpanMake(180, 360));
        _mapType = MKMapTypeStandard;
        _zoomEnabled = YES;
        _scrollEnabled = YES;
    }
    return self;
}

- (id)delegate { return _delegate; }
- (void)setDelegate:(id)delegate { _delegate = delegate; }
- (MKCoordinateRegion)region { return _region; }
- (void)setRegion:(MKCoordinateRegion)region { [self setRegion:region animated:NO]; }
- (void)setRegion:(MKCoordinateRegion)region animated:(BOOL)animated
{
    (void)animated;
    if (!pear_mapkit_region_valid(region.center.latitude, region.center.longitude,
                                  region.span.latitudeDelta, region.span.longitudeDelta))
        return;
    _region = region;
    [self setNeedsDisplay:YES];
}

- (CLLocationCoordinate2D)centerCoordinate { return _region.center; }
- (void)setCenterCoordinate:(CLLocationCoordinate2D)coordinate
{
    [self setCenterCoordinate:coordinate animated:NO];
}
- (void)setCenterCoordinate:(CLLocationCoordinate2D)coordinate animated:(BOOL)animated
{
    (void)animated;
    if (!pear_mapkit_coordinate_valid(coordinate.latitude, coordinate.longitude))
        return;
    _region.center = coordinate;
    [self setNeedsDisplay:YES];
}

- (MKMapType)mapType { return _mapType; }
- (void)setMapType:(MKMapType)mapType
{
    if (mapType != MKMapTypeStandard && mapType != MKMapTypeSatellite &&
        mapType != MKMapTypeHybrid)
        return;
    _mapType = mapType;
    [self setNeedsDisplay:YES];
}
- (BOOL)isZoomEnabled { return _zoomEnabled; }
- (void)setZoomEnabled:(BOOL)enabled { _zoomEnabled = enabled; }
- (BOOL)isScrollEnabled { return _scrollEnabled; }
- (void)setScrollEnabled:(BOOL)enabled { _scrollEnabled = enabled; }

/* Deliberately transparent: absent a data source, do not draw fake geography. */
- (void)drawRect:(NSRect)dirtyRect { (void)dirtyRect; }
@end
