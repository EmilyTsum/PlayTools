//
//  PTMCRecordingHUD.m
//  PlayTools
//

#import "PTMCRecordingHUD.h"
#import "PTMCHUDTheme.h"
#import "../MetalCapture/PTMCConfig.h"
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import <notify.h>
#import <stdatomic.h>

static NSString *ptmc_normalize_overlay_mode(NSString * _Nullable mode) {
    NSString *lower = mode.lowercaseString ?: @"compact";
    if ([lower isEqualToString:@"off"] || [lower isEqualToString:@"detailed"]) {
        return lower;
    }
    return @"compact";
}

#if TARGET_OS_IPHONE
@interface PTMCRecordingHUD () {
    UIView *_cardView;
    UIStackView *_rootStack;

    // Inline transient notice strip (replaces detached bottom Toast alerts)
    UIView *_noticeRow;
    UIView *_noticeDot;
    UILabel *_noticeTitleLabel;
    UILabel *_noticeDetailLabel;
    UIView *_noticeDivider;

    // Main header & compact summary
    UIView *_headerRow;
    UIView *_dotView;
    UILabel *_titleLabel;
    UILabel *_timerLabel;
    UILabel *_headerRightLabel;
    UILabel *_compactSummaryLabel;

    // Detailed section mirroring Metal Performance HUD two-column layout
    UIStackView *_detailContainer;
    UIView *_div1;
    UIView *_div2;
    UIView *_div3;

    UILabel *_capturePathLabel;
    UILabel *_capturePathValue;
    UILabel *_metalHUDLabel;
    UILabel *_metalHUDValue;
    UILabel *_outputLabel;
    UILabel *_outputValue;
    UILabel *_framesLabel;
    UILabel *_framesValue;
    UILabel *_dropsLabel;
    UILabel *_dropsValue;

    UILabel *_audioPathLabel;
    UILabel *_audioPathValue;
    UILabel *_audioBufLabel;
    UILabel *_audioBufValue;
    UILabel *_latencyLabel;
    UILabel *_latencyValue;
    UILabel *_poolLabel;
    UILabel *_poolValue;

    UILabel *_displayModeLabel;
    UILabel *_displayModeValue;
    UILabel *_layerFlagsLabel;
    UILabel *_layerFlagsValue;
    UILabel *_directStateLabel;
    UILabel *_directStateValue;

    NSLayoutConstraint *_cardTopConstraint;
    NSLayoutConstraint *_cardLeadingConstraint;
    NSLayoutConstraint *_cardWidthConstraint;

    dispatch_block_t _hideCardBlock;
    dispatch_block_t _hideNoticeBlock;
    BOOL _dotAnimating;
    BOOL _visible;
    BOOL _isSessionActive;
    BOOL _noticeActive;
    BOOL _snapshotActive;
    double _appliedScale;
    NSString *_lastPhase;
    atomic_bool _attachedAtomic;
}
@property (nonatomic, copy, readwrite) NSString *overlayMode;
@end
#else
@interface PTMCRecordingHUD () {
    atomic_bool _attachedAtomic;
}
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
        atomic_init(&_attachedAtomic, false);
#if TARGET_OS_IPHONE
        _appliedScale = [PTMCHUDTheme effectiveScaleForConfig:cfg];
#endif
    }
    return self;
}

- (BOOL)isAttachedToWindow {
    return atomic_load_explicit(&_attachedAtomic, memory_order_acquire);
}

- (void)reloadFromConfig {
    PTMCConfig *cfg = [PTMCConfig loadCurrentConfig];
    double scale = [PTMCHUDTheme effectiveScaleForConfig:cfg];
    [self setOverlayMode:cfg.recordingOverlayMode persist:NO];
#if TARGET_OS_IPHONE
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_appliedScale = scale;
        [self applyThemeFontsAndWidth];
    });
#else
    (void)scale;
#endif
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
        if ([norm isEqualToString:@"off"] && !self->_noticeActive && !self->_snapshotActive) {
            [self hideCardAnimated:YES];
        } else {
            [self applyVisibilityForCurrentState];
        }
    });
#endif
}

- (void)updateWithStatusPayload:(NSDictionary *)payload {
#if TARGET_OS_IPHONE
    NSDictionary *snapshot = [payload copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self renderPayloadOnMain:snapshot asSnapshot:NO];
    });
#else
    (void)payload;
#endif
}

