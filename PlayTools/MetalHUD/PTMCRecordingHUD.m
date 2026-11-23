//
//  PTMCRecordingHUD.m
//  PlayTools
//

#import "PTMCRecordingHUD.h"
#import "../MetalCapture/PTMCConfig.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <notify.h>

static NSString *ptmc_normalize_overlay_mode(NSString * _Nullable mode) {
    NSString *lower = mode.lowercaseString ?: @"compact";
    if ([lower isEqualToString:@"off"] || [lower isEqualToString:@"detailed"]) {
        return lower;
    }
    return @"compact";
}

#if TARGET_OS_IPHONE
@interface PTMCRecordingHUD () {
    UIVisualEffectView *_cardView;
    UIView *_dotView;
    UILabel *_titleLabel;
    UILabel *_timerLabel;
    UILabel *_metaLabel;
    UIView *_dividerView;
    UIStackView *_telemetryStack;
    UILabel *_resValueLabel;
    UILabel *_framesValueLabel;
    UILabel *_audioValueLabel;
    UILabel *_dropsValueLabel;
    UILabel *_latencyValueLabel;
    UILabel *_poolValueLabel;
    NSLayoutConstraint *_cardTopConstraint;
    NSLayoutConstraint *_cardLeadingConstraint;
    dispatch_block_t _hideBannerBlock;
    BOOL _dotAnimating;
    BOOL _visible;
    NSString *_lastPhase;
}
@property (nonatomic, copy, readwrite) NSString *overlayMode;
@end
#else
@interface PTMCRecordingHUD ()
@property (nonatomic, copy, readwrite) NSString *overlayMode;
@end
#endif

@implementation PTMCRecordingHUD

+ (instancetype)sharedHUD {
    static PTMCRecordingHUD *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[PTMCRecordingHUD alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
        _overlayMode = ptmc_normalize_overlay_mode(cfg.recordingOverlayMode);
    }
    return self;
}

- (void)reloadFromConfig {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    [self setOverlayMode:cfg.recordingOverlayMode persist:NO];
}

- (void)setOverlayMode:(NSString *)mode persist:(BOOL)persist {
    NSString *norm = ptmc_normalize_overlay_mode(mode);
    self.overlayMode = norm;
    if (persist) {
        [PTMCConfig updateRuntimeConfigKey:@"recordingOverlayMode" value:norm];
        NSString *noteName = [NSString stringWithFormat:@"io.playcover.ptmc.hudChanged.%@", PTMCBundleIdentifier()];
        notify_post(noteName.UTF8String);
    }
#if TARGET_OS_IPHONE
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([norm isEqualToString:@"off"]) {
            [self hideCardAnimated:YES];
        } else {
            [self applyLayoutForCurrentMode];
        }
    });
#endif
}

- (void)updateWithStatusPayload:(NSDictionary *)payload {
#if TARGET_OS_IPHONE
    NSDictionary *snapshot = [payload copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self renderPayloadOnMain:snapshot];
    });
#else
    (void)payload;
#endif
}

#if TARGET_OS_IPHONE
- (nullable UIWindow *)activeHostWindow {
    for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in scene.windows) {
            if (win.isKeyWindow && !win.hidden) return win;
        }
        for (UIWindow *win in scene.windows) {
            if (!win.hidden) return win;
        }
    }
    return nil;
}

- (UILabel *)makeMetricTitleLabel:(NSString *)title {
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    return lbl;
}

- (UILabel *)makeMetricValueLabel {
    UILabel *lbl = [[UILabel alloc] init];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    lbl.text = @"--";
    return lbl;
}

- (UIView *)makeMetricCell:(NSString *)title valueLabel:(UILabel *)valLbl {
    UILabel *titleLbl = [self makeMetricTitleLabel:title];
    UIStackView *v = [[UIStackView alloc] initWithArrangedSubviews:@[titleLbl, valLbl]];
    v.axis = UILayoutConstraintAxisVertical;
    v.spacing = 1.0;
    v.alignment = UIStackViewAlignmentLeading;
    return v;
}

