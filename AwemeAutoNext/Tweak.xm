//
//  AwemeAutoNext —— 抖音商城「看广告赚积分」自动点「下一个」
//
//  原理：不靠 30 秒定时器。广告播完后按钮才会出现，脚本持续扫屏，
//        命中「下一个 / 下一条 / 继续观看」等文案的可点击控件就自动触发点击。
//
//  注入：巨魔(TrollStore) + TrollFools / 巨魔注入器，注入到「抖音」App 内
//  控制：启动后右上角有个悬浮球，点一下开/关，长按可拖动
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - ======================= 配置区 =======================

// 命中这些文案就点（可自行增删）
// 后半部分是抖音商城「看广告赚金币」页面的实测文案，参考开源项目 webxin666/qishui-script
static NSArray<NSString *> *TargetKeywords(void) {
    return @[ @"下一个", @"下一条", @"下个广告", @"下一个广告", @"下一个视频",
              @"继续观看", @"继续看",
              @"再看一个视频继续领奖励", @"再看一个视频继续领取奖励", @"继续领奖励" ];
}

// 文案里含这些词的一律不点（防误触）
static NSArray<NSString *> *ExcludeWords(void) {
    return @[ @"跳过", @"关闭", @"安装", @"下载", @"举报", @"反馈", @"不感兴趣", @"坚持退出" ];
}

// 直播间特征词：同时命中 kLiveMinHits 个，就认定「已经进了直播间」，要点右上角 × 退出来
static NSArray<NSString *> *LiveKeywords(void) {
    return @[ @"说点什么", @"更多直播", @"小时榜", @"本场点赞",
              @"欢迎来到直播间", @"带货总榜", @"人气榜" ];
}
static const NSInteger kLiveMinHits = 2;
// 认不出 × 时按这个相对位置点（右上角），是老脚本在抖音直播间实测的位置
static const CGPoint kLiveCloseRatio = {0.944, 0.074};

static const NSTimeInterval kScanInterval   = 0.40;  // 扫屏间隔(秒)
static const NSTimeInterval kTapCooldown    = 3.00;  // 两次点击最小间隔(秒)
static const NSInteger      kNeedHits       = 2;     // 连续命中几次才点(防误触)
static const BOOL           kDefaultEnabled = YES;   // 启动后是否默认开启
static const BOOL           kShowBall       = YES;   // 是否显示悬浮开关球

// ↓↓↓ 坐标兜底（文案识别不到时，按固定位置盲点）↓↓↓
// 想改点击位置：把这里当成屏幕比例，x=0.5 是水平居中，y=0.8 是靠近底部
static const CGPoint        kFallbackPoint   = {0.50, 0.80};
static const NSTimeInterval kFallbackIdle    = 35.0; // 多久没点中按钮才让兜底出手(秒)
static const BOOL           kFallbackDefault = NO;   // 坐标兜底默认关，长按悬浮球开启

#pragma mark - ======================= 全局状态 =======================

static BOOL         gEnabled       = NO;
static BOOL         gCoordEnabled  = NO;   // 坐标兜底开关
static NSTimer     *gTimer         = nil;
static UIWindow    *gBallWindow    = nil;
static UIButton    *gBallButton    = nil;

static __weak UIView *gCandidateView = nil;
static NSString      *gCandidateText = nil;
static NSInteger      gCandidateHits = 0;
static NSTimeInterval gLastTapTime   = 0;   // 上次「命中按钮」点击时间，用于冷却
static NSTimeInterval gLastActionTime = 0;  // 上次任意成功点击时间，用于坐标兜底计时

// 防连点：同一个文案在 kRepeatWindow 内点了 kRepeatLimit 次还在，就暂停点它 kRepeatPause 秒
static NSMutableArray<NSDictionary *> *gRecentTaps = nil;
static NSMutableDictionary<NSString *, NSNumber *> *gPauseUntil = nil;
static const NSTimeInterval kRepeatWindow = 20.0;
static const NSInteger      kRepeatLimit  = 4;
static const NSTimeInterval kRepeatPause  = 30.0;

