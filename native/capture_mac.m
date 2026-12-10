#import "mac_platform.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>

void ps_bmp_header(uint8_t h[54], int32_t w, int32_t hh) {
  memset(h, 0, 54);
  uint32_t img = (uint32_t)((size_t)w * (size_t)hh * 4);
  uint32_t size = 54u + img, off = 54u, hsize = 40u;
  int32_t neg_h = -hh;
  uint16_t planes = 1, bits = 32;
  h[0] = 'B';
  h[1] = 'M';
  memcpy(h + 2, &size, 4);
  memcpy(h + 10, &off, 4);
  memcpy(h + 14, &hsize, 4);
  memcpy(h + 18, &w, 4);
  memcpy(h + 22, &neg_h, 4);
  memcpy(h + 26, &planes, 2);
  memcpy(h + 28, &bits, 2);
  memcpy(h + 34, &img, 4);
}

static moonbit_bytes_t ps_raw_bmp(const uint8_t *bits, int32_t w, int32_t hh, int32_t pitch) {
  if (!bits || w <= 0 || hh <= 0)
    return moonbit_make_bytes(0, 0);
  size_t row = (size_t)w * 4;
  if ((size_t)pitch < row)
    return moonbit_make_bytes(0, 0);
  size_t img = row * (size_t)hh;
  moonbit_bytes_t b = moonbit_make_bytes((int32_t)(54 + img), 0);
  ps_bmp_header(b, w, hh);
  if ((size_t)pitch == row) {
    memcpy(b + 54, bits, img);
  } else {
    for (int32_t y = 0; y < hh; y++)
      memcpy(b + 54 + (size_t)y * row, bits + (size_t)y * (size_t)pitch, row);
  }
  return b;
}

static BOOL pending, captureOpen;
static NSData *capturePixels;
static const uint8_t *capBits;
static int width, height, pitch;
static double elapsed;
static NSScreen *capturedScreen;
static NSRect bounds;
static NSRect workBounds;
static CGFloat scale;
static NSString *windows;

CGDirectDisplayID ps_display_id(NSScreen *s) {
  return [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

NSScreen *ps_mouse_screen(void) {
  NSPoint p = NSEvent.mouseLocation;
  for (NSScreen *s in NSScreen.screens)
    if (NSPointInRect(p, s.frame))
      return s;
  return NSScreen.mainScreen;
}

NSRect ps_screen_pixels(NSScreen *s, NSRect f) {
  CGRect origin = CGDisplayBounds(ps_display_id(s));
  CGFloat k = s.backingScaleFactor;
  return NSMakeRect(origin.origin.x + (NSMinX(f) - NSMinX(s.frame)) * k,
                    origin.origin.y + (NSMaxY(s.frame) - NSMaxY(f)) * k, NSWidth(f) * k, NSHeight(f) * k);
}
NSRect ps_screen_points(NSScreen *s, NSRect p) {
  CGRect origin = CGDisplayBounds(ps_display_id(s));
  CGFloat k = s.backingScaleFactor;
  return NSMakeRect(NSMinX(s.frame) + (NSMinX(p) - origin.origin.x) / k,
                    NSMaxY(s.frame) - (NSMaxY(p) - origin.origin.y) / k, NSWidth(p) / k, NSHeight(p) / k);
}

NSScreen *ps_capture_screen(void) { return capturedScreen; }

@interface PSCaptureDisplay : NSObject
@property(strong) NSScreen *screen;
@property(strong) NSImage *picture;
@property(strong) NSData *samplePixels;
@property CGRect sampleRect;
@property(copy) NSString *windows;
@property(strong) NSPanel *panel;
@end
@implementation PSCaptureDisplay
@end

static NSArray<PSCaptureDisplay *> *displayShots;
static int sessionID;
static BOOL masksVisible;
static NSTimer *pickerTimer;
static NSPanel *pickerPanel;
static NSPanel *handoffPanel;
static void showMasks(BOOL show);

void ps_display_presented(void) {
  [handoffPanel orderOut:nil];
  handoffPanel.ignoresMouseEvents = NO;
  handoffPanel.level = NSScreenSaverWindowLevel;
  handoffPanel = nil;
}

void ps_capture_release(void) {
  ps_display_presented();
  showMasks(NO);
  displayShots = nil;
  sessionID++;
  capturedScreen = nil;
  capturePixels = nil;
  capBits = NULL;
  windows = nil;
  width = height = pitch = 0;
}
void ps_capture_open(int on) { captureOpen = on != 0; }

static NSString *windowList(CGDirectDisplayID displayID, CGFloat k) {
  NSMutableString *list = [NSMutableString string];
  CGRect displayBounds = CGDisplayBounds(displayID);
  pid_t ownPID = NSProcessInfo.processInfo.processIdentifier;
  // CGWindowListCopyWindowInfo returns windows in strict WindowServer front-to-back Z-order with alpha & layer,
  // unlike SCShareableContent.windows which is not guaranteed Z-ordered and lacks alpha filtering.
  CFArrayRef raw = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
  if (!raw)
    return list;
  NSArray<NSDictionary *> *items = CFBridgingRelease(raw);
  for (NSDictionary *info in items) {
    NSNumber *layerNum = info[(id)kCGWindowLayer];
    if (!layerNum)
      continue;
    int layer = layerNum.intValue;
    if (layer < 0 || layer >= 20)
      continue;
    NSNumber *pidNum = info[(id)kCGWindowOwnerPID];
    if (pidNum && pidNum.intValue == ownPID) {
      NSNumber *num = info[(id)kCGWindowNumber];
      if (!num || !ps_is_own_selectable_window_number(num.integerValue))
        continue;
    }
    NSNumber *alphaNum = info[(id)kCGWindowAlpha];
    if (alphaNum && alphaNum.doubleValue <= 0.01)
      continue;
    NSDictionary *boundsDict = info[(id)kCGWindowBounds];
    CGRect wf = CGRectZero;
    if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &wf))
      continue;
    if (wf.size.width < 8 || wf.size.height < 8)
      continue;
    CGRect r = CGRectIntersection(displayBounds, wf);
    if (CGRectIsNull(r) || r.size.width < 8 || r.size.height < 8)
      continue;
    [list appendFormat:@"%.0f,%.0f,%.0f,%.0f\n",
                       (r.origin.x - displayBounds.origin.x) * k,
                       (r.origin.y - displayBounds.origin.y) * k,
                       r.size.width * k, r.size.height * k];
  }
  return list;
}