- (void)showTransientStatusTitle:(NSString *)title
                          detail:(nullable NSString *)detail
                          accent:(nullable NSString *)accent
                        duration:(NSTimeInterval)duration {
#if TARGET_OS_IPHONE
    NSString *titleCopy = [title copy] ?: @"";
    NSString *detailCopy = [detail copy] ?: @"";
    NSString *accentCopy = [accent copy] ?: @"accent";
    NSTimeInterval stay = duration > 0.2 ? duration : 2.0;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self presentNoticeOnMainWithTitle:titleCopy detail:detailCopy accent:accentCopy duration:stay];
    });
#else
    (void)title; (void)detail; (void)accent; (void)duration;
#endif
}

- (void)showCaptureStatusSnapshot:(NSDictionary *)payload duration:(NSTimeInterval)duration {
#if TARGET_OS_IPHONE
    NSDictionary *snapshot = [payload copy] ?: @{};
    NSTimeInterval stay = duration > 0.5 ? duration : 4.5;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_hideCardBlock) {
            dispatch_block_cancel(self->_hideCardBlock);
            self->_hideCardBlock = nil;
        }
        self->_snapshotActive = YES;
        [self renderPayloadOnMain:snapshot asSnapshot:YES];
        if (!self->_isSessionActive) {
            __weak PTMCRecordingHUD *weakSelf = self;
            dispatch_block_t block = dispatch_block_create(0, ^{
                PTMCRecordingHUD *strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf->_snapshotActive = NO;
                if (!strongSelf->_isSessionActive && !strongSelf->_noticeActive) {
                    [strongSelf hideCardAnimated:YES];
                }
            });
            self->_hideCardBlock = block;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(stay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), block);
        } else {
            __weak PTMCRecordingHUD *weakSelf = self;
            dispatch_block_t block = dispatch_block_create(0, ^{
                PTMCRecordingHUD *strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf->_snapshotActive = NO;
                [strongSelf applyVisibilityForCurrentState];
            });
            self->_hideCardBlock = block;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(stay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), block);
        }
    });
#else
    (void)payload; (void)duration;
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

- (UIView *)makeDividerView {
    UIView *div = [[UIView alloc] init];
    div.translatesAutoresizingMaskIntoConstraints = NO;
    div.backgroundColor = [PTMCHUDTheme dividerColor];
    [div.heightAnchor constraintEqualToConstant:[PTMCHUDTheme dividerHeight]].active = YES;
    return div;
}

