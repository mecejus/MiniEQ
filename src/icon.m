// Draws the app icon: three mixing desk faders, black on white. usage: icon <out.png>
#import <Cocoa/Cocoa.h>

static void box(double x, double y, double w, double h, double radius) { // centred on x, y
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x - w / 2, y - h / 2, w, h) xRadius:radius yRadius:radius] fill];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:1024 pixelsHigh:1024
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:image];
        // Coordinates are in a 200 x 200 tile, scaled to Apple's 824 px icon shape inside 1024 px
        NSAffineTransform *t = [NSAffineTransform transform];
        [t translateXBy:100 yBy:100];
        [t scaleBy:824 / 200.0];
        [t concat];

        NSBezierPath *tile = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(0.5, 0.5, 199, 199) xRadius:45 yRadius:45];
        [NSColor.whiteColor set];
        [tile fill];
        [[NSColor colorWithWhite:0 alpha:0.14] set];
        [tile stroke];

        NSColor *ink = [NSColor colorWithSRGBRed:0.086 green:0.086 blue:0.094 alpha:1];
        const double caps[] = {122, 76, 104};
        for (int i = 0; i < 3; i++) {
            double x = 100 + (i - 1) * 46;
            [ink set];
            box(x, 100, 7, 120, 3.5);
            box(x, caps[i], 32, 24, 6);
            [NSColor.whiteColor set];
            box(x, caps[i], 20, 3.5, 1.75); // the grip line
        }
        [[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:YES];
    }
}