- (void)ensureCardCreated {
    if (_cardView) return;

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *card = [[UIVisualEffectView alloc] initWithEffect:blur];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.userInteractionEnabled = NO;
    card.layer.cornerRadius = 13.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    card.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.56];

    UIView *dot = [[UIView alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 4.0;
    dot.backgroundColor = [UIColor systemRedColor];
    [NSLayoutConstraint activateConstraints:@[
        [dot.widthAnchor constraintEqualToConstant:8.0],
        [dot.heightAnchor constraintEqualToConstant:8.0]
    ]];

    UILabel *title = [[UILabel alloc] init];
    title.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    title.text = @"REC";

    UILabel *timer = [[UILabel alloc] init];
    timer.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightBold];
    timer.textColor = [UIColor whiteColor];
    timer.text = @"00:00.0";

    UILabel *meta = [[UILabel alloc] init];
    meta.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
    meta.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    meta.text = @"";

    UIStackView *headerRow = [[UIStackView alloc] initWithArrangedSubviews:@[dot, title, timer, meta]];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.alignment = UIStackViewAlignmentCenter;
    headerRow.spacing = 6.0;
    [headerRow setCustomSpacing:8.0 afterView:timer];

    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    [divider.heightAnchor constraintEqualToConstant:0.5].active = YES;

    _resValueLabel = [self makeMetricValueLabel];
    _framesValueLabel = [self makeMetricValueLabel];
    _audioValueLabel = [self makeMetricValueLabel];
    UIView *cellRes = [self makeMetricCell:@"OUTPUT" valueLabel:_resValueLabel];
    UIView *cellFrames = [self makeMetricCell:@"FRAMES" valueLabel:_framesValueLabel];
    UIView *cellAudio = [self makeMetricCell:@"AUDIO" valueLabel:_audioValueLabel];
    UIStackView *row1 = [[UIStackView alloc] initWithArrangedSubviews:@[cellRes, cellFrames, cellAudio]];
    row1.axis = UILayoutConstraintAxisHorizontal;
    row1.distribution = UIStackViewDistributionFillEqually;
    row1.spacing = 12.0;

    _dropsValueLabel = [self makeMetricValueLabel];
    _latencyValueLabel = [self makeMetricValueLabel];
    _poolValueLabel = [self makeMetricValueLabel];
    UIView *cellDrops = [self makeMetricCell:@"DROPS (G/R/E)" valueLabel:_dropsValueLabel];
    UIView *cellLat = [self makeMetricCell:@"HOOK / PRESENT" valueLabel:_latencyValueLabel];
    UIView *cellPool = [self makeMetricCell:@"POOL / QUEUE" valueLabel:_poolValueLabel];
    UIStackView *row2 = [[UIStackView alloc] initWithArrangedSubviews:@[cellDrops, cellLat, cellPool]];
    row2.axis = UILayoutConstraintAxisHorizontal;
    row2.distribution = UIStackViewDistributionFillEqually;
    row2.spacing = 12.0;

    UIStackView *telemetry = [[UIStackView alloc] initWithArrangedSubviews:@[row1, row2]];
    telemetry.axis = UILayoutConstraintAxisVertical;
    telemetry.spacing = 6.0;

    UIStackView *rootStack = [[UIStackView alloc] initWithArrangedSubviews:@[headerRow, divider, telemetry]];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 7.0;

    [card.contentView addSubview:rootStack];
    [NSLayoutConstraint activateConstraints:@[
        [rootStack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:8.0],
        [rootStack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-8.0],
        [rootStack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:11.0],
        [rootStack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-11.0]
    ]];

    _cardView = card;
    _dotView = dot;
    _titleLabel = title;
    _timerLabel = timer;
    _metaLabel = meta;
    _dividerView = divider;
    _telemetryStack = telemetry;
}

- (void)applyLayoutForCurrentMode {
    if (!_cardView) return;
    BOOL detailed = [self.overlayMode isEqualToString:@"detailed"] && ![_lastPhase isEqualToString:@"stopped"];
    _dividerView.hidden = !detailed;
    _telemetryStack.hidden = !detailed;
    _cardView.layer.cornerRadius = detailed ? 14.0 : 12.0;
}

