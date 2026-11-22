//
//  PTMCWriter.m
//  PlayTools
//

#import "PTMCWriter.h"
#import <AudioToolbox/AudioToolbox.h>
#import <stdatomic.h>
#import <unistd.h>

static const uint64_t kPTMCMaxPendingVideoWrites = 64;
static const uint64_t kPTMCMaxPendingVideoBytes = 64ull * 1024ull * 1024ull;
static const NSUInteger kPTMCMaxPendingAudioBuffers = 256;

static BOOL ptmc_reserve_u64(atomic_uint_fast64_t *counter, uint64_t amount, uint64_t limit) {
    uint64_t cur = atomic_load_explicit(counter, memory_order_relaxed);
    while (cur + amount <= limit) {
        if (atomic_compare_exchange_weak_explicit(counter, &cur, cur + amount,
                                                  memory_order_acq_rel, memory_order_relaxed)) {
            return YES;
        }
    }
    return NO;
}

static void ptmc_atomic_max_writer_u64(atomic_uint_fast64_t *target, uint64_t value) {
    uint64_t prev = atomic_load_explicit(target, memory_order_relaxed);
    while (value > prev && !atomic_compare_exchange_weak_explicit(
               target, &prev, value, memory_order_relaxed, memory_order_relaxed)) {}
}

@interface PTMCWriter () {
    dispatch_queue_t _writerQueue;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_videoInput;
    AVAssetWriterInput *_audioInput;
    NSMutableArray *_pendingAudio;
    double _sampleRate;
    UInt32 _channels;
    CMTime _lastVideoPTS;
    CMTime _lastAudioPTS;
    BOOL _failed;
    BOOL _finished;

    atomic_uint_fast64_t _encodedVideoFrames;
    atomic_uint_fast64_t _droppedVideoFrames;
    atomic_uint_fast64_t _encodedAudioBuffers;
    atomic_uint_fast64_t _droppedAudioBuffers;
    atomic_uint_fast64_t _pendingWrites;
    atomic_uint_fast64_t _pendingWriteBytes;
    atomic_uint_fast64_t _pendingWritesHighWater;
    atomic_bool _overflowed;
}
@property (nonatomic, copy, nullable, readwrite) NSString *failureMessage;
@end

@implementation PTMCWriter

- (instancetype)initWithOutputPath:(NSString *)outputPath
                      audioEnabled:(BOOL)audioEnabled
                       audioFormat:(NSString *)audioFormat
                      audioBitrate:(NSInteger)audioBitrate
                 initialSampleRate:(double)sampleRate
                   initialChannels:(UInt32)channels {
    self = [super init];
    if (!self) return nil;

    _outputPath = [outputPath copy];
    NSString *base = [_outputPath stringByDeletingPathExtension];
    _partialPath = [[base stringByAppendingString:@".partial.mov"] copy];
    _audioEnabled = audioEnabled;
    _audioFormat = [audioFormat.lowercaseString isEqualToString:@"aac"] ? @"aac" : @"pcm";
    _audioBitrate = MAX(64000, audioBitrate);
    _sampleRate = sampleRate > 0 ? sampleRate : 48000.0;
    _channels = channels > 0 ? channels : 2;
    _pendingAudio = [NSMutableArray array];
    _lastVideoPTS = kCMTimeInvalid;
    _lastAudioPTS = kCMTimeInvalid;

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    _writerQueue = dispatch_queue_create("io.playcover.ptmc.writer", attr);

    atomic_init(&_encodedVideoFrames, 0);
    atomic_init(&_droppedVideoFrames, 0);
    atomic_init(&_encodedAudioBuffers, 0);
    atomic_init(&_droppedAudioBuffers, 0);
    atomic_init(&_pendingWrites, 0);
    atomic_init(&_pendingWriteBytes, 0);
    atomic_init(&_pendingWritesHighWater, 0);
    atomic_init(&_overflowed, false);
    return self;
}