static NSData *imagePixels(CGImageRef image, BOOL bmpHeader) {
  if (!image)
    return nil;
  int w = (int)CGImageGetWidth(image);
  int h = (int)CGImageGetHeight(image);
  if (w <= 0 || h <= 0)
    return nil;
  int stride = w * 4;
  size_t length = (size_t)stride * h;
  if (length > INT32_MAX - 64) return nil;
  // Leave aligned pixel storage and room immediately before it for a BMP file header.
  uint8_t *allocation = malloc(length + (bmpHeader ? 64 : 0));
  if (!allocation)
    return nil;
  uint8_t *buf = allocation + (bmpHeader ? 64 : 0);
  if (bmpHeader) ps_bmp_header(buf - 54, w, h);
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(buf, (size_t)w, (size_t)h, 8, (size_t)stride, space,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGColorSpaceRelease(space);
  if (!ctx) {
    free(allocation);
    return nil;
  }
  CGContextSetBlendMode(ctx, kCGBlendModeCopy);
  CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
  CGContextRelease(ctx);
  return [[NSData alloc] initWithBytesNoCopy:buf length:length deallocator:^(void *bytes, NSUInteger count) { free(allocation); }];
}

static BOOL keepImage(CGImageRef image) {
  NSData *pixels = imagePixels(image, YES);
  if (!pixels) return NO;
  capturePixels = pixels;
  capBits = capturePixels.bytes;
  width = (int)CGImageGetWidth(image);
  height = (int)CGImageGetHeight(image);
  pitch = width * 4;
  return YES;
}

static void selectGeometry(NSScreen *s) {
  capturedScreen = s;
  bounds = ps_screen_pixels(s, s.frame);
  scale = s.backingScaleFactor;
  NSRect vf = s.visibleFrame;
  workBounds = NSMakeRect((NSMinX(vf) - NSMinX(s.frame)) * scale,
                          (NSMaxY(s.frame) - NSMaxY(vf)) * scale,
                          NSWidth(vf) * scale, NSHeight(vf) * scale);
}

// Standby screens accept the first click without stealing keyboard focus from the editor.
@interface PSSelectionMask : NSView
@property(weak) PSCaptureDisplay *shot;
@property NSPoint start;
@property NSPoint end;
@property BOOL dragging;
@property BOOL moved;
@property(strong) NSTrackingArea *tracking;
@end
@implementation PSSelectionMask
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (NSPoint)point:(NSEvent *)event {
  NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
  return NSMakePoint(MAX(0, MIN(NSWidth(self.bounds), p.x)), MAX(0, MIN(NSHeight(self.bounds), p.y)));
}
- (NSRect)selection {
  return NSMakeRect(MIN(_start.x,_end.x), MIN(_start.y,_end.y), fabs(_start.x-_end.x), fabs(_start.y-_end.y));
}
- (void)drawRect:(NSRect)dirty {
  [_shot.picture drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1 respectFlipped:YES hints:nil];
  NSBezierPath *mask = [NSBezierPath bezierPathWithRect:self.bounds];
  if (_moved) {
    [mask appendBezierPathWithRect:self.selection];
    mask.windingRule = NSWindingRuleEvenOdd;
  }
  [[NSColor colorWithWhite:0 alpha:114.0 / 255.0] setFill];
  [mask fill];
  if (_moved) { [NSColor.systemBlueColor setStroke]; [NSBezierPath strokeRect:self.selection]; }
}
- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (_tracking) [self removeTrackingArea:_tracking];
  _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingInVisibleRect |
      NSTrackingActiveAlways | NSTrackingCursorUpdate | NSTrackingMouseEnteredAndExited |
      NSTrackingMouseMoved owner:self userInfo:nil];
  [self addTrackingArea:_tracking];
}
- (void)trackSelectionCursor {
  if (masksVisible && self.window.visible && !self.window.ignoresMouseEvents)
    [NSCursor.crosshairCursor set];
}
- (void)mouseEntered:(NSEvent *)event { [self trackSelectionCursor]; }
- (void)mouseMoved:(NSEvent *)event { [self trackSelectionCursor]; }
- (void)cursorUpdate:(NSEvent *)event { [self trackSelectionCursor]; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor]; }
- (void)mouseDown:(NSEvent *)e { _start = _end = [self point:e]; _dragging = YES; _moved = NO; }
- (void)mouseDragged:(NSEvent *)e {
  if (!_dragging) return;
  _end = [self point:e];
  _moved |= fabs(_end.x-_start.x) >= 3 || fabs(_end.y-_start.y) >= 3;
  self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)e {
  if (!_dragging) return;
  [self mouseDragged:e];
  _dragging = NO;
  self.needsDisplay = YES;
  NSUInteger index = [displayShots indexOfObjectIdenticalTo:_shot];
  if (index == NSNotFound) return;
  NSScreen *s = _shot.screen;
  CGFloat k = s.backingScaleFactor;
  NSRect r = ps_screen_pixels(s, s.frame), work = ps_screen_pixels(s, s.visibleFrame);
  ps_post(@{@"do":@"select-display", @"session":@(sessionID), @"index":@(index),
    @"x":@(r.origin.x), @"y":@(r.origin.y), @"w":@(r.size.width), @"h":@(r.size.height),
    @"wx":@(work.origin.x-r.origin.x), @"wy":@(work.origin.y-r.origin.y), @"ww":@(work.size.width), @"wh":@(work.size.height),
    @"scale":@(k), @"sx":@(_start.x*k), @"sy":@(_start.y*k), @"ex":@(_end.x*k), @"ey":@(_end.y*k), @"drag":@(_moved ? 1 : 0)});
}
@end

