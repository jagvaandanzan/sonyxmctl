// Draws XMControl's app icon (a keyboard keycap with headphones on it) and
// writes src/gui/AppIcon.icns. Run from the repo root:
//   clang -fobjc-arc -framework AppKit scripts/make-icon.mm -o /tmp/make-icon && /tmp/make-icon
// Drawn in code, not from SF Symbols: Apple's license forbids symbols in app icons.
#import <AppKit/AppKit.h>
#include <initializer_list>

static NSColor* hex(unsigned v, CGFloat a = 1)
{
    return [NSColor colorWithSRGBRed:((v >> 16) & 0xFF) / 255.0 green:((v >> 8) & 0xFF) / 255.0
                                blue:(v & 0xFF) / 255.0 alpha:a];
}

// All geometry on a 1024 canvas, origin bottom-left (macOS icon grid: 824 body).
static void drawIcon()
{
    NSRect body = NSMakeRect(100, 100, 824, 824);
    NSBezierPath* bodyPath = [NSBezierPath bezierPathWithRoundedRect:body xRadius:185 yRadius:185];

    // Drop shadow under the whole key.
    [NSGraphicsContext saveGraphicsState];
    NSShadow* sh = [NSShadow new];
    sh.shadowOffset = NSMakeSize(0, -14);
    sh.shadowBlurRadius = 28;
    sh.shadowColor = hex(0x000000, 0.45);
    [sh set];
    [hex(0x1A1D24) setFill];
    [bodyPath fill];
    [NSGraphicsContext restoreGraphicsState];

    // Keycap sides: darker, thicker at the bottom so the key reads as raised.
    [[[NSGradient alloc] initWithStartingColor:hex(0x15171D) endingColor:hex(0x2C313B)] drawInBezierPath:bodyPath angle:90];

    // Keycap top face.
    NSRect face = NSMakeRect(150, 210, 724, 664);
    NSBezierPath* facePath = [NSBezierPath bezierPathWithRoundedRect:face xRadius:140 yRadius:140];
    [[[NSGradient alloc] initWithStartingColor:hex(0x323845) endingColor:hex(0x4C5466)] drawInBezierPath:facePath angle:90];
    // Soft top-edge highlight.
    [NSGraphicsContext saveGraphicsState];
    [facePath addClip];
    NSBezierPath* rim = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(face, 2, 2) xRadius:138 yRadius:138];
    rim.lineWidth = 4;
    [[[NSGradient alloc] initWithStartingColor:hex(0xFFFFFF, 0.0) endingColor:hex(0xFFFFFF, 0.22)] drawInBezierPath:rim angle:90];
    [hex(0xFFFFFF, 0.10) setStroke];
    [rim stroke];
    [NSGraphicsContext restoreGraphicsState];

    // Headphones, centered on the face.
    CGFloat cx = 512, cy = 520, r = 200;
    NSBezierPath* band = [NSBezierPath bezierPath];
    [band appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:r startAngle:8 endAngle:172];
    band.lineWidth = 46;
    band.lineCapStyle = NSLineCapStyleRound;
    [hex(0xF3F5F8) setStroke];
    [band stroke];

    NSGradient* cup = [[NSGradient alloc] initWithStartingColor:hex(0x0EA5A0) endingColor:hex(0x5EEAD4)];
    for (int side = -1; side <= 1; side += 2)
    {
        CGFloat x = cx + side * r;
        // Ear cup (accent) with a light hinge where it meets the band.
        NSRect cupRect = NSMakeRect(x - 62, cy - 205, 124, 230);
        NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:cupRect xRadius:58 yRadius:58];
        [NSGraphicsContext saveGraphicsState];
        NSShadow* cs = [NSShadow new];
        cs.shadowOffset = NSMakeSize(0, -6);
        cs.shadowBlurRadius = 12;
        cs.shadowColor = hex(0x000000, 0.35);
        [cs set];
        [cup drawInBezierPath:p angle:90];
        [NSGraphicsContext restoreGraphicsState];
        // Inner pad line, toward the head.
        NSBezierPath* pad = [NSBezierPath bezierPath];
        CGFloat px = x - side * 30;
        [pad moveToPoint:NSMakePoint(px, cupRect.origin.y + 50)];
        [pad lineToPoint:NSMakePoint(px, NSMaxY(cupRect) - 50)];
        pad.lineWidth = 14;
        pad.lineCapStyle = NSLineCapStyleRound;
        [hex(0xFFFFFF, 0.35) setStroke];
        [pad stroke];
    }
}

static NSData* png(int px)
{
    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:px pixelsHigh:px
                                                                 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES
                                                                      isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:0 bitsPerPixel:0];
    rep.size = NSMakeSize(px, px);
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationHigh;
    NSAffineTransform* t = [NSAffineTransform transform];
    [t scaleBy:px / 1024.0];
    [t concat];
    drawIcon();
    [NSGraphicsContext restoreGraphicsState];
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

int main(int argc, char** argv)
{
    @autoreleasepool
    {
        NSString* out = argc > 1 ? @(argv[1]) : @"src/gui/AppIcon.icns";
        NSString* set = [NSTemporaryDirectory() stringByAppendingPathComponent:@"AppIcon.iconset"];
        [NSFileManager.defaultManager removeItemAtPath:set error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:set withIntermediateDirectories:YES attributes:nil error:nil];
        for (int s : {16, 32, 128, 256, 512})
        {
            [png(s) writeToFile:[set stringByAppendingFormat:@"/icon_%dx%d.png", s, s] atomically:YES];
            [png(s * 2) writeToFile:[set stringByAppendingFormat:@"/icon_%dx%d@2x.png", s, s] atomically:YES];
        }
        if (getenv("ICON_PREVIEW"))
            [png(1024) writeToFile:@(getenv("ICON_PREVIEW")) atomically:YES];
        NSTask* t = [NSTask launchedTaskWithLaunchPath:@"/usr/bin/iconutil" arguments:@[ @"-c", @"icns", set, @"-o", out ]];
        [t waitUntilExit];
        return t.terminationStatus;
    }
}