- (uint64_t)encodedVideoFrames { return atomic_load_explicit(&_encodedVideoFrames, memory_order_relaxed); }
- (uint64_t)droppedVideoFrames { return atomic_load_explicit(&_droppedVideoFrames, memory_order_relaxed); }
- (uint64_t)encodedAudioBuffers { return atomic_load_explicit(&_encodedAudioBuffers, memory_order_relaxed); }
- (uint64_t)droppedAudioBuffers { return atomic_load_explicit(&_droppedAudioBuffers, memory_order_relaxed); }
- (uint64_t)pendingWrites { return atomic_load_explicit(&_pendingWrites, memory_order_relaxed); }
- (uint64_t)pendingWriteBytes { return atomic_load_explicit(&_pendingWriteBytes, memory_order_relaxed); }
- (uint64_t)pendingWritesHighWater { return atomic_load_explicit(&_pendingWritesHighWater, memory_order_relaxed); }
- (BOOL)overflowed { return atomic_load_explicit(&_overflowed, memory_order_relaxed); }

- (void)recordDroppedVideoFrame {
    atomic_fetch_add_explicit(&_droppedVideoFrames, 1, memory_order_relaxed);
}

- (void)updateAudioFormatSampleRate:(double)sampleRate channels:(UInt32)channels {
    if (sampleRate <= 0 || channels == 0) return;
    dispatch_async(_writerQueue, ^{
        if (!self->_writer) {
            self->_sampleRate = sampleRate;
            self->_channels = channels;
        }
    });
}

- (void)failWithMessage:(NSString *)message {
    if (_failed) return;
    _failed = YES;
    self.failureMessage = message;
    [self.delegate writerDidFailWithMessage:message];
}

- (BOOL)ensureWriterWithVideoSample:(CMSampleBufferRef)videoSample {
    if (_failed || _finished) return NO;
    if (_writer) return _writer.status == AVAssetWriterStatusWriting;

    NSError *error = nil;
    NSURL *partialURL = [NSURL fileURLWithPath:_partialPath];
    NSURL *finalURL = [NSURL fileURLWithPath:_outputPath];
    [[NSFileManager defaultManager] createDirectoryAtURL:[finalURL URLByDeletingLastPathComponent]
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:&error];
    if (error) {
        [self failWithMessage:error.localizedDescription ?: @"Cannot create output directory"];
        return NO;
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:finalURL.path] ||
        [[NSFileManager defaultManager] fileExistsAtPath:partialURL.path]) {
        [self failWithMessage:@"Output or partial file already exists"];
        return NO;
    }

    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:partialURL
                                                      fileType:AVFileTypeQuickTimeMovie
                                                         error:&error];
    if (!writer) {
        [self failWithMessage:error.localizedDescription ?: @"AVAssetWriter initialization failed"];
        return NO;
    }

    CMFormatDescriptionRef videoFmt = CMSampleBufferGetFormatDescription(videoSample);
    AVAssetWriterInput *vInput = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeVideo
                                                                outputSettings:nil
                                                              sourceFormatHint:videoFmt];
    vInput.expectsMediaDataInRealTime = YES;
    if (![writer canAddInput:vInput]) {
        [self failWithMessage:@"AVAssetWriter cannot add compressed video input"];
        return NO;
    }
    [writer addInput:vInput];

    AVAssetWriterInput *aInput = nil;
    if (_audioEnabled) {
        if (_pendingAudio.count > 0) {
            CMSampleBufferRef firstAudio = (__bridge CMSampleBufferRef)_pendingAudio.firstObject;
            CMFormatDescriptionRef aFmt = CMSampleBufferGetFormatDescription(firstAudio);
            const AudioStreamBasicDescription *asbd = aFmt ? CMAudioFormatDescriptionGetStreamBasicDescription(aFmt) : NULL;
            if (asbd && asbd->mSampleRate > 0 && asbd->mChannelsPerFrame > 0) {
                _sampleRate = asbd->mSampleRate;
                _channels = asbd->mChannelsPerFrame;
            }
        }
        AudioChannelLayout acl = {0};
        acl.mChannelLayoutTag = (_channels == 1) ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
        NSData *aclData = (_channels <= 2) ? [NSData dataWithBytes:&acl length:sizeof(acl)] : nil;

        NSMutableDictionary *audioSettings = nil;
        if ([_audioFormat isEqualToString:@"aac"]) {
            audioSettings = [@{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @(_sampleRate),
                AVNumberOfChannelsKey: @(_channels),
                AVEncoderBitRateKey: @(_audioBitrate)
            } mutableCopy];
        } else {
            audioSettings = [@{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @(_sampleRate),
                AVNumberOfChannelsKey: @(_channels),
                AVLinearPCMBitDepthKey: @32,
                AVLinearPCMIsFloatKey: @YES,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO
            } mutableCopy];
        }
        if (aclData) {
            audioSettings[AVChannelLayoutKey] = aclData;
        }
        aInput = [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
        aInput.expectsMediaDataInRealTime = YES;
        if ([writer canAddInput:aInput]) {
            [writer addInput:aInput];
        } else {
            NSLog(@"[PlayTools] [PTMC] AVAssetWriter cannot add audio input (continuing video-only)");
            aInput = nil;
        }
    }

    if (![writer startWriting]) {
        [self failWithMessage:writer.error.localizedDescription ?: @"AVAssetWriter failed to start"];
        return NO;
    }
    [writer startSessionAtSourceTime:kCMTimeZero];

    _writer = writer;
    _videoInput = vInput;
    _audioInput = aInput;
    [self.delegate writerDidStart];

    // Flush buffered audio samples accumulated while waiting for the first encoded video frame.
    for (id obj in _pendingAudio) {
        CMSampleBufferRef sb = (__bridge CMSampleBufferRef)obj;
        [self appendAudioSampleOnWriterQueue:sb];
    }
    [_pendingAudio removeAllObjects];
    return YES;
}