int ps_use_display(int session, int index) {
  if (!captureOpen || !masksVisible || session != sessionID || index < 0 || (NSUInteger)index >= displayShots.count) return 0;
  PSCaptureDisplay *shot = displayShots[index];
  if (shot.screen == capturedScreen) return 0;
  if (![NSScreen.screens containsObject:shot.screen] ||
      !keepImage([shot.picture CGImageForProposedRect:NULL context:nil hints:nil])) return 0;
  // Keep the last selection frame above the editor while it moves and uploads the new display.
  ps_display_presented();
  handoffPanel = shot.panel;
  handoffPanel.level = NSScreenSaverWindowLevel + 1;
  handoffPanel.ignoresMouseEvents = YES;
  showMasks(NO);
  selectGeometry(shot.screen);
  windows = shot.windows;
  return 1;
}

// Sample the same immutable sRGB capture used for export, before the dimming mask is drawn.
typedef struct {
  const uint8_t *bits;
  int width, height, x, y, originX, originY;
} PSPixelSample;

static PSPixelSample sampleAt(NSScreen *screen, NSPoint point) {
  PSPixelSample sample = {0};
  if (!screen || !NSPointInRect(point, screen.frame)) return sample;
  NSRect r = screen.frame;
  if (ps_display_id(screen) == ps_display_id(capturedScreen)) {
    sample = (PSPixelSample){capBits, width, height};
    sample.x = MIN(width - 1, (int)((point.x - NSMinX(r)) * width / NSWidth(r)));
    sample.y = MIN(height - 1, (int)((NSMaxY(r) - point.y) * height / NSHeight(r)));
  } else {
    for (PSCaptureDisplay *shot in displayShots) {
      if (ps_display_id(shot.screen) != ps_display_id(screen) || !shot.picture) continue;
      CGImageRef image = [shot.picture CGImageForProposedRect:NULL context:nil hints:nil];
      if (!image) break;
      int w = (int)CGImageGetWidth(image), h = (int)CGImageGetHeight(image);
      int x = MIN(w - 1, (int)((point.x - NSMinX(r)) * w / NSWidth(r)));
      int y = MIN(h - 1, (int)((NSMaxY(r) - point.y) * h / NSHeight(r)));
      CGRect full = CGRectMake(0, 0, w, h);
      CGRect grid = CGRectIntersection(full, CGRectMake(x - 9, y - 6, 19, 13));
      if (!shot.samplePixels || !CGRectContainsRect(shot.sampleRect, grid)) {
        CGRect tile = CGRectIntersection(full, CGRectMake(x - 64, y - 64, 128, 128));
        CGImageRef crop = CGImageCreateWithImageInRect(image, tile);
        if (!crop) break;
        NSData *pixels = imagePixels(crop, NO);
        CGImageRelease(crop);
        if (!pixels) break;
        shot.samplePixels = pixels;
        shot.sampleRect = tile;
      }
      CGRect tile = shot.sampleRect;
      sample = (PSPixelSample){shot.samplePixels.bytes, (int)tile.size.width, (int)tile.size.height,
                               x, y, (int)tile.origin.x, (int)tile.origin.y};
      break;
    }
  }
  return sample;
}

