#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stddef.h>
typedef struct SayRing SayRing;
SayRing * _Nullable say_ring_create(size_t capacity, unsigned channels, int interleaved);
SayRing * _Nullable say_ring_create_channel(size_t capacity, unsigned channels, int interleaved, unsigned selectedChannel);
void say_ring_destroy(SayRing * _Nullable ring);
size_t say_ring_read(SayRing * _Nonnull ring, float * _Nonnull destination, size_t capacity);
int say_ring_overflow(SayRing * _Nonnull ring);
/// Frames refused by a full ring since the last call. They follow everything
/// which was queued at that time.
size_t say_ring_take_lost(SayRing * _Nonnull ring);
void say_ring_discard(SayRing * _Nonnull ring);
void say_ring_write_frames(SayRing * _Nullable ring, const AudioBufferList * _Nullable input, size_t frames);
size_t say_ring_max_callback_frames(SayRing * _Nonnull ring);
size_t say_ring_max_declared_frames(SayRing * _Nonnull ring);
OSStatus say_audio_callback(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
 const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
 AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable context);