#pragma mark - ======================= 文本工具 =======================

// 归一化：去空白、去数字、去标点，让「下一个 (5)」和「下一个」等价
static NSString *NormalizeText(NSString *s) {
    if (s.length == 0) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSCharacterSet *punc = [NSCharacterSet punctuationCharacterSet];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ([ws characterIsMember:c]) continue;
        if (c >= '0' && c <= '9') continue;
        if ([punc characterIsMember:c]) continue;
        if (c == 0xFF08 || c == 0xFF09 || c == 0x3000) continue; // 全角括号/空格
        [out appendFormat:@"%C", c];
    }
    return out;
}

// 取一个视图上「用户看得见」的文字
static NSString *TextOfView(UIView *v) {
    NSMutableString *buf = [NSMutableString string];
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)v).text;
        if (t.length) [buf appendString:t];
    } else if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)v) titleForState:UIControlStateNormal];
        if (t.length == 0) t = [((UIButton *)v) titleForState:UIControlStateSelected];
        if (t.length == 0) t = [((UIButton *)v) titleForState:UIControlStateDisabled];
        if (t.length) [buf appendString:t];
    }
    if (v.accessibilityLabel.length) {
        if (buf.length) [buf appendString:@" "];
        [buf appendString:v.accessibilityLabel];
    }
    return buf;
}

static BOOL IsViewUsable(UIView *v, UIWindow *win) {
    if (!v || !win) return NO;
    if (v.hidden || v.alpha < 0.05) return NO;
    if (v.window != win) return NO;
    if (!v.userInteractionEnabled) {
        // UILabel 默认不可交互，交给上层判断；这里只在整条链都不可交互时放弃
        BOOL any = NO;
        UIView *p = v.superview;
        for (int i = 0; i < 6 && p; i++, p = p.superview) {
            if (p.userInteractionEnabled) { any = YES; break; }
        }
        if (!any) return NO;
    }
    CGRect f = [v convertRect:v.bounds toView:win];
    if (f.size.width < 16.0 || f.size.height < 12.0) return NO;
    if (!CGRectIntersectsRect(f, win.bounds)) return NO;
    return YES;
}

#pragma mark - ======================= 找按钮 =======================

static UIWindow *MainWindow(void) {
    UIWindow *fallback = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w == gBallWindow) continue;
        if (w.hidden || w.alpha < 0.01) continue;
        if (w.isKeyWindow) return w;
        if (!fallback && w.windowLevel <= UIWindowLevelNormal + 1.0) fallback = w;
    }
    return fallback;
}