static int sampleRGB(PSPixelSample s, int x, int y) {
  x -= s.originX;
  y -= s.originY;
  if (!s.bits || x < 0 || y < 0 || x >= s.width || y >= s.height) return -1;
  const uint8_t *p = s.bits + ((size_t)y * s.width + x) * 4;
  return (p[2] << 16) | (p[1] << 8) | p[0];
}

int ps_picker_color(void) {
  if (!masksVisible) return -1;
  PSPixelSample s = sampleAt(ps_mouse_screen(), NSEvent.mouseLocation);
  return sampleRGB(s, s.x, s.y);
}

@interface PSPickerView : NSView
@property CGDirectDisplayID displayID;
@property int px, py;
@property(copy) NSString *label;
@property(strong) NSBitmapImageRep *grid;
@end
@implementation PSPickerView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
  [NSColor.blackColor setFill];
  NSRectFill(self.bounds);
  NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationNone;
  [_grid drawInRect:NSMakeRect(1, 1, 152, 104) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1 respectFlipped:YES hints:nil];
  [NSColor.whiteColor setStroke];
  [NSBezierPath strokeRect:NSMakeRect(73, 49, 8, 8)];
  [_label drawAtPoint:NSMakePoint(4, 109) withAttributes:@{NSForegroundColorAttributeName:NSColor.whiteColor,
      NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium]}];
}
@end