- (UIView *)makeKVRowWithTitle:(NSString *)title
                      outLabel:(UILabel * __strong *)outLabel
                      outValue:(UILabel * __strong *)outValue {
    UILabel *left = [[UILabel alloc] init];
    left.text = title;
    left.textColor = [PTMCHUDTheme labelTextColor];
    left.lineBreakMode = NSLineBreakByTruncatingTail;
    [left setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    [left setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *right = [[UILabel alloc] init];
    right.text = @"--";
    right.textAlignment = NSTextAlignmentRight;
    right.textColor = [PTMCHUDTheme primaryTextColor];
    right.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [right setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [right setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[left, right]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentFirstBaseline;
    row.spacing = 8.0;

    if (outLabel) *outLabel = left;
    if (outValue) *outValue = right;
    return row;
}

- (void)ensureCardCreated {
    if (_cardView) return;

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.userInteractionEnabled = NO;
    card.backgroundColor = [PTMCHUDTheme panelBackgroundColor];
    card.layer.cornerRadius = [PTMCHUDTheme cornerRadius];
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.masksToBounds = YES;
    card.layer.borderWidth = [PTMCHUDTheme borderWidth];
    card.layer.borderColor = [PTMCHUDTheme panelBorderColor].CGColor;

    // 1. Inline transient notice bar
    UIView *noticeDot = [[UIView alloc] init];
    noticeDot.translatesAutoresizingMaskIntoConstraints = NO;
    noticeDot.layer.cornerRadius = 3.0;
    noticeDot.backgroundColor = [PTMCHUDTheme accentColor];
    [NSLayoutConstraint activateConstraints:@[
        [noticeDot.widthAnchor constraintEqualToConstant:6.0],
        [noticeDot.heightAnchor constraintEqualToConstant:6.0]
    ]];

    UILabel *noticeTitle = [[UILabel alloc] init];
    noticeTitle.textColor = [PTMCHUDTheme primaryTextColor];
    noticeTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [noticeTitle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *noticeDetail = [[UILabel alloc] init];
    noticeDetail.textAlignment = NSTextAlignmentRight;
    noticeDetail.textColor = [PTMCHUDTheme labelTextColor];
    noticeDetail.lineBreakMode = NSLineBreakByTruncatingMiddle;

    UIStackView *noticeRow = [[UIStackView alloc] initWithArrangedSubviews:@[noticeDot, noticeTitle, noticeDetail]];
    noticeRow.axis = UILayoutConstraintAxisHorizontal;
    noticeRow.alignment = UIStackViewAlignmentCenter;
    noticeRow.spacing = 5.0;
    noticeRow.hidden = YES;

    UIView *noticeDiv = [self makeDividerView];
    noticeDiv.hidden = YES;

    // 2. Main header row (REC + elapsed timer left, codec/bitrate right)
    UIView *dot = [[UIView alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 3.5;
    dot.backgroundColor = [PTMCHUDTheme errorColor];
    [NSLayoutConstraint activateConstraints:@[
        [dot.widthAnchor constraintEqualToConstant:7.0],
        [dot.heightAnchor constraintEqualToConstant:7.0]
    ]];

    UILabel *title = [[UILabel alloc] init];
    title.textColor = [PTMCHUDTheme primaryTextColor];
    title.text = @"REC";
    [title setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *timer = [[UILabel alloc] init];
    timer.textColor = [PTMCHUDTheme primaryTextColor];
    timer.text = @"00:00.0";
    [timer setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *headerRight = [[UILabel alloc] init];
    headerRight.textAlignment = NSTextAlignmentRight;
    headerRight.textColor = [PTMCHUDTheme labelTextColor];
    headerRight.lineBreakMode = NSLineBreakByTruncatingMiddle;

    UIStackView *headerRow = [[UIStackView alloc] initWithArrangedSubviews:@[dot, title, timer, headerRight]];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.alignment = UIStackViewAlignmentCenter;
    headerRow.spacing = 5.0;

    // 3. Compact summary line
    UILabel *compactSummary = [[UILabel alloc] init];
    compactSummary.textColor = [PTMCHUDTheme labelTextColor];
    compactSummary.lineBreakMode = NSLineBreakByTruncatingMiddle;
    compactSummary.hidden = YES;

    // 4. Detailed capture & display telemetry rows
    UILabel *l1 = nil, *v1 = nil;
    UIView *rCapturePath = [self makeKVRowWithTitle:@"Capture Path" outLabel:&l1 outValue:&v1];
    _capturePathLabel = l1; _capturePathValue = v1;

    UILabel *l2 = nil, *v2 = nil;
    UIView *rMetalHUD = [self makeKVRowWithTitle:@"Metal HUD" outLabel:&l2 outValue:&v2];
    _metalHUDLabel = l2; _metalHUDValue = v2;

    UILabel *l3 = nil, *v3 = nil;
    UIView *rOutput = [self makeKVRowWithTitle:@"Output" outLabel:&l3 outValue:&v3];
    _outputLabel = l3; _outputValue = v3;

    UILabel *l4 = nil, *v4 = nil;
    UIView *rFrames = [self makeKVRowWithTitle:@"Frames" outLabel:&l4 outValue:&v4];
    _framesLabel = l4; _framesValue = v4;

    UILabel *l5 = nil, *v5 = nil;
    UIView *rDrops = [self makeKVRowWithTitle:@"Drops (G/R/E)" outLabel:&l5 outValue:&v5];
    _dropsLabel = l5; _dropsValue = v5;

    UILabel *l6 = nil, *v6 = nil;
    UIView *rAudioPath = [self makeKVRowWithTitle:@"Audio Path" outLabel:&l6 outValue:&v6];
    _audioPathLabel = l6; _audioPathValue = v6;

    UILabel *l7 = nil, *v7 = nil;
    UIView *rAudioBuf = [self makeKVRowWithTitle:@"Audio Buf" outLabel:&l7 outValue:&v7];
    _audioBufLabel = l7; _audioBufValue = v7;

    UILabel *l8 = nil, *v8 = nil;
    UIView *rLat = [self makeKVRowWithTitle:@"Hook / Present" outLabel:&l8 outValue:&v8];
    _latencyLabel = l8; _latencyValue = v8;

    UILabel *l9 = nil, *v9 = nil;
    UIView *rPool = [self makeKVRowWithTitle:@"Pool / Queue" outLabel:&l9 outValue:&v9];
    _poolLabel = l9; _poolValue = v9;

    UILabel *l10 = nil, *v10 = nil;
    UIView *rDisplayMode = [self makeKVRowWithTitle:@"Display Mode" outLabel:&l10 outValue:&v10];
    _displayModeLabel = l10; _displayModeValue = v10;

    UILabel *l11 = nil, *v11 = nil;
    UIView *rLayerFlags = [self makeKVRowWithTitle:@"Layer Flags" outLabel:&l11 outValue:&v11];
    _layerFlagsLabel = l11; _layerFlagsValue = v11;

    UILabel *l12 = nil, *v12 = nil;
    UIView *rDirectState = [self makeKVRowWithTitle:@"Direct State" outLabel:&l12 outValue:&v12];
    _directStateLabel = l12; _directStateValue = v12;

    UIView *div1 = [self makeDividerView];
    UIView *div2 = [self makeDividerView];
    UIView *div3 = [self makeDividerView];

    UIStackView *detailContainer = [[UIStackView alloc] initWithArrangedSubviews:@[
        div1,
        rCapturePath, rMetalHUD, rOutput, rFrames, rDrops,
        div2,
        rAudioPath, rAudioBuf, rLat, rPool,
        div3,
        rDisplayMode, rLayerFlags, rDirectState
    ]];
    detailContainer.axis = UILayoutConstraintAxisVertical;
    detailContainer.spacing = 2.5;
    [detailContainer setCustomSpacing:4.0 afterView:div1];
    [detailContainer setCustomSpacing:4.0 afterView:rDrops];
    [detailContainer setCustomSpacing:4.0 afterView:div2];
    [detailContainer setCustomSpacing:4.0 afterView:rPool];
    [detailContainer setCustomSpacing:4.0 afterView:div3];
    detailContainer.hidden = YES;

    UIStackView *root = [[UIStackView alloc] initWithArrangedSubviews:@[
        noticeRow, noticeDiv, headerRow, compactSummary, detailContainer
    ]];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 4.0;

    [card addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.topAnchor constraintEqualToAnchor:card.topAnchor constant:7.0],
        [root.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-7.0],
        [root.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:9.0],
        [root.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-9.0]
    ]];

    _cardView = card;
    _rootStack = root;
    _noticeRow = noticeRow;
    _noticeDot = noticeDot;
    _noticeTitleLabel = noticeTitle;
    _noticeDetailLabel = noticeDetail;
    _noticeDivider = noticeDiv;
    _headerRow = headerRow;
    _dotView = dot;
    _titleLabel = title;
    _timerLabel = timer;
    _headerRightLabel = headerRight;
    _compactSummaryLabel = compactSummary;
    _detailContainer = detailContainer;
    _div1 = div1;
    _div2 = div2;
    _div3 = div3;

    [self applyThemeFontsAndWidth];
}

- (void)applyThemeFontsAndWidth {
    if (!_cardView) return;
    double scale = (_appliedScale >= 0.05 && _appliedScale <= 1.0)
        ? _appliedScale
        : [PTMCHUDTheme defaultHUDScale];
    UIFont *hFont = [PTMCHUDTheme headerFontForHUDScale:scale];
    UIFont *lFont = [PTMCHUDTheme labelFontForHUDScale:scale];
    UIFont *vFont = [PTMCHUDTheme valueFontForHUDScale:scale];

    _noticeTitleLabel.font = hFont;
    _noticeDetailLabel.font = vFont;
    _titleLabel.font = hFont;
    _timerLabel.font = hFont;
    _headerRightLabel.font = vFont;
    _compactSummaryLabel.font = vFont;

    NSArray<UILabel *> *labels = @[
        _capturePathLabel, _metalHUDLabel, _outputLabel, _framesLabel, _dropsLabel,
        _audioPathLabel, _audioBufLabel, _latencyLabel, _poolLabel,
        _displayModeLabel, _layerFlagsLabel, _directStateLabel
    ];
    for (UILabel *lbl in labels) {
        lbl.font = lFont;
    }

    NSArray<UILabel *> *values = @[
        _capturePathValue, _metalHUDValue, _outputValue, _framesValue, _dropsValue,
        _audioPathValue, _audioBufValue, _latencyValue, _poolValue,
        _displayModeValue, _layerFlagsValue, _directStateValue
    ];
    for (UILabel *val in values) {
        val.font = vFont;
    }

    UIWindow *win = _cardView.window ?: [self activeHostWindow];
    CGFloat winW = win ? win.bounds.size.width : 1470.0;
    if (_cardWidthConstraint) {
        _cardWidthConstraint.constant = [PTMCHUDTheme panelWidthForWindowWidth:winW hudScale:scale];
    }
}

- (void)applyVisibilityForCurrentState {
    if (!_cardView) return;
    BOOL showBody = _isSessionActive || _snapshotActive ||
                    [_lastPhase isEqualToString:@"stopped"] || [_lastPhase isEqualToString:@"error"];

    _noticeRow.hidden = !_noticeActive;
    _noticeDivider.hidden = !(_noticeActive && showBody);
    _headerRow.hidden = !showBody;

    BOOL showDetailed = showBody &&
        (_snapshotActive || [self.overlayMode isEqualToString:@"detailed"]) &&
        ![_lastPhase isEqualToString:@"stopped"] && ![_lastPhase isEqualToString:@"error"];
    BOOL showCompact = showBody && !showDetailed;

    _compactSummaryLabel.hidden = !showCompact;
    _detailContainer.hidden = !showDetailed;
}

- (void)attachToWindowIfNeeded {
    [self ensureCardCreated];
    UIWindow *win = [self activeHostWindow];
    if (!win || !_cardView) return;

    CGFloat margin = [PTMCHUDTheme panelMargin];
    CGFloat topInset = win.safeAreaInsets.top;
    CGFloat topOffset = topInset > 1.0 ? (topInset + 8.0) : margin;
    double scale = (_appliedScale >= 0.05 && _appliedScale <= 1.0)
        ? _appliedScale
        : [PTMCHUDTheme defaultHUDScale];
    CGFloat panelW = [PTMCHUDTheme panelWidthForWindowWidth:win.bounds.size.width hudScale:scale];

    if (_cardView.superview != win) {
        [_cardView removeFromSuperview];
        [win addSubview:_cardView];
        _cardTopConstraint = [_cardView.topAnchor constraintEqualToAnchor:win.topAnchor constant:topOffset];
        _cardLeadingConstraint = [_cardView.leadingAnchor constraintEqualToAnchor:win.leadingAnchor constant:margin];
        _cardWidthConstraint = [_cardView.widthAnchor constraintEqualToConstant:panelW];
        [NSLayoutConstraint activateConstraints:@[_cardTopConstraint, _cardLeadingConstraint, _cardWidthConstraint]];
        atomic_store_explicit(&_attachedAtomic, true, memory_order_release);
        _cardView.alpha = 0.0;
        [UIView animateWithDuration:0.15 animations:^{
            self->_cardView.alpha = 1.0;
        }];
    } else {
        _cardTopConstraint.constant = topOffset;
        _cardLeadingConstraint.constant = margin;
        _cardWidthConstraint.constant = panelW;
        [win bringSubviewToFront:_cardView];
        atomic_store_explicit(&_attachedAtomic, true, memory_order_release);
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
    if (_hideCardBlock) {
        dispatch_block_cancel(_hideCardBlock);
        _hideCardBlock = nil;
    }
    [self setDotPulsing:NO];
    _visible = NO;
    _snapshotActive = NO;
    if (!_cardView || !_cardView.superview) {
        atomic_store_explicit(&_attachedAtomic, false, memory_order_release);
        return;
    }
    UIView *viewToDetach = _cardView;
    if (!animated) {
        [viewToDetach removeFromSuperview];
        atomic_store_explicit(&_attachedAtomic, false, memory_order_release);
        return;
    }
    [UIView animateWithDuration:0.20 animations:^{
        viewToDetach.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && !self->_visible) {
            [viewToDetach removeFromSuperview];
            atomic_store_explicit(&self->_attachedAtomic, false, memory_order_release);
        }
    }];
}

- (UIColor *)colorForAccent:(NSString *)accent {
    NSString *lower = accent.lowercaseString ?: @"";
    if ([lower isEqualToString:@"good"]) return [PTMCHUDTheme goodColor];
    if ([lower isEqualToString:@"warn"]) return [PTMCHUDTheme warnColor];
    if ([lower isEqualToString:@"error"]) return [PTMCHUDTheme errorColor];
    return [PTMCHUDTheme accentColor];
}

- (void)presentNoticeOnMainWithTitle:(NSString *)title
                              detail:(NSString *)detail
                              accent:(NSString *)accent
                            duration:(NSTimeInterval)duration {
    if (_hideNoticeBlock) {
        dispatch_block_cancel(_hideNoticeBlock);
        _hideNoticeBlock = nil;
    }
    [self attachToWindowIfNeeded];
    _noticeActive = YES;
    _noticeDot.backgroundColor = [self colorForAccent:accent];
    _noticeTitleLabel.text = title;
    _noticeDetailLabel.text = detail;
    _noticeDetailLabel.hidden = (detail.length == 0);
    [self applyVisibilityForCurrentState];

    __weak PTMCRecordingHUD *weakSelf = self;
    dispatch_block_t block = dispatch_block_create(0, ^{
        PTMCRecordingHUD *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_noticeActive = NO;
        [strongSelf applyVisibilityForCurrentState];
        BOOL keepOpen = strongSelf->_isSessionActive || strongSelf->_snapshotActive ||
                        [strongSelf->_lastPhase isEqualToString:@"stopped"] ||
                        [strongSelf->_lastPhase isEqualToString:@"error"];
        if (!keepOpen || [strongSelf.overlayMode isEqualToString:@"off"]) {
            if (!strongSelf->_isSessionActive && !strongSelf->_snapshotActive) {
                [strongSelf hideCardAnimated:YES];
            }
        }
    });
    _hideNoticeBlock = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

- (NSString *)formatDisplayMode:(nullable NSString *)rawMode {
    NSString *lower = rawMode.lowercaseString ?: @"";
    if ([lower isEqualToString:@"borderless_fs"]) return @"Borderless FS";
    if ([lower isEqualToString:@"space_fs"]) return @"Space FS";
    if ([lower isEqualToString:@"windowed"]) return @"Windowed";
    return @"Unknown";
}

- (void)renderPayloadOnMain:(NSDictionary *)payload asSnapshot:(BOOL)asSnapshot {
    NSString *phase = [payload[@"phase"] isKindOfClass:[NSString class]] ? payload[@"phase"] : @"idle";
    NSString *prevPhase = _lastPhase ?: @"idle";
    if (!asSnapshot) {
        _lastPhase = phase;
    }

    _isSessionActive = [phase isEqualToString:@"recording"] ||
                       [phase isEqualToString:@"arming"] ||
                       [phase isEqualToString:@"stopping"];

    if (!asSnapshot && [self.overlayMode isEqualToString:@"off"]) {
        if (_visible && !_noticeActive && !_snapshotActive) {
            [self hideCardAnimated:NO];
        }
        return;
    }

    if (!asSnapshot && [phase isEqualToString:@"idle"]) {
        return;
    }

    if (!asSnapshot && ([phase isEqualToString:@"stopped"] || [phase isEqualToString:@"error"])) {
        if (![prevPhase isEqualToString:@"recording"] && ![prevPhase isEqualToString:@"stopping"] &&
            ![prevPhase isEqualToString:@"arming"]) {
            return;
        }
        if (_hideCardBlock) {
            dispatch_block_cancel(_hideCardBlock);
            _hideCardBlock = nil;
        }
        [self attachToWindowIfNeeded];
        [self setDotPulsing:NO];
        BOOL isErr = [phase isEqualToString:@"error"];
        _dotView.backgroundColor = isErr ? [PTMCHUDTheme errorColor] : [PTMCHUDTheme goodColor];
        _titleLabel.text = isErr ? @"ERROR" : @"SAVED";
        _timerLabel.hidden = YES;

        NSString *outPath = [payload[@"outputPath"] isKindOfClass:[NSString class]] ? payload[@"outputPath"] : @"";
        NSString *fileName = outPath.lastPathComponent ?: @"";
        NSString *msg = [payload[@"message"] isKindOfClass:[NSString class]] ? payload[@"message"] : @"";
        uint64_t encodedVideo = [payload[@"encodedVideoFrames"] unsignedLongLongValue];
        _headerRightLabel.text = isErr ? @"Failed" : [NSString stringWithFormat:@"%llu frames", encodedVideo];
        _compactSummaryLabel.text = isErr ? msg : (fileName.length > 0 ? fileName : msg);
        [self applyVisibilityForCurrentState];

        __weak PTMCRecordingHUD *weakSelf = self;
        dispatch_block_t block = dispatch_block_create(0, ^{
            PTMCRecordingHUD *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf->_lastPhase = @"idle";
            if (!strongSelf->_isSessionActive && !strongSelf->_snapshotActive && !strongSelf->_noticeActive) {
                [strongSelf hideCardAnimated:YES];
            }
        });
        _hideCardBlock = block;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), block);
        return;
    }

    [self attachToWindowIfNeeded];
    _timerLabel.hidden = ![self _shouldShowTimerForPhase:phase];

    NSUInteger srcW = [payload[@"sourceWidth"] unsignedIntegerValue];
    NSUInteger srcH = [payload[@"sourceHeight"] unsignedIntegerValue];
    NSUInteger outW = [payload[@"outputWidth"] unsignedIntegerValue];
    NSUInteger outH = [payload[@"outputHeight"] unsignedIntegerValue];
    NSInteger fps = [payload[@"fps"] integerValue];
    NSInteger bitrateMbps = [payload[@"bitrateMbps"] integerValue];
    NSString *rawCodec = [payload[@"codec"] isKindOfClass:[NSString class]] ? payload[@"codec"] : @"hevc";
    NSString *codec = rawCodec.uppercaseString;
    NSString *rawAudioFmt = [payload[@"audioFormat"] isKindOfClass:[NSString class]] ? payload[@"audioFormat"] : @"off";
    NSString *audioFmt = rawAudioFmt.uppercaseString;
    NSString *audioEngine = [payload[@"audioEngine"] isKindOfClass:[NSString class]] ? payload[@"audioEngine"] : @"AUHAL";
    double sampleRate = [payload[@"audioSampleRate"] doubleValue];
    NSString *rawPath = [payload[@"presentPath"] isKindOfClass:[NSString class]] ? payload[@"presentPath"] : @"none";
    NSString *pathLabel = [PTMCHUDTheme displayNameForPresentPath:rawPath];
    NSString *hudMode = [payload[@"hudMode"] isKindOfClass:[NSString class]] ? payload[@"hudMode"] : @"off";
    BOOL includeHUD = [payload[@"includeMetalHUDInCapture"] boolValue];

    uint64_t encodedVideo = [payload[@"encodedVideoFrames"] unsignedLongLongValue];
    uint64_t capturedFrames = [payload[@"capturedFrames"] unsignedLongLongValue];
    uint64_t nonZeroAudio = [payload[@"audioNonZeroBuffers"] unsignedLongLongValue];
    uint64_t encodedAudio = [payload[@"encodedAudioBuffers"] unsignedLongLongValue];
    NSUInteger audioUnits = [payload[@"audioUnitsActive"] unsignedIntegerValue];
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
        _dotView.backgroundColor = [PTMCHUDTheme warnColor];
        _titleLabel.text = @"ARMING";
        [self setDotPulsing:YES];
    } else if ([phase isEqualToString:@"stopping"]) {
        _dotView.backgroundColor = [PTMCHUDTheme warnColor];
        _titleLabel.text = @"SAVING";
        [self setDotPulsing:NO];
    } else if ([phase isEqualToString:@"recording"]) {
        _dotView.backgroundColor = [PTMCHUDTheme errorColor];
        _titleLabel.text = @"REC";
        [self setDotPulsing:YES];
    } else {
        _dotView.backgroundColor = [PTMCHUDTheme accentColor];
        _titleLabel.text = @"STATUS";
        [self setDotPulsing:NO];
    }

    if (bitrateMbps > 0) {
        _headerRightLabel.text = [NSString stringWithFormat:@"%@ · %ldMbps", codec, (long)bitrateMbps];
    } else {
        _headerRightLabel.text = [NSString stringWithFormat:@"%@ · %ldfps", codec, (long)fps];
    }

    NSString *audioTag = [audioFmt isEqualToString:@"OFF"]
        ? @"No Audio"
        : [NSString stringWithFormat:@"%@ %@", (nonZeroAudio > 0 ? @"♪" : @"·"), audioFmt];
    NSString *dropTag = totalDrops > 0
        ? [NSString stringWithFormat:@"%llu drop", totalDrops]
        : @"0 drop";

    if (outW > 0 && outH > 0) {
        _compactSummaryLabel.text = [NSString stringWithFormat:@"%lux%lu · %@ · %@ · %@",
                                     (unsigned long)outW, (unsigned long)outH, pathLabel, audioTag, dropTag];
    } else {
        _compactSummaryLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ · %@",
                                     codec, pathLabel, audioTag, [PTMCHUDTheme displayNameForHUDMode:hudMode]];
    }

    // Capture pipeline block
    _capturePathValue.text = pathLabel;
    if ([rawPath isEqualToString:@"blit_fallback"]) {
        _capturePathValue.textColor = [PTMCHUDTheme warnColor];
    } else if ([rawPath isEqualToString:@"post_present_hud"] || [rawPath isEqualToString:@"same_command_buffer"]) {
        _capturePathValue.textColor = [PTMCHUDTheme accentColor];
    } else {
        _capturePathValue.textColor = [PTMCHUDTheme mutedTextColor];
    }

    BOOL hudOff = [hudMode.lowercaseString isEqualToString:@"off"] || hudMode.length == 0;
    if (hudOff) {
        _metalHUDValue.text = @"Off";
        _metalHUDValue.textColor = [PTMCHUDTheme mutedTextColor];
    } else if (includeHUD) {
        _metalHUDValue.text = [NSString stringWithFormat:@"Included (%@)", [PTMCHUDTheme displayNameForHUDMode:hudMode]];
        _metalHUDValue.textColor = [PTMCHUDTheme goodColor];
    } else {
        _metalHUDValue.text = @"Hidden (Clean)";
        _metalHUDValue.textColor = [PTMCHUDTheme primaryTextColor];
    }

    if (outW > 0 && outH > 0) {
        if (srcW > 0 && srcH > 0 && (srcW != outW || srcH != outH)) {
            _outputValue.text = [NSString stringWithFormat:@"%lux%lu→%lux%lu @%ld",
                                 (unsigned long)srcW, (unsigned long)srcH,
                                 (unsigned long)outW, (unsigned long)outH, (long)fps];
        } else {
            _outputValue.text = [NSString stringWithFormat:@"%lux%lu @%ld",
                                 (unsigned long)outW, (unsigned long)outH, (long)fps];
        }
    } else {
        _outputValue.text = [NSString stringWithFormat:@"Source @%ld", (long)fps];
    }

    _framesValue.text = [NSString stringWithFormat:@"%llu / %llu", encodedVideo, capturedFrames];
    _dropsValue.text = [NSString stringWithFormat:@"%llu / %llu / %llu", dGPU, dRes, dEnc];
    _dropsValue.textColor = totalDrops > 0 ? [PTMCHUDTheme errorColor] : [PTMCHUDTheme goodColor];

    // Audio & timing block
    if ([audioFmt isEqualToString:@"OFF"]) {
        _audioPathValue.text = @"Off";
        _audioPathValue.textColor = [PTMCHUDTheme mutedTextColor];
        _audioBufValue.text = @"--";
    } else {
        NSString *srTag = sampleRate > 0 ? [NSString stringWithFormat:@" %.0fk", sampleRate / 1000.0] : @"";
        _audioPathValue.text = [NSString stringWithFormat:@"%@%@ · %@", audioEngine, srTag, audioFmt];
        _audioPathValue.textColor = [PTMCHUDTheme primaryTextColor];
        _audioBufValue.text = [NSString stringWithFormat:@"%llu (%llu nz · %luu)",
                               encodedAudio, nonZeroAudio, (unsigned long)audioUnits];
    }
    _latencyValue.text = [NSString stringWithFormat:@"%llu / %llu us", hookUs, presentUs];
    _poolValue.text = [NSString stringWithFormat:@"%lu buf · q%llu", (unsigned long)bufCount, pending];

    // Display path block
    NSDictionary *diag = [payload[@"displayDiagnostics"] isKindOfClass:[NSDictionary class]]
        ? payload[@"displayDiagnostics"]
        : @{};
    NSString *winMode = [diag[@"windowMode"] isKindOfClass:[NSString class]] ? diag[@"windowMode"] : @"windowed";
    BOOL fbo = [diag[@"framebufferOnly"] boolValue];
    BOOL opaque = [diag[@"opaque"] boolValue];
    NSString *blocker = [diag[@"blocker"] isKindOfClass:[NSString class]] ? diag[@"blocker"] : @"Disabled";

    _displayModeValue.text = [self formatDisplayMode:winMode];
    _layerFlagsValue.text = [NSString stringWithFormat:@"FBO:%@ · %@",
                             fbo ? @"Yes" : @"No", opaque ? @"Opaque" : @"Alpha"];
    _directStateValue.text = blocker;
    if ([blocker isEqualToString:@"Direct Ready"]) {
        _directStateValue.textColor = [PTMCHUDTheme goodColor];
    } else if ([blocker isEqualToString:@"Disabled"]) {
        _directStateValue.textColor = [PTMCHUDTheme mutedTextColor];
    } else {
        _directStateValue.textColor = [PTMCHUDTheme warnColor];
    }

    [self applyVisibilityForCurrentState];
}

- (BOOL)_shouldShowTimerForPhase:(NSString *)phase {
    return [phase isEqualToString:@"recording"] ||
           [phase isEqualToString:@"arming"] ||
           [phase isEqualToString:@"stopping"];
}
#endif

@end