// 返回得分最高的命中视图，*outText 为它的文案
static UIView *FindTarget(UIWindow *win, NSString **outText) {
    UIView *best = nil;
    NSInteger bestScore = -1;
    NSString *bestText = nil;

    NSArray<NSString *> *kws = TargetKeywords();
    NSArray<NSString *> *bans = ExcludeWords();

    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v == gBallWindow || v == gBallButton) continue;

        NSString *raw = TextOfView(v);
        if (raw.length > 0) {
            NSString *norm = NormalizeText(raw);
            if (norm.length > 0) {
                BOOL banned = NO;
                for (NSString *b in bans) {
                    if (norm.length && [raw containsString:b]) { banned = YES; break; }
                }
                if (!banned) {
                    for (NSString *kw in kws) {
                        NSInteger score = -1;
                        if ([norm isEqualToString:kw]) {
                            score = 100;                       // 完全一致，最可信
                        } else if ([norm containsString:kw] && norm.length <= kw.length + 3) {
                            score = 60;                        // 轻微修饰，如「下一个广告」
                        }
                        if (score > bestScore && IsViewUsable(v, win)) {
                            bestScore = score;
                            best = v;
                            bestText = raw;
                        }
                    }
                }
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    if (outText) *outText = bestText;
    return best;
}

#pragma mark - ======================= 触发点击 =======================

// 触发一个手势识别器绑定的 action
static BOOL FireGesture(UIGestureRecognizer *gr) {
    NSArray *targets = nil;
    @try {
        targets = [gr valueForKey:@"_targets"];
    } @catch (id e) {
        return NO;
    }
    if (![targets isKindOfClass:[NSArray class]] || targets.count == 0) return NO;

    BOOL did = NO;
    for (id t in targets) {
        id target = nil;
        SEL sel = NULL;
        @try {
            target = [t valueForKey:@"_target"];
        } @catch (id e) {}
        @try {
            id a = [t valueForKey:@"_action"];
            if ([a isKindOfClass:[NSString class]]) {
                sel = NSSelectorFromString(a);
            } else if ([a respondsToSelector:@selector(pointerValue)]) {
                sel = (SEL)[a pointerValue];
            }
        } @catch (id e) {}

        if (!target || !sel || ![target respondsToSelector:sel]) continue;

        NSMethodSignature *sig = [target methodSignatureForSelector:sel];
        if (!sig) continue;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = target;
        inv.selector = sel;
        NSUInteger argc = sig.numberOfArguments;
        for (NSUInteger i = 2; i < argc; i++) {
            id nilArg = nil;
            [inv setArgument:&nilArg atIndex:i];
        }
        if (argc > 2) {
            UIGestureRecognizer *g = gr;
            [inv setArgument:&g atIndex:2];
        }
        @try {
            [inv invoke];
            did = YES;
        } @catch (id e) {}
    }
    return did;
}

static BOOL TapView(UIView *v) {
    if (!v) return NO;

    // 1) 自身或祖先里有 UIControl，直接派发事件（最可靠）
    UIView *cur = v;
    for (int i = 0; i < 8 && cur; i++, cur = cur.superview) {
        if ([cur isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)cur;
            if (!c.enabled) continue;
            if (c.hidden || c.alpha < 0.05) continue;
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
    }

    // 2) 自身或祖先上挂的点击手势，直接触发它的 action
    cur = v;
    for (int i = 0; i < 8 && cur; i++, cur = cur.superview) {
        for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
            if (![gr isKindOfClass:[UITapGestureRecognizer class]]) continue;
            if (!gr.enabled) continue;
            if (FireGesture(gr)) return YES;
        }
    }

    // 3) 无障碍激活兜底
    if ([v respondsToSelector:@selector(accessibilityActivate)]) {
        if ([v accessibilityActivate]) return YES;
    }
    return NO;
}

// 按窗口坐标点一下：先找到那个点下面的视图，再走上面的三层点击逻辑
static BOOL TapPoint(UIWindow *win, CGPoint p) {
    if (!win) return NO;
    if (!CGRectContainsPoint(win.bounds, p)) return NO;
    UIView *v = [win hitTest:p withEvent:nil];
    if (!v || v == gBallButton || v == gBallWindow) return NO;
    return TapView(v);
}

#pragma mark - ======================= 坐标兜底 =======================

// 这个视图（或它的祖先）看起来像能点的东西吗？不像就不盲点，避免误开广告落地页
static BOOL HasTapCapability(UIView *v) {
    UIView *cur = v;
    for (int i = 0; i < 8 && cur; i++, cur = cur.superview) {
        if ([cur isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)cur;
            if (c.enabled && !c.hidden && c.alpha > 0.05) return YES;
        }
        for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
            if ([gr isKindOfClass:[UITapGestureRecognizer class]] && gr.enabled) return YES;
        }
        if ([cur isKindOfClass:[UIWindow class]]) break;
    }
    return NO;
}

