// bh-pipe rec|play <device UID>: raw 48 kHz s16le stereo between stdin/stdout and a
// CoreAudio device picked by UID (works for hidden devices, which name lookups skip).
#include <AudioToolbox/AudioToolbox.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define FRAMES 480 // 10 ms
#define BYTES (FRAMES * 4)

static void rec_cb(void *u, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t,
                   UInt32 n, const AudioStreamPacketDescription *d) {
  const char *p = b->mAudioData;
  for (UInt32 left = b->mAudioDataByteSize; left;) {
    ssize_t w = write(1, p, left);
    if (w <= 0) exit(0); // reader gone
    p += w, left -= (UInt32)w;
  }
  AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

static void play_cb(void *u, AudioQueueRef q, AudioQueueBufferRef b) {
  UInt32 got = 0;
  while (got < BYTES) {
    ssize_t r = read(0, (char *)b->mAudioData + got, BYTES - got);
    if (r <= 0) exit(0); // writer gone
    got += (UInt32)r;
  }
  b->mAudioDataByteSize = BYTES;
  AudioQueueEnqueueBuffer(q, b, 0, NULL);
}

int main(int argc, char **argv) {
  if (argc != 3 || (strcmp(argv[1], "rec") && strcmp(argv[1], "play"))) {
    fprintf(stderr, "usage: bh-pipe rec|play <device UID>\n");
    return 2;
  }
  int rec = !strcmp(argv[1], "rec");
  AudioStreamBasicDescription f = {
      .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
      .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
      .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
      .mChannelsPerFrame = 2, .mBitsPerChannel = 16};
  AudioQueueRef q;
  OSStatus e = rec ? AudioQueueNewInput(&f, rec_cb, NULL, NULL, NULL, 0, &q)
                   : AudioQueueNewOutput(&f, play_cb, NULL, NULL, NULL, 0, &q);
  CFStringRef uid = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
  if (!e) e = AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, sizeof uid);
  for (int i = 0; !e && i < 4; i++) {
    AudioQueueBufferRef b;
    e = AudioQueueAllocateBuffer(q, BYTES, &b);
    if (e) break;
    if (rec) e = AudioQueueEnqueueBuffer(q, b, 0, NULL);
    else play_cb(NULL, q, b);
  }
  if (!e) e = AudioQueueStart(q, NULL);
  if (e) {
    fprintf(stderr, "bh-pipe: CoreAudio error %d on %s\n", (int)e, argv[2]);
    return 1;
  }
  CFRunLoopRun();
}
