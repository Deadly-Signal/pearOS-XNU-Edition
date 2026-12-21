/* Runtime state and validation checks for the open MapKit view subset. */
#import <MapKit/MapKit.h>
#include <math.h>
#include <stdio.h>

int main(void)
{
    @autoreleasepool {
        MKMapView *view = [[MKMapView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)];
        if (!view || view.mapType != MKMapTypeStandard ||
            !view.zoomEnabled || !view.scrollEnabled) {
            fputs("MapKitFrameworkTest: initial state mismatch\n", stderr);
            return 1;
        }

        CLLocationCoordinate2D center = {47.3769, 8.5417};
        MKCoordinateRegion region = MKCoordinateRegionMake(
            center, MKCoordinateSpanMake(2.0, 3.0));
        [view setRegion:region animated:YES];
        if (view.region.center.latitude != center.latitude ||
            view.region.center.longitude != center.longitude ||
            view.region.span.latitudeDelta != 2.0 ||
            view.region.span.longitudeDelta != 3.0) {
            fputs("MapKitFrameworkTest: valid region was not retained\n", stderr);
            return 1;
        }

        [view setCenterCoordinate:(CLLocationCoordinate2D){-33.8688, 151.2093}
                         animated:NO];
        if (view.centerCoordinate.latitude != -33.8688 ||
            view.centerCoordinate.longitude != 151.2093) {
            fputs("MapKitFrameworkTest: valid center was not retained\n", stderr);
            return 1;
        }

        CLLocationCoordinate2D prior = view.centerCoordinate;
        [view setCenterCoordinate:(CLLocationCoordinate2D){NAN, 0}];
        if (view.centerCoordinate.latitude != prior.latitude ||
            view.centerCoordinate.longitude != prior.longitude) {
            fputs("MapKitFrameworkTest: invalid center changed view state\n", stderr);
            return 1;
        }

        view.mapType = MKMapTypeHybrid;
        if (view.mapType != MKMapTypeHybrid) {
            fputs("MapKitFrameworkTest: supported map type was not retained\n", stderr);
            return 1;
        }
        puts("MapKitFrameworkTest: PASS state and coordinate validation");
    }
    return 0;
}