- (void)attachToWindowIfNeeded {
    [self ensureCardCreated];
    UIWindow *win = [self activeHostWindow];
    if (!win || !_cardView) return;

    CGFloat topInset = win.safeAreaInsets.top;
    CGFloat topOffset = MAX(14.0, topInset + 10.0);

    if (_cardView.superview != win) {
        [_cardView removeFromSuperview];
        [win addSubview:_cardView];
        _cardTopConstraint = [_cardView.topAnchor constraintEqualToAnchor:win.topAnchor constant:topOffset];
        _cardLeadingConstraint = [_cardView.leadingAnchor constraintEqualToAnchor:win.leadingAnchor constant:16.0];
        [NSLayoutConstraint activateConstraints:@[_cardTopConstraint, _cardLeadingConstraint]];
        _cardView.alpha = 0.0;
        [UIView animateWithDuration:0.18 animations:^{
            self->_cardView.alpha = 1.0;
        }];
    } else {
        _cardTopConstraint.constant = topOffset;
        [win bringSubviewToFront:_cardView];
    }
    _visible = YES;
}

- (void)setDotPulsing:(BOOL)pulsing {
    if (!_dotView) return;
    if (pulsing && !_dotAnimating) {
        _dotAnimating = YES;
        [UIView animateWithDuration:0.75
                              delay:0.0
                            options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self->_dotView.alpha = 0.30;
        } completion:nil];
    } else if (!pulsing && _dotAnimating) {
        _dotAnimating = NO;
        [_dotView.layer removeAllAnimations];
        _dotView.alpha = 1.0;
    }
}

- (void)hideCardAnimated:(BOOL)animated {
    if (_hideBannerBlock) {
        dispatch_block_cancel(_hideBannerBlock);
        _hideBannerBlock = nil;
    }
    [self setDotPulsing:NO];
    _visible = NO;
    if (!_cardView || !_cardView.superview) return;
    UIView *viewToDetach = _cardView;
    if (!animated) {
        [viewToDetach removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.22 animations:^{
        viewToDetach.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && !self->_visible) {
            [viewToDetach removeFromSuperview];
        }
    }];
}