// 按比例位置盲点一次；只有「距上次成功点击超过 kFallbackIdle 秒」才允许
static void TryCoordFallback(UIWindow *win, NSString *reason) {
    if (!gCoordEnabled) return;

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - gLastActionTime < kFallbackIdle) return;

    CGPoint p = CGPointMake(win.bounds.size.width * kFallbackPoint.x,
                            win.bounds.size.height * kFallbackPoint.y);
    UIView *v = [win hitTest:p withEvent:nil];
    if (!v || v == gBallButton || v == gBallWindow) return;
    if (!HasTapCapability(v)) return;

    if (TapView(v)) {
        gLastActionTime = now;
        NSLog(@"[AutoNext] 坐标兜底点击(%.0f,%.0f) 原因:%@", p.x, p.y, reason);
    }
}

#pragma mark - ======================= 直播间防护 =======================

// 把窗口里所有可见文字拼成一大串（归一化后），用来判断「这是不是直播间」
static NSString *CollectAllText(UIWindow *win) {
    NSMutableString *all = [NSMutableString string];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v == gBallWindow || v == gBallButton) continue;
        if (v.hidden || v.alpha < 0.05 || v.window != win) continue;
        NSString *t = TextOfView(v);
        if (t.length > 0) {
            [all appendString:NormalizeText(t)];
            [all appendString:@"|"];
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return all;
}

// 找第一个文字包含 needle 的可见视图；useYRange 时只认垂直中心落在 yRange 内的
static UIView *FindViewWithText(UIWindow *win, NSString *needle, CGRect *outRectInWin,
                                CGRect yRange, BOOL useYRange) {
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count > 0) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (v == gBallWindow || v == gBallButton) continue;
        if (v.hidden || v.alpha < 0.05 || v.window != win) continue;
        NSString *raw = TextOfView(v);
        if (raw.length > 0 && [NormalizeText(raw) containsString:needle]) {
            CGRect r = [v convertRect:v.bounds toView:win];
            if (r.size.width > 1.0 && r.size.height > 1.0) {
                BOOL ok = YES;
                if (useYRange) {
                    CGFloat mid = CGRectGetMidY(r);
                    ok = (mid >= CGRectGetMinY(yRange) && mid <= CGRectGetMaxY(yRange));
                }
                if (ok) {
                    if (outRectInWin) *outRectInWin = r;
                    return v;
                }
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
}

// 是不是「已经在直播间里」
static BOOL LooksLikeLiveRoom(UIWindow *win) {
    NSString *all = CollectAllText(win);
    if ([all containsString:@"可领奖励"]) return NO;  // 广告顶栏「27s后可领奖励 ×」，点它会提前关广告

    NSInteger hits = 0;
    for (NSString *k in LiveKeywords()) {
        if ([all containsString:k]) hits++;
    }
    return hits >= kLiveMinHits;
}

// 处理「广告自己跳直播间」：返回 YES 表示这一帧接管了，不要再做常规点击
static BOOL HandleLive(UIWindow *win, NSTimeInterval now) {
    if (now - gLastTapTime < kTapCooldown) return NO;

    // ①「3s后进入直播间 ｜ 取消」提示条 → 点「取消」拦住
    CGRect pr = CGRectZero;
    UIView *prompt = FindViewWithText(win, @"后进入直播间", &pr, CGRectZero, NO);
    if (prompt) {
        CGRect row = CGRectMake(0, CGRectGetMidY(pr) - 44.0, win.bounds.size.width, 88.0);
        UIView *cancel = FindViewWithText(win, @"取消", NULL, row, YES);
        BOOL did = NO;
        if (cancel) {
            did = TapView(cancel);
        } else {
            // 「取消」没单独成段时，按提示文字右边固定偏移点（老脚本实测约 7% 屏宽）
            CGPoint p = CGPointMake(CGRectGetMaxX(pr) + 0.07 * win.bounds.size.width,
                                    CGRectGetMidY(pr));
            did = TapPoint(win, p);
        }
        if (did) {
            gLastTapTime = now;
            gLastActionTime = now;
            NSLog(@"[AutoNext] 广告要跳直播间，已点取消");
        }
        return YES;
    }

    // ② 已经进直播间了 → 点右上角 × 退出来
    if (LooksLikeLiveRoom(win)) {
        CGPoint p = CGPointMake(win.bounds.size.width * kLiveCloseRatio.x,
                                win.bounds.size.height * kLiveCloseRatio.y);
        if (TapPoint(win, p)) {
            gLastTapTime = now;
            gLastActionTime = now;
            NSLog(@"[AutoNext] 已经在直播间里，点右上角退回");
        }
        return YES;
    }
    return NO;
}

#pragma mark - ======================= 防连点 =======================

static BOOL IsTextPaused(NSString *text) {
    if (!gPauseUntil || !text) return NO;
    NSNumber *until = gPauseUntil[text];
    if (!until) return NO;
    if ([NSDate date].timeIntervalSince1970 < until.doubleValue) return YES;
    [gPauseUntil removeObjectForKey:text];
    return NO;
}

static void RecordTap(NSString *text) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!gRecentTaps) gRecentTaps = [NSMutableArray array];
    if (!gPauseUntil) gPauseUntil = [NSMutableDictionary dictionary];
    NSString *key = text ?: @"";
    [gRecentTaps addObject:@{ @"t": @(now), @"s": key }];

    NSMutableArray *keep = [NSMutableArray array];
    NSInteger same = 0;
    for (NSDictionary *d in gRecentTaps) {
        if (now - [d[@"t"] doubleValue] > kRepeatWindow) continue;
        [keep addObject:d];
        if ([d[@"s"] isEqualToString:key]) same++;
    }
    [gRecentTaps setArray:keep];

    if (same >= kRepeatLimit) {
        gPauseUntil[key] = @(now + kRepeatPause);
        gRecentTaps = [NSMutableArray array];
        NSLog(@"[AutoNext] 「%@」%.0f秒内点了%ld次还在，暂停%.0f秒",
              key, kRepeatWindow, (long)same, kRepeatPause);
    }
}

