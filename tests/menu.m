// Drives the real menu in-process. Run with CFFIXED_USER_HOME set to a scratch folder.
// usage: menutest <panel.png>
#define main app_main
#import "../src/main.m"
#undef main
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
static NSEvent *key(NSString *k){return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:0 context:nil characters:k charactersIgnoringModifiers:k isARepeat:NO keyCode:0];}
static void check(BOOL ok,NSString*what){printf("%s %s\n",ok?"ok  ":"FAIL",what.UTF8String);fflush(stdout);}
// Level in dB of a 1 kHz tone after the EQ chain that is running right now
static double level(void){static int n=0;double e=0;for(int b=0;b<60;b++){for(int i=0;i<512;i++,n++)gIn[0][i]=gIn[1][i]=0.01*sin(2*M_PI*1000*n/48000.0);
  setListFrames(gInList,512);setListFrames(gOutList,512);OSStatus err;gRender(512,gOutList,&err);if(b>=40)for(int i=0;i<512;i++)e+=gOut[1][i]*gOut[1][i];}return 10*log10(e/(20*512)/(0.00005));}
int main(int c,char**v){
  NSString*png=@(v[1]);
  [NSUserDefaults.standardUserDefaults setVolatileDomain:@{@"loginItemSet":@YES,@"enabled":@NO} forName:NSArgumentDomain];
  dispatch_after(dispatch_time(0,NSEC_PER_SEC),dispatch_get_main_queue(),^{
    AppDelegate*d=(id)NSApp.delegate; MiniEQ*eq=[d valueForKey:@"_eq"]; NSPopover*pop=[d valueForKey:@"_popover"];
    eq.config=loadConfig(&(NSString*){nil}); NSView*panel=[d makePanel]; CurveView*p=[d valueForKey:@"_view"]; Switch*row=[d valueForKey:@"_switch"];
    check(panel.subviews.count==3,@"panel is only the curve, one line of text and the switch");
    // host the panel in an offscreen window and send it real mouse events
    NSWindow*w=[[NSWindow alloc]initWithContentRect:NSOffsetRect(panel.frame,-3000,-3000) styleMask:0 backing:NSBackingStoreBuffered defer:NO]; w.releasedWhenClosed=NO;
    void(^host)(void)=^{NSView*h=[[NSView alloc]initWithFrame:panel.frame];w.contentView=h;[h addSubview:panel];[w orderFrontRegardless];}; host();
    NSEvent*(^ev)(NSEventType,NSPoint,int)=^(NSEventType t,NSPoint at,int n){return [NSEvent mouseEventWithType:t location:NSMakePoint(at.x,at.y+p.frame.origin.y) modifierFlags:0 timestamp:0 windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:n pressure:1];};
    void(^drag)(NSPoint,NSPoint)=^(NSPoint a,NSPoint b){[NSApp postEvent:ev(NSEventTypeLeftMouseDragged,NSMakePoint((a.x+b.x)/2,(a.y+b.y)/2),1) atStart:NO];[NSApp postEvent:ev(NSEventTypeLeftMouseDragged,b,1) atStart:NO];[NSApp postEvent:ev(NSEventTypeLeftMouseUp,b,1) atStart:NO];[p mouseDown:ev(NSEventTypeLeftMouseDown,a,1)];};
    double(^gain)(int)=^(int i){return [eq.config[@"bands"][i][@"gain"] doubleValue];};
    NSArray*before=[eq.config[@"bands"] copy];
    [eq makeEngineAtRate:48000]; double a=level(),g0=gain(5);
    NSPoint k=[p point:5]; k.x+=3;k.y+=3; drag(k,k); check(fabs(gain(5)-g0)<0.051,@"grabbing a point without moving it changes nothing");
    NSPoint to=NSMakePoint(k.x+60,[p yForGain:10]+3); drag(k,to); double b=level(); printf("     1 kHz point %.1f -> %.1f dB, level %.2f -> %.2f dB\n",g0,gain(5),a,b);
    check(fabs(gain(5)-10)<0.11&&fabs(b-a-(gain(5)-g0))<0.5,@"dragging a point changes the sound live");
    BOOL same=YES; for(int i=0;i<10;i++)if(i!=5&&![eq.config[@"bands"][i] isEqual:before[i]])same=NO; check(same,@"the other points stay put");
    drag([p point:5],NSMakePoint([p point:5].x,9999)); check(gain(5)==24,@"stops at +24"); drag([p point:5],NSMakePoint([p point:5].x,-9999)); check(gain(5)==-24,@"stops at -24");
    [p mouseDown:ev(NSEventTypeLeftMouseDown,[p point:5],2)]; check(gain(5)==0,@"double-click resets to 0");
    BOOL was=eq.enabled; NSPoint sw=NSMakePoint(NSMidX(row.frame),NSMidY(row.frame)-p.frame.origin.y);
    NSView*hit=[w.contentView hitTest:NSMakePoint(NSMidX(row.frame),NSMidY(row.frame))]; check(hit==row,@"switch is clickable");
    [hit mouseUp:ev(NSEventTypeLeftMouseUp,sw,1)]; check(eq.enabled!=was&&row.on==eq.enabled&&p.dimmed==!eq.enabled,@"switch flips the EQ and the curve colour in place"); [hit mouseUp:ev(NSEventTypeLeftMouseUp,sw,1)]; check(eq.enabled==was&&row.on==was,@"and back again");
    // live wave
    void(^feed)(int(^)(void),double(^)(double))=^(int(^frames)(void),double(^sig)(double)){for(int f=frames();f--;){uint32_t at=gRingAt;for(int i=0;i<800;i++)gRing[(at+i)%kRing]=sig((at+i)/48000.0);gRingAt=at+800;[p tick];}};
    float*lv=(float*)((char*)(__bridge void*)p+ivar_getOffset(class_getInstanceVariable(CurveView.class,"_levels")));
    for(NSNumber*hz in @[@64,@1000,@8000]){double f0=hz.doubleValue; feed(^{return 90;},^(double s){return 0.05*sin(2*M_PI*f0*s);}); int best=0;for(int i=0;i<kPoints;i++)if(lv[i]>lv[best])best=i; double got=[p frequencyAt:best*p.bounds.size.width/(kPoints-1)]; check(fabs(log2(got/f0))<0.15,[NSString stringWithFormat:@"a %g Hz tone peaks at %.0f Hz (height %.2f)",f0,got,lv[best]]);}
    for(int i=0;i<240;i++)[p tick]; float mx=0;for(int i=0;i<kPoints;i++)mx=MAX(mx,lv[i]); check(mx==0,@"wave sinks to nothing when the sound stops");
    CFTimeInterval t0=CACurrentMediaTime(); NSBitmapImageRep*tr=[p bitmapImageRepForCachingDisplayInRect:p.bounds]; for(int i=0;i<300;i++){gRingAt+=800;[p tick];[p cacheDisplayInRect:p.bounds toBitmapImageRep:tr];} printf("     %.2f ms per frame (16.7 available)\n",(CACurrentMediaTime()-t0)/300*1000);
    // something music-like for the pictures
    __block double lp=0; feed(^{return 120;},^(double s){double beat=fmod(s,0.5),n=(arc4random()/2147483648.0-1); lp=lp*0.9+n*0.1; double v=0.25*sin(2*M_PI*55*s)*exp(-beat*4)+lp*0.25+n*0.012; for(int k=0;k<6;k++)v+=0.03*sin(2*M_PI*(220*pow(1.5,k))*s); return v;});
    [d save]; NSString*pr; check([loadConfig(&pr)[@"bands"][5][@"gain"] doubleValue]==0&&[loadConfig(&pr)[@"bands"] count]==10,@"curve is written to disk");
    // pictures
    for(int off=0;off<2;off++)for(NSString*mode in @[NSAppearanceNameDarkAqua,NSAppearanceNameAqua]){
      p.bands=before; p.dimmed=off; row.on=!off; [p setActive:mode==NSAppearanceNameDarkAqua?8:-1];
      NSApp.appearance=[NSAppearance appearanceNamed:mode]; NSBox*bg=[[NSBox alloc]initWithFrame:panel.bounds]; bg.boxType=NSBoxCustom; bg.borderWidth=0; bg.fillColor=NSColor.windowBackgroundColor;
      NSView*h=w.contentView; [h addSubview:bg positioned:NSWindowBelow relativeTo:panel]; NSBitmapImageRep*r=[h bitmapImageRepForCachingDisplayInRect:h.bounds]; [h cacheDisplayInRect:h.bounds toBitmapImageRep:r];
      [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[png stringByAppendingFormat:@"-%@-%@.png",off?@"off":@"on",mode==NSAppearanceNameDarkAqua?@"dark":@"light"] atomically:YES]; [bg removeFromSuperview];}
    NSImage*mi=menuBarIcon(); NSBitmapImageRep*ir=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:36 pixelsHigh:36 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0]; ir.size=mi.size;
    [NSGraphicsContext saveGraphicsState]; NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithBitmapImageRep:ir]; [mi drawInRect:NSMakeRect(0,0,18,18)]; [NSGraphicsContext restoreGraphicsState]; [[ir representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[png stringByAppendingString:@"-menubar.png"] atomically:YES];
    NSApp.appearance=nil; [d iconClicked]; check(pop.shown,@"clicking the icon opens the panel"); [d iconClicked]; check(!pop.shown,@"clicking it again closes it");
    [d iconClicked]; check(!pop.shown,@"no instant reopen"); [NSThread sleepForTimeInterval:0.3]; [d iconClicked]; check(pop.shown&&[d valueForKey:@"_frames"]&&eq.watching,@"opens again later, live wave running");
    [NSApp sendEvent:[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:pop.contentViewController.view.window.windowNumber context:nil characters:@"q" charactersIgnoringModifiers:@"q" isARepeat:NO keyCode:12]]; check(NO,@"cmd+Q quits");});
  atexit_b(^{puts("ok   cmd+Q quits");}); return app_main();}