- (void)renderPayloadOnMain:(NSDictionary *)payload {
    NSString *phase = [payload[@"phase"] isKindOfClass:[NSString class]] ? payload[@"phase"] : @"idle";
    NSString *prevPhase = _lastPhase ?: @"idle";
    _lastPhase = phase;

    if ([self.overlayMode isEqualToString:@"off"]) {
        if (_visible) [self hideCardAnimated:NO];
        return;
    }

    if ([phase isEqualToString:@"idle"]) {
        return;
    }

    if (_hideBannerBlock) {
        dispatch_block_cancel(_hideBannerBlock);
        _hideBannerBlock = nil;
    }

    if ([phase isEqualToString:@"stopped"] || [phase isEqualToString:@"error"]) {
        if (![prevPhase isEqualToString:@"recording"] && ![prevPhase isEqualToString:@"stopping"] &&
            ![prevPhase isEqualToString:@"arming"]) {
            return;
        }
        [self attachToWindowIfNeeded];
        [self setDotPulsing:NO];
        BOOL isErr = [phase isEqualToString:@"error"];
        _dotView.backgroundColor = isErr ? [UIColor systemOrangeColor] : [UIColor systemGreenColor];
        _titleLabel.text = isErr ? @"ERROR" : @"SAVED";
        NSString *outPath = [payload[@"outputPath"] isKindOfClass:[NSString class]] ? payload[@"outputPath"] : @"";
        NSString *fileName = outPath.lastPathComponent ?: @"";
        NSString *msg = [payload[@"message"] isKindOfClass:[NSString class]] ? payload[@"message"] : @"";
        _timerLabel.text = @"";
        _metaLabel.text = isErr ? msg : (fileName.length > 0 ? fileName : msg);
        [self applyLayoutForCurrentMode];

        __weak PTMCRecordingHUD *weakSelf = self;
        dispatch_block_t block = dispatch_block_create(0, ^{
            [weakSelf hideCardAnimated:YES];
        });
        _hideBannerBlock = block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), block);
        return;
    }

    [self attachToWindowIfNeeded];

    NSUInteger outW = [payload[@"outputWidth"] unsignedIntegerValue];
    NSUInteger outH = [payload[@"outputHeight"] unsignedIntegerValue];
    NSInteger fps = [payload[@"fps"] integerValue];
    NSString *rawCodec = [payload[@"codec"] isKindOfClass:[NSString class]] ? payload[@"codec"] : @"hevc";
    NSString *codec = rawCodec.uppercaseString;
    NSString *rawAudioFmt = [payload[@"audioFormat"] isKindOfClass:[NSString class]] ? payload[@"audioFormat"] : @"off";
    NSString *audioFmt = rawAudioFmt.uppercaseString;
    uint64_t encodedVideo = [payload[@"encodedVideoFrames"] unsignedLongLongValue];
    uint64_t capturedFrames = [payload[@"capturedFrames"] unsignedLongLongValue];
    uint64_t nonZeroAudio = [payload[@"audioNonZeroBuffers"] unsignedLongLongValue];
    uint64_t encodedAudio = [payload[@"encodedAudioBuffers"] unsignedLongLongValue];
    uint64_t dGPU = [payload[@"droppedGPU"] unsignedLongLongValue];
    uint64_t dRes = [payload[@"droppedResidency"] unsignedLongLongValue];
    uint64_t dEnc = [payload[@"droppedEncoder"] unsignedLongLongValue];
    uint64_t totalDrops = dGPU + dRes + dEnc;
    uint64_t hookUs = [payload[@"maxCaptureHookUs"] unsignedLongLongValue];
    uint64_t presentUs = [payload[@"maxPresentCallUs"] unsignedLongLongValue];
    uint64_t pending = [payload[@"pendingWrites"] unsignedLongLongValue];
    NSUInteger bufCount = [payload[@"allocatedBufferCount"] unsignedIntegerValue];
    double elapsed = [payload[@"elapsedSeconds"] doubleValue];

    int mins = (int)(elapsed / 60.0);
    double remSec = elapsed - (mins * 60.0);
    _timerLabel.text = [NSString stringWithFormat:@"%02d:%04.1f", mins, MAX(0.0, remSec)];

    if ([phase isEqualToString:@"arming"]) {
        _dotView.backgroundColor = [UIColor systemYellowColor];
        _titleLabel.text = @"ARMING";
        [self setDotPulsing:YES];
        _metaLabel.text = @"Waiting for Metal drawable";
    } else if ([phase isEqualToString:@"stopping"]) {
        _dotView.backgroundColor = [UIColor systemOrangeColor];
        _titleLabel.text = @"SAVING";
        [self setDotPulsing:NO];
        _metaLabel.text = @"Finalizing MOV";
    } else {
        _dotView.backgroundColor = [UIColor systemRedColor];
        _titleLabel.text = @"REC";
        [self setDotPulsing:YES];
        NSString *audioTag = [audioFmt isEqualToString:@"OFF"]
            ? @"No Audio"
            : [NSString stringWithFormat:@"%@ %@", (nonZeroAudio > 0 ? @"♪" : @"·"), audioFmt];
        NSString *dropTag = totalDrops > 0
            ? [NSString stringWithFormat:@"%llu drop", totalDrops]
            : @"0 drop";
        _metaLabel.text = [NSString stringWithFormat:@"%lux%lu · %@ · %@ · %@",
                           (unsigned long)outW, (unsigned long)outH, codec, audioTag, dropTag];
    }

    _resValueLabel.text = [NSString stringWithFormat:@"%lux%lu @%ld",
                           (unsigned long)outW, (unsigned long)outH, (long)fps];
    _framesValueLabel.text = [NSString stringWithFormat:@"%llu / %llu", encodedVideo, capturedFrames];
    _audioValueLabel.text = [audioFmt isEqualToString:@"OFF"]
        ? @"Off"
        : [NSString stringWithFormat:@"%@ %llu (%llu nz)", audioFmt, encodedAudio, nonZeroAudio];
    _dropsValueLabel.text = [NSString stringWithFormat:@"%llu / %llu / %llu", dGPU, dRes, dEnc];
    _dropsValueLabel.textColor = totalDrops > 0 ? [UIColor systemRedColor] : [UIColor systemGreenColor];
    _latencyValueLabel.text = [NSString stringWithFormat:@"%llu / %llu us", hookUs, presentUs];
    _poolValueLabel.text = [NSString stringWithFormat:@"%lu buf · q%llu", (unsigned long)bufCount, pending];

    [self applyLayoutForCurrentMode];
}
#endif

@end
