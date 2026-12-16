// Measures the EQ curve of a running process (e.g. eqMac) and compares it with config.json.
// Plays a quiet multitone to the default output, taps the target's output (muted), prints dB per tone.
// usage: measure <pid> <config.json> <report.txt> [output device UID]     pid 0 = only list who is playing
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
enum { N = 48000, SECS = 6 };
static float cap[N * SECS * 2]; static volatile UInt32 capN;
static const int tones[] = {32,45,64,90,125,180,250,355,500,710,1000,1400,2000,2800,4000,5600,8000,11300,16000};
enum { T = sizeof tones / sizeof *tones };
static FILE *rep;
static AudioObjectPropertyAddress A(UInt32 s){return (AudioObjectPropertyAddress){s,kAudioObjectPropertyScopeGlobal,0};}
static float stim(UInt64 i){double v=0;for(int t=0;t<T;t++)v+=sin(2*M_PI*tones[t]*(double)(i%N)/N+t*t*0.7);return 0.004*v;}
static double mag(const float*x,int f){ // energy in +-8 Hz, so slight playback-rate drift does not matter
  double e=0;for(int k=f-8;k<=f+8;k++){double r=0,m=0;for(int i=0;i<N;i++){double w=0.5-0.5*cos(2*M_PI*i/N),p=2*M_PI*k*(double)i/N;r+=w*x[i]*cos(p);m+=w*x[i]*sin(p);}e+=r*r+m*m;}
  return 10*log10(e/1.5*16/N/N+1e-24);}
static OSStatus rec(AudioObjectID d,const AudioTimeStamp*n,const AudioBufferList*in,const AudioTimeStamp*it,AudioBufferList*o,const AudioTimeStamp*ot,void*c){
  if(!in->mNumberBuffers)return 0; const AudioBuffer*b=&in->mBuffers[in->mNumberBuffers-1]; UInt32 ch=b->mNumberChannels; if(!ch||!b->mData)return 0;
  UInt32 f=b->mDataByteSize/4/ch; const float*s=b->mData; for(UInt32 i=0;i<f&&capN<N*SECS;i++)cap[capN++]=s[i*ch]; return 0;}
static void offline(NSDictionary*cfg,float bw,double*res){
  AVAudioFormat*f=[[AVAudioFormat alloc]initStandardFormatWithSampleRate:N channels:2]; AVAudioEngine*e=[AVAudioEngine new];
  [e enableManualRenderingMode:0 format:f maximumFrameCount:4096 error:nil];
  NSArray*b=cfg[@"bands"]; AVAudioUnitEQ*q=[[AVAudioUnitEQ alloc]initWithNumberOfBands:b.count]; q.globalGain=[cfg[@"globalGain"] floatValue];
  for(NSUInteger i=0;i<b.count;i++){q.bands[i].filterType=0;q.bands[i].bandwidth=bw;q.bands[i].frequency=[b[i][@"frequency"] floatValue];q.bands[i].gain=[b[i][@"gain"] floatValue];q.bands[i].bypass=NO;}
  __block UInt64 pos=0; AVAudioSourceNode*s=[[AVAudioSourceNode alloc]initWithFormat:f renderBlock:^OSStatus(BOOL*z,const AudioTimeStamp*t,AVAudioFrameCount n,AudioBufferList*o){for(UInt32 i=0;i<n;i++){float v=stim(pos++);for(UInt32 c=0;c<o->mNumberBuffers;c++)((float*)o->mBuffers[c].mData)[i]=v;}return 0;}];
  [e attachNode:s];[e attachNode:q];[e connect:s to:q format:f];[e connect:q to:e.outputNode format:f];[e startAndReturnError:nil];
  AVAudioPCMBuffer*o=[[AVAudioPCMBuffer alloc]initWithPCMFormat:f frameCapacity:4096]; float*x=calloc(N*3+4096,4);UInt32 n=0;
  while(n<N*3){[e renderOffline:4096 toBuffer:o error:nil];memcpy(x+n,o.floatChannelData[0],o.frameLength*4);n+=o.frameLength;}
  for(int t=0;t<T;t++)res[t]=mag(x+N*2,tones[t]);free(x);}