#pragma mark - ======================= 主扫描 =======================

static void Scan(void) {
    if (!gEnabled) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;

    UIWindow *win = MainWindow();
    if (!win) return;

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;

    // 优先处理「广告自己跳直播间」，接管了就不再走常规点击
    if (HandleLive(win, now)) return;

    NSString *text = nil;
    UIView *hit = FindTarget(win, &text);

    if (!hit) {
        gCandidateView = nil;
        gCandidateText = nil;
        gCandidateHits = 0;
        TryCoordFallback(win, @"没找到下一个按钮");
        return;
    }

    if (hit == gCandidateView && [text isEqualToString:(gCandidateText ?: @"")]) {
        gCandidateHits++;
    } else {
        gCandidateView = hit;
        gCandidateText = text;
        gCandidateHits = 1;
    }
    if (gCandidateHits < kNeedHits) return;   // 连续几帧都在才动手，防误触

    if (now - gLastTapTime < kTapCooldown) return;
    if (IsTextPaused(text)) return;   // 点了没反应的按钮，先歇一会儿

    if (TapView(hit)) {
        gLastTapTime = now;
        gLastActionTime = now;
        gCandidateHits = 0;
        RecordTap(text);
        NSLog(@"[AutoNext] 已点击: %@", text);
    }
}

static void EnsureTimer(void) {
    if (gTimer) return;
    gTimer = [NSTimer timerWithTimeInterval:kScanInterval repeats:YES block:^(NSTimer *t) {
        @autoreleasepool { Scan(); }
    }];
    [[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
}

#pragma mark - ======================= 悬浮开关球 =======================

@interface AutoNextBall : NSObject
+ (instancetype)shared;
- (void)install;
- (void)refresh;
- (void)onTap;
- (void)onLongPress:(UILongPressGestureRecognizer *)press;
- (void)onPan:(UIPanGestureRecognizer *)pan;
@end

@implementation AutoNextBall

+ (instancetype)shared {
    static AutoNextBall *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [AutoNextBall new]; });
    return s;
}