- (void)appendAudioSampleOnWriterQueue:(CMSampleBufferRef)sampleBuffer {
    if (_failed || _finished || !_audioInput || !_writer || _writer.status != AVAssetWriterStatusWriting) return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!CMTIME_IS_VALID(pts) || CMTIME_COMPARE_INLINE(pts, <, kCMTimeZero)) return;
    if (CMTIME_IS_VALID(_lastAudioPTS) && CMTIME_COMPARE_INLINE(pts, <=, _lastAudioPTS)) return;

    int waits = 0;
    while (!_audioInput.readyForMoreMediaData && waits < 50) {
        usleep(1000);
        waits++;
    }
    if (_audioInput.readyForMoreMediaData && [_audioInput appendSampleBuffer:sampleBuffer]) {
        _lastAudioPTS = pts;
        atomic_fetch_add_explicit(&_encodedAudioBuffers, 1, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&_droppedAudioBuffers, 1, memory_order_relaxed);
    }
}

- (BOOL)enqueueVideoSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!sampleBuffer || atomic_load_explicit(&_overflowed, memory_order_acquire)) {
        atomic_fetch_add_explicit(&_droppedVideoFrames, 1, memory_order_relaxed);
        return NO;
    }

    uint64_t sampleBytes = (uint64_t)CMSampleBufferGetTotalSampleSize(sampleBuffer);
    BOOL reserved = ptmc_reserve_u64(&_pendingWrites, 1, kPTMCMaxPendingVideoWrites);
    if (reserved) {
        if (!ptmc_reserve_u64(&_pendingWriteBytes, sampleBytes, kPTMCMaxPendingVideoBytes)) {
            atomic_fetch_sub_explicit(&_pendingWrites, 1, memory_order_acq_rel);
            reserved = NO;
        }
    }
    if (!reserved) {
        if (!atomic_exchange_explicit(&_overflowed, true, memory_order_acq_rel)) {
            dispatch_async(_writerQueue, ^{
                [self failWithMessage:@"Compressed writer backlog exceeded 64 frames or 64 MiB; recording stopped"];
            });
        }
        atomic_fetch_add_explicit(&_droppedVideoFrames, 1, memory_order_relaxed);
        return NO;
    }

    ptmc_atomic_max_writer_u64(&_pendingWritesHighWater,
                                atomic_load_explicit(&_pendingWrites, memory_order_relaxed));
    CFRetain(sampleBuffer);
    dispatch_async(_writerQueue, ^{
        if ([self ensureWriterWithVideoSample:sampleBuffer]) {
            CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
            if (CMTIME_IS_VALID(self->_lastVideoPTS) && CMTIME_COMPARE_INLINE(pts, <=, self->_lastVideoPTS)) {
                atomic_fetch_add_explicit(&self->_droppedVideoFrames, 1, memory_order_relaxed);
            } else {
                int waits = 0;
                while (!self->_videoInput.readyForMoreMediaData && waits < 250) {
                    usleep(1000);
                    waits++;
                }
                if (self->_videoInput.readyForMoreMediaData && [self->_videoInput appendSampleBuffer:sampleBuffer]) {
                    self->_lastVideoPTS = pts;
                    atomic_fetch_add_explicit(&self->_encodedVideoFrames, 1, memory_order_relaxed);
                } else {
                    atomic_fetch_add_explicit(&self->_droppedVideoFrames, 1, memory_order_relaxed);
                    [self failWithMessage:self->_writer.error.localizedDescription ?: @"Video writer stalled or failed"];
                }
            }
        } else {
            atomic_fetch_add_explicit(&self->_droppedVideoFrames, 1, memory_order_relaxed);
        }
        CFRelease(sampleBuffer);
        atomic_fetch_sub_explicit(&self->_pendingWriteBytes, sampleBytes, memory_order_acq_rel);
        atomic_fetch_sub_explicit(&self->_pendingWrites, 1, memory_order_acq_rel);
    });
    return YES;
}