int main(int c,char**v){@autoreleasepool{
  rep=fopen(v[3],"w"); pid_t target=atoi(v[1]); AudioObjectID tobj=0; UInt32 sz=0; AudioObjectPropertyAddress a=A('prs#');
  AudioObjectGetPropertyDataSize(1,&a,0,0,&sz); AudioObjectID ids[512]; AudioObjectGetPropertyData(1,&a,0,0,&sz,ids);
  for(UInt32 i=0;i<sz/4;i++){pid_t p=0;UInt32 r=0,s=4;a=A('ppid');AudioObjectGetPropertyData(ids[i],&a,0,0,&s,&p);s=4;a=A('piro');AudioObjectGetPropertyData(ids[i],&a,0,0,&s,&r);
    CFStringRef n=0;s=8;a=A('pbid');AudioObjectGetPropertyData(ids[i],&a,0,0,&s,&n); if(r)fprintf(rep,"playing: %d %s\n",p,[(__bridge NSString*)n UTF8String]); if(p==target&&p)tobj=ids[i];}
  if(!target||!tobj){fprintf(rep,"no target\n");fclose(rep);return 0;}
  NSDictionary*cfg=[NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(v[2])] options:0 error:nil];
  CATapDescription*d=[[CATapDescription alloc]initStereoMixdownOfProcesses:@[@(tobj)]];d.privateTap=YES;d.muteBehavior=CATapMuted;AudioObjectID tap=0,agg=0;
  OSStatus s=AudioHardwareCreateProcessTap(d,&tap);fprintf(rep,"tap %d\n",(int)s);
  AudioStreamBasicDescription as={0};sz=sizeof as;a=A('tfmt');AudioObjectGetPropertyData(tap,&a,0,0,&sz,&as);fprintf(rep,"tap rate %.0f\n",as.mSampleRate);
  NSDictionary*g=@{@"name":@"measure",@"uid":NSUUID.UUID.UUIDString,@"private":@YES,@"taps":@[@{@"uid":d.UUID.UUIDString}]};
  s=AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)g,&agg);fprintf(rep,"agg %d\n",(int)s);
  AVAudioEngine*e=[AVAudioEngine new];AVAudioFormat*f=[[AVAudioFormat alloc]initStandardFormatWithSampleRate:N channels:2];__block UInt64 pos=0;
  AVAudioSourceNode*src=[[AVAudioSourceNode alloc]initWithFormat:f renderBlock:^OSStatus(BOOL*z,const AudioTimeStamp*t,AVAudioFrameCount n,AudioBufferList*o){for(UInt32 i=0;i<n;i++){float q=stim(pos++);for(UInt32 k=0;k<o->mNumberBuffers;k++)((float*)o->mBuffers[k].mData)[i]=q;}return 0;}];
  if(c>4){AudioObjectID dv=0;a=A('dev#');sz=0;AudioObjectGetPropertyDataSize(1,&a,0,0,&sz);AudioObjectGetPropertyData(1,&a,0,0,&sz,ids);
    for(UInt32 i=0;i<sz/4;i++){CFStringRef u=0;UInt32 z=8;a=A('uid ');AudioObjectGetPropertyData(ids[i],&a,0,0,&z,&u);if([(__bridge NSString*)u isEqual:@(v[4])])dv=ids[i];}
    fprintf(rep,"play to device %u: %d\n",dv,(int)AudioUnitSetProperty(e.outputNode.audioUnit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,&dv,4));}
  [e attachNode:src];[e connect:src to:e.mainMixerNode format:f];
  AudioDeviceIOProcID p;s=AudioDeviceCreateIOProcID(agg,rec,0,&p);s=AudioDeviceStart(agg,p);fprintf(rep,"start %d\n",(int)s);
  NSError*er;if(![e startAndReturnError:&er])fprintf(rep,"%s\n",er.description.UTF8String);
  double pk=0;
  for(int tries=0;tries<30;tries++){[NSThread sleepForTimeInterval:1];pk=0;for(UInt32 i=0;i<capN;i++)pk=fmax(pk,fabs(cap[i]));if(pk>1e-5)break;capN=0;} // waits for the permission prompt
  if(pk>1e-5){capN=0;for(int i=0;i<12&&capN<N*SECS;i++)[NSThread sleepForTimeInterval:1];}
  AudioDeviceStop(agg,p);[e stop];AudioHardwareDestroyAggregateDevice(agg);AudioHardwareDestroyProcessTap(tap);
  double w1[T],w5[T],m[T];offline(cfg,1.0,w1);offline(cfg,0.5,w5);
  for(int t=0;t<T;t++)m[t]=mag(cap+N*4,tones[t]);
  double off=0;for(int t=0;t<T;t++)off+=(m[t]-w1[t])/T; double in=20*log10(0.004);
  fprintf(rep,"captured %u peak %.4f, flat level offset %.2f dB\n   Hz  measured  bw1.0   err   bw0.5   err\n",capN,pk,off);
  double off5=0;for(int t=0;t<T;t++)off5+=(m[t]-w5[t])/T;
  for(int t=0;t<T;t++)fprintf(rep,"%5d  %7.2f %7.2f %6.2f %7.2f %6.2f\n",tones[t],m[t]-off-in,w1[t]-in,m[t]-off-w1[t],w5[t]-in,m[t]-off5-w5[t]);
  fclose(rep);}}