static void updatePicker(void) {
  NSPoint p = NSEvent.mouseLocation;
  NSScreen *screen = ps_mouse_screen();
  PSPixelSample s = sampleAt(screen, p);
  if (!s.bits) { [pickerPanel orderOut:nil]; return; }
  if (!pickerPanel) {
    pickerPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 154, 129)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    pickerPanel.ignoresMouseEvents = YES;
    pickerPanel.level = NSScreenSaverWindowLevel + 2;
    pickerPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    PSPickerView *view = [[PSPickerView alloc] initWithFrame:NSMakeRect(0, 0, 154, 129)];
    view.grid = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:19 pixelsHigh:13 bitsPerSample:8
        samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    pickerPanel.contentView = view;
  }
  PSPickerView *view = (PSPickerView *)pickerPanel.contentView;
  CGDirectDisplayID did = ps_display_id(screen);
  if (pickerPanel.visible && did == view.displayID && s.x == view.px && s.y == view.py) return;
  view.displayID = did;
  view.px = s.x;
  view.py = s.y;
  for (int j = 0; j < 13; j++) {
    uint8_t *dst = view.grid.bitmapData + j * view.grid.bytesPerRow;
    for (int i = 0; i < 19; i++, dst += 3) {
      int rgb = MAX(0, sampleRGB(s, s.x + i - 9, s.y + j - 6));
      dst[0] = rgb >> 16; dst[1] = rgb >> 8; dst[2] = rgb;
    }
  }
  view.label = [NSString stringWithFormat:@"%d, %d   #%06X", s.x, s.y, sampleRGB(s, s.x, s.y)];
  NSRect r = screen.frame;
  NSSize size = pickerPanel.frame.size;
  CGFloat x = p.x + 20 + size.width <= NSMaxX(r) ? p.x + 20 : p.x - size.width - 20;
  CGFloat y = p.y - 24 - size.height >= NSMinY(r) ? p.y - 24 - size.height : p.y + 24;
  [pickerPanel setFrameOrigin:NSMakePoint(x, y)];
  view.needsDisplay = YES;
  if (!pickerPanel.visible) [pickerPanel orderFrontRegardless];
}

static void showMasks(BOOL show) {
  masksVisible = show;
  for (PSCaptureDisplay *shot in displayShots) {
    if (handoffPanel && shot.panel == handoffPanel) continue;
    if (!show || shot.screen == capturedScreen || !shot.picture || ![NSScreen.screens containsObject:shot.screen]) {
      [shot.panel orderOut:nil];
      continue;
    }
    if (!shot.panel) {
      NSPanel *panel = [[NSPanel alloc] initWithContentRect:shot.screen.frame
          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
      panel.level = NSScreenSaverWindowLevel;
      panel.hidesOnDeactivate = NO;
      panel.acceptsMouseMovedEvents = YES;
      panel.hasShadow = NO;
      panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
      PSSelectionMask *mask = [[PSSelectionMask alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(shot.screen.frame), NSHeight(shot.screen.frame))];
      mask.shot = shot;
      panel.contentView = mask;
      shot.panel = panel;
    }
    PSSelectionMask *mask = (PSSelectionMask *)shot.panel.contentView;
    mask.dragging = mask.moved = NO;
    mask.needsDisplay = YES;
    [shot.panel setFrame:shot.screen.frame display:YES];
    [shot.panel orderFrontRegardless];
  }
  // Set the cursor without waiting for mouse movement. AppKit can reset it as
  // the capture windows become active, so maintain it while awaiting selection.
  if (show) {
    [NSCursor.crosshairCursor set];
    updatePicker();
    if (!pickerTimer) {
      pickerTimer = [NSTimer timerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *timer) {
        updatePicker();
        NSPoint p = NSEvent.mouseLocation;
        if (capturedScreen && NSPointInRect(p, capturedScreen.frame)) {
          [NSCursor.crosshairCursor set];
        } else {
          for (PSCaptureDisplay *shot in displayShots) {
            NSPanel *panel = shot.panel;
            if (panel.visible && !panel.ignoresMouseEvents && NSPointInRect(p, panel.frame)) {
              [NSCursor.crosshairCursor set];
              break;
            }
          }
        }
      }];
      [NSRunLoop.mainRunLoop addTimer:pickerTimer forMode:NSRunLoopCommonModes];
    }
  } else {
    [pickerPanel orderOut:nil];
    [pickerTimer invalidate];
    pickerTimer = nil;
  }
}

void ps_capture_masks(int show) { showMasks(show != 0); }