- (void)install {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gBallWindow) return;
        CGFloat s = 54.0;
        CGRect sb = [UIScreen mainScreen].bounds;
        gBallWindow = [[UIWindow alloc] initWithFrame:CGRectMake(sb.size.width - s - 10.0,
                                                                sb.size.height * 0.30,
                                                                s, s)];
        gBallWindow.windowLevel = UIWindowLevelAlert + 50.0;
        gBallWindow.backgroundColor = [UIColor clearColor];
        gBallWindow.rootViewController = [UIViewController new];
        gBallWindow.hidden = NO;

        gBallButton = [UIButton buttonWithType:UIButtonTypeCustom];
        gBallButton.frame = CGRectMake(0, 0, s, s);
        gBallButton.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
        gBallButton.layer.cornerRadius = s / 2.0;
        gBallButton.layer.borderWidth = 1.0;
        gBallButton.layer.borderColor = [UIColor whiteColor].CGColor;
        gBallButton.titleLabel.font = [UIFont boldSystemFontOfSize:10.0];
        gBallButton.titleLabel.numberOfLines = 2;
        gBallButton.titleLabel.textAlignment = NSTextAlignmentCenter;
        [gBallButton addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
        [gBallButton addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                                 action:@selector(onPan:)]];

        UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                            action:@selector(onLongPress:)];
        press.minimumPressDuration = 0.6;
        press.cancelsTouchesInView = NO;
        [gBallButton addGestureRecognizer:press];

        [gBallWindow.rootViewController.view addSubview:gBallButton];
        [self refresh];
        NSLog(@"[AutoNext] 悬浮球已安装");
    });
}

- (void)refresh {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gBallButton) return;
        NSString *title = [NSString stringWithFormat:@"%@\n%@",
                           (gEnabled ? @"自动开" : @"自动关"),
                           (gCoordEnabled ? @"坐标开" : @"坐标关")];
        [gBallButton setTitle:title forState:UIControlStateNormal];
        [gBallButton setTitleColor:(gEnabled ? [UIColor colorWithRed:0.25 green:0.95 blue:0.45 alpha:1.0]
                                             : [UIColor colorWithWhite:0.75 alpha:1.0])
                          forState:UIControlStateNormal];
    });
}

- (void)onTap {
    gEnabled = !gEnabled;
    gLastActionTime = [NSDate date].timeIntervalSince1970;  // 重新计时，避免刚开启就盲点
    NSLog(@"[AutoNext] %@", gEnabled ? @"开启" : @"关闭");
    [self refresh];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    gCoordEnabled = !gCoordEnabled;
    gLastActionTime = [NSDate date].timeIntervalSince1970;  // 重新计时，避免刚开启就盲点
    NSLog(@"[AutoNext] 坐标兜底%@", gCoordEnabled ? @"开启" : @"关闭");
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    [self refresh];
}

- (void)onPan:(UIPanGestureRecognizer *)pan {
    UIWindow *w = gBallWindow;
    if (!w) return;
    CGPoint t = [pan translationInView:w.superview];
    w.center = CGPointMake(w.center.x + t.x, w.center.y + t.y);
    [pan setTranslation:CGPointZero inView:w.superview];
}

@end

#pragma mark - ======================= 入口 =======================

__attribute__((constructor))
static void AwemeAutoNextInit(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gEnabled = kDefaultEnabled;
            gCoordEnabled = kFallbackDefault;
            gLastActionTime = [NSDate date].timeIntervalSince1970;
            if (kShowBall) [[AutoNextBall shared] install];
            EnsureTimer();
            NSLog(@"[AutoNext] 已加载，默认%@，坐标兜底%@",
                  kDefaultEnabled ? @"开启" : @"关闭",
                  kFallbackDefault ? @"开启" : @"关闭");
        });
    }
}