- (void)enqueueAudioSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!_audioEnabled || !sampleBuffer || atomic_load_explicit(&_overflowed, memory_order_acquire)) return;
    CFRetain(sampleBuffer);
    dispatch_async(_writerQueue, ^{
        if (self->_failed || self->_finished) {
            CFRelease(sampleBuffer);
            return;
        }
        if (!self->_writer) {
            if (self->_pendingAudio.count < kPTMCMaxPendingAudioBuffers) {
                [self->_pendingAudio addObject:(__bridge id)sampleBuffer];
            } else {
                atomic_fetch_add_explicit(&self->_droppedAudioBuffers, 1, memory_order_relaxed);
            }
            CFRelease(sampleBuffer);
            return;
        }
        [self appendAudioSampleOnWriterQueue:sampleBuffer];
        CFRelease(sampleBuffer);
    });
}

- (void)finishWithCompletion:(void (^)(BOOL, NSString * _Nullable, NSString * _Nullable))completion {
    dispatch_async(_writerQueue, ^{
        if (self->_finished) {
            if (completion) completion(!self->_failed, self.outputPath, self.failureMessage);
            return;
        }
        self->_finished = YES;
        [self->_pendingAudio removeAllObjects];

        AVAssetWriter *writer = self->_writer;
        if (!writer) {
            if (completion) {
                completion(NO, nil, self.failureMessage ?: @"No video frames were captured");
            }
            return;
        }

        [self->_videoInput markAsFinished];
        [self->_audioInput markAsFinished];

        if (writer.status != AVAssetWriterStatusWriting) {
            NSError *err = writer.error;
            [[NSFileManager defaultManager] removeItemAtPath:self.partialPath error:nil];
            if (completion) {
                completion(NO, nil, self.failureMessage ?: err.localizedDescription ?: @"Writer did not complete");
            }
            return;
        }

        [writer finishWritingWithCompletionHandler:^{
            BOOL ok = writer.status == AVAssetWriterStatusCompleted && !self->_failed &&
                      atomic_load_explicit(&self->_encodedVideoFrames, memory_order_relaxed) > 0;
            if (!ok) {
                NSString *msg = self.failureMessage ?: writer.error.localizedDescription ?: @"Recording finalization failed";
                if (atomic_load_explicit(&self->_encodedVideoFrames, memory_order_relaxed) == 0) {
                    [[NSFileManager defaultManager] removeItemAtPath:self.partialPath error:nil];
                }
                if (completion) completion(NO, nil, msg);
                return;
            }

            NSError *moveError = nil;
            NSFileManager *fm = [NSFileManager defaultManager];
            if ([fm fileExistsAtPath:self.outputPath]) {
                if (completion) completion(NO, self.partialPath, @"Target output file already exists");
                return;
            }
            if ([fm moveItemAtPath:self.partialPath toPath:self.outputPath error:&moveError]) {
                if (completion) completion(YES, self.outputPath, nil);
            } else {
                if (completion) completion(NO, self.partialPath, moveError.localizedDescription ?: @"Failed to finalize output file");
            }
        }];
    });
}

@end