static void permissionHelp(void) {
  BOOL zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
  NSAlert *alert = [NSAlert new];
  alert.messageText = zh ? @"允许 PinShot 截取屏幕" : @"Allow PinShot to capture your screen";
  alert.informativeText = zh ? @"在「屏幕与系统音频录制」中开启 PinShot。如果列表里没有它，点＋并选择当前的 "
                               @"PinShot.app。授权后请退出并重新打开应用。"
                             : @"Enable PinShot in Screen & System Audio Recording. If it is missing, use + "
                               @"to select this PinShot.app. Quit and reopen the app after granting access.";
  [alert addButtonWithTitle:zh ? @"打开系统设置" : @"Open System Settings"];
  [alert addButtonWithTitle:zh ? @"取消" : @"Cancel"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    [NSWorkspace.sharedWorkspace
        openURL:[NSURL URLWithString:
                           @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
  }
}

static void capture(BOOL interactive, void (^done)(BOOL)) {
  if (pending || captureOpen) {
    done(NO);
    return;
  }
  pending = YES;
  if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
    if (interactive)
      permissionHelp();
    pending = NO;
    done(NO);
    return;
  }
  ps_capture_release();
  double start = ps_now_ms();
  NSScreen *s = ps_mouse_screen();
  selectGeometry(s);
  NSMutableArray<PSCaptureDisplay *> *shots = [NSMutableArray array];
  for (NSScreen *screen in (interactive ? NSScreen.screens : @[s])) {
    PSCaptureDisplay *shot = [PSCaptureDisplay new];
    shot.screen = screen;
    shot.windows = windowList(ps_display_id(screen), screen.backingScaleFactor);
    [shots addObject:shot];
  }
  void (^finish)(CGImageRef, NSString *, NSError *) = ^(CGImageRef image, NSString *list, NSError *error) {
    if (image)
      CGImageRetain(image);
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL ok = keepImage(image);
      if (image)
        CGImageRelease(image);
      elapsed = ps_now_ms() - start;
      pending = NO;
      if (ok) {
        windows = list;
        if (interactive) {
          captureOpen = YES;
          ps_post(@{
            @"do" : @"prepare",
            @"x" : @(bounds.origin.x),
            @"y" : @(bounds.origin.y),
            @"w" : @(width),
            @"h" : @(height),
            @"wx" : @(lrint(workBounds.origin.x)),
            @"wy" : @(lrint(workBounds.origin.y)),
            @"ww" : @(lrint(workBounds.size.width)),
            @"wh" : @(lrint(workBounds.size.height)),
            @"dpi" : @(scale * 96),
            @"t" : @(start)
          });
          ps_post(@{@"do" : @"capture"});
        }
      } else if (interactive) {
        ps_capture_release();
        NSLog(@"PinShot capture: %@", error);
        ps_post(@{@"do" : @"capture-failed"});
      }
      done(ok);
    });
  };
  void (^available)(SCShareableContent *, NSError *) = ^(SCShareableContent *content, NSError *error) {
    dispatch_group_t group = dispatch_group_create();
    for (PSCaptureDisplay *shot in shots) {
      NSScreen *screen = shot.screen;
      SCDisplay *display = nil;
      for (SCDisplay *candidate in content.displays) {
        if (candidate.displayID == ps_display_id(screen)) { display = candidate; break; }
      }
      if (!display) continue;
      SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
      SCStreamConfiguration *cfg = [SCStreamConfiguration new];
      cfg.width = (size_t)NSWidth(screen.frame) * screen.backingScaleFactor;
      cfg.height = (size_t)NSHeight(screen.frame) * screen.backingScaleFactor;
      cfg.scalesToFit = NO;
      cfg.pixelFormat = kCVPixelFormatType_32BGRA;
      cfg.colorSpaceName = kCGColorSpaceSRGB;
      cfg.showsCursor = NO;
#if defined(__MAC_14_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_14_0
      if (@available(macOS 14.0, *)) {
        cfg.captureResolution = SCCaptureResolutionBest;
      }
#endif
#if defined(__MAC_15_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= __MAC_15_0
      if (@available(macOS 15.0, *)) {
        cfg.captureDynamicRange = SCCaptureDynamicRangeSDR;
      }
#endif
      dispatch_group_enter(group);
      [SCScreenshotManager captureImageWithFilter:filter configuration:cfg
          completionHandler:^(CGImageRef image, NSError *err) {
            if (image) shot.picture = [[NSImage alloc] initWithCGImage:image size:screen.frame.size];
            else NSLog(@"PinShot display capture: %@", err);
            dispatch_group_leave(group);
          }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
      if (interactive && shots.count > 1) displayShots = shots;
      for (PSCaptureDisplay *shot in shots) {
        if (ps_display_id(shot.screen) == ps_display_id(s)) {
          finish([shot.picture CGImageForProposedRect:NULL context:nil hints:nil], shot.windows, error);
          return;
        }
      }
      finish(NULL, nil, error);
    });
  };
  [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES completionHandler:available];
}

void ps_capture_ask(void) { capture(YES, ^(BOOL ok) { (void)ok; }); }
int ps_capture_now(void) {
  __block BOOL finished = NO, success = NO;
  capture(NO, ^(BOOL ok) {
    success = ok;
    finished = YES;
  });
  while (!finished) {
    @autoreleasepool {
      [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  return success;
}
moonbit_bytes_t ps_capture_info(void) {
  return ps_string(capBits ? [NSString stringWithFormat:@"%.0f,%.0f,%d,%d,%.0f,%.2f,sck", bounds.origin.x,
                                                        bounds.origin.y, width, height, scale * 96, elapsed]
                           : @"");
}
moonbit_bytes_t ps_capture_take(void) {
  if (!capBits || width <= 0 || height <= 0)
    return moonbit_make_bytes(0, 0);
  return ps_raw_bmp(capBits, width, height, pitch);
}
int32_t ps_capture_bmp_len(void) { return capBits ? (int32_t)(54 + capturePixels.length) : 0; }
const void *ps_capture_bmp_ptr(void) { return capBits ? capBits - 54 : NULL; }
// The provider retains the immutable capture even after the overlay opens another screenshot.
CGImageRef ps_capture_crop_image(int x, int y, int w, int h) {
  if (!capturePixels || x < 0 || y < 0 || w <= 0 || h <= 0 || x > width - w || y > height - h) return NULL;
  CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)capturePixels);
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGImageRef full = CGImageCreate(width, height, 8, 32, pitch, space,
      kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, provider, NULL, false, kCGRenderingIntentDefault);
  CGColorSpaceRelease(space);
  CGDataProviderRelease(provider);
  if (!full) return NULL;
  CGImageRef crop = CGImageCreateWithImageInRect(full, CGRectMake(x, y, w, h));
  CGImageRelease(full);
  return crop;
}

moonbit_bytes_t ps_capture_crop_rgba(int32_t x, int32_t y, int32_t w, int32_t h) {
  if (!capBits || width <= 0 || height <= 0 || x < 0 || y < 0 || w <= 0 || h <= 0)
    return moonbit_make_bytes(0, 0);
  if (x > width - w || y > height - h)
    return moonbit_make_bytes(0, 0);
  size_t n = (size_t)w * (size_t)h * 4;
  if (n > 0x7FFFFFFFu)
    return moonbit_make_bytes(0, 0);
  moonbit_bytes_t out = moonbit_make_bytes((int32_t)n, 0);
  for (int32_t row = 0; row < h; row++) {
    const uint8_t *s = capBits + (size_t)(y + row) * (size_t)pitch + (size_t)x * 4;
    uint8_t *d = (uint8_t *)out + (size_t)row * (size_t)w * 4;
    for (int32_t col = 0; col < w; col++, s += 4, d += 4) {
      d[0] = s[2];
      d[1] = s[1];
      d[2] = s[0];
      d[3] = 255;
    }
  }
  return out;
}
moonbit_bytes_t ps_windows(void) { return ps_string(windows); }
int ps_window_shows(int of, int i, int x, int y) {
  (void)of;
  (void)i;
  (void)x;
  (void)y;
  return 0;
}
int ps_pixel(int x, int y) {
  if (!capBits || x < 0 || y < 0 || x >= width || y >= height)
    return -1;
  const uint8_t *p = capBits + (size_t)y * pitch + (size_t)x * 4;
  return (p[2] << 16) | (p[1] << 8) | p[0];
}
int ps_mean(int x, int y, int cell) {
  if (!capBits)
    return 0x808080;
  int x0 = x < 0 ? 0 : x, y0 = y < 0 ? 0 : y;
  int x1 = x + cell > width ? width : x + cell, y1 = y + cell > height ? height : y + cell;
  if (x1 <= x0 || y1 <= y0)
    return 0x808080;
  int step = cell >= 24 ? 4 : (cell >= 8 ? 2 : 1);
  unsigned r = 0, g = 0, b = 0, n = 0;
  for (int yy = y0; yy < y1; yy += step) {
    const uint8_t *p = capBits + (size_t)yy * pitch + (size_t)x0 * 4;
    for (int xx = x0; xx < x1; xx += step, p += 4 * step) {
      b += p[0];
      g += p[1];
      r += p[2];
      n++;
    }
  }
  unsigned qr = r / n / 4 * 4 + 2, qg = g / n / 4 * 4 + 2, qb = b / n / 4 * 4 + 2;
  return (int)((qr << 16) | (qg << 8) | qb);
}
