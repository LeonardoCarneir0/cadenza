#import "TPNowPlaying.h"
#import "TPPlayer.h"
#import "TPTheme.h"
#import "TPArtwork.h"
#import "TPModels.h"
#import "TPLyrics.h"
#import "TPArtistImages.h"
#import <QuartzCore/QuartzCore.h>

@implementation TPNowPlayingController
@synthesize delegate, sheetSize, bottomInset;

- (void)viewDidUnload {
    // iOS 4 may unload an off-screen controller's view under memory pressure.
    // These ivars are non-owning pointers into that view hierarchy.
    [timer invalidate];
    timer = nil;
    [lyricsTimer invalidate];
    lyricsTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    backdrop = nil;
    artView = nil;
    artGloss = nil;
    titleLabel = nil;
    artistLabel = nil;
    albumLabel = nil;
    elapsedLabel = nil;
    remainingLabel = nil;
    scrubber = nil;
    playButton = nil;
    prevButton = nil;
    nextButton = nil;
    shuffleButton = nil;
    repeatButton = nil;
    closeButton = nil;
    queueButton = nil;
    lyricsButton = nil;
    lyricsView = nil;
    miniArt = nil;
    miniTitle = nil;
    miniArtist = nil;
    queueTable = nil;

    [super viewDidUnload];
}

- (void)dealloc {
    [queueRows release];
    [timer invalidate];
    [lyricsTimer invalidate];
    lyricsView.delegate = nil;
    [lyricsPath release];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [shownKey release];
    [artShownKey release];
    [super dealloc];
}

static UILabel *TPLabel(CGRect f, UIFont *font, UIColor *color, UITextAlignment al) {
    UILabel *l = [[[UILabel alloc] initWithFrame:f] autorelease];
    l.font = font;
    l.textColor = color;
    l.textAlignment = al;
    l.backgroundColor = [UIColor clearColor];
    return l;
}

static UIButton *TPIconButton(CGRect f, SEL sel, id target) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = f;
    b.showsTouchWhenHighlighted = NO;       // pressed = dimmed picture (TPSetDimButtonImage), not the white glow
    [b addTarget:target action:sel forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)loadView {
    CGSize sz = sheetSize;
    if (sz.width < 1 || sz.height < 1) sz = [[UIScreen mainScreen] applicationFrame].size;
    CGFloat W = sz.width, H = sz.height;
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, H)];
    v.backgroundColor = [TPTheme background];
    v.clipsToBounds = YES;
    self.view = v;
    [v release];

    backdrop = [[UIImageView alloc] initWithFrame:v.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [v addSubview:backdrop];
    [backdrop release];

    // ---- layout, anchored from the bottom so taller screens just get more air
    CGFloat playCY = H - 40 - bottomInset;
    CGFloat timesY = playCY - 58;
    CGFloat scrubY = timesY - 22;
    CGFloat artistY = scrubY - 46;
    CGFloat albumY = artistY + 22;
    CGFloat titleY = artistY - 28;
    CGFloat topPad = 44;
    artSize = titleY - 10 - topPad;
    if (artSize > W - 56) artSize = W - 56;
    if (artSize < 120) artSize = 120;
    CGFloat artY = topPad + (titleY - 10 - topPad - artSize) / 2;

    closeButton = TPIconButton(CGRectMake((W - 80) / 2, 4, 80, 38), @selector(close), self);
    TPSetDimButtonImage(closeButton, [TPTheme icon:TPIconChevronDown size:28 color:[TPTheme ink75]]);
    closeButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [v addSubview:closeButton];

    queueButton = TPIconButton(CGRectMake(W - 64, 4, 56, 38), @selector(toggleQueue), self);
    queueButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    TPSetDimButtonImage(queueButton, [TPTheme icon:TPIconQueue size:24 color:[TPTheme ink75]]);
    [v addSubview:queueButton];

    lyricsButton = TPIconButton(CGRectMake(8, 4, 56, 38), @selector(toggleLyrics), self);
    [v addSubview:lyricsButton];

    queueTable = [[TPTouchTableView alloc] initWithFrame:CGRectMake(0, topPad - 2, W, titleY - 8 - (topPad - 2)) style:UITableViewStylePlain];
    queueTable.backgroundColor = [UIColor clearColor];
    queueTable.separatorStyle = UITableViewCellSeparatorStyleNone;
    queueTable.indicatorStyle = [TPTheme indicatorStyle];
    queueTable.dataSource = self;
    queueTable.delegate = self;
    queueTable.hidden = YES;
    [v addSubview:queueTable];
    [queueTable release];

    // lyrics page: a small cover + title / artist row, then the lyrics down to the scrubber
    CGFloat headY = topPad;
    miniArt = [[UIImageView alloc] initWithFrame:CGRectMake(24, headY, 40, 40)];
    miniArt.layer.cornerRadius = 5;
    miniArt.layer.masksToBounds = YES;
    miniArt.hidden = YES;
    [v addSubview:miniArt];
    [miniArt release];
    miniTitle = TPLabel(CGRectMake(74, headY + 1, W - 74 - 24, 20), [TPTheme boldFont:16], [TPTheme ink], UITextAlignmentLeft);
    miniTitle.hidden = YES;
    [v addSubview:miniTitle];
    miniArtist = TPLabel(CGRectMake(74, headY + 21, W - 74 - 24, 18), [TPTheme font:14], [TPTheme accent], UITextAlignmentLeft);
    miniArtist.hidden = YES;
    [v addSubview:miniArtist];
    CGFloat lyricsTop = headY + 46;
    CGFloat lyricsH = scrubY - 2 - lyricsTop;
    if (lyricsH < 80) lyricsH = 80;
    lyricsView = [[TPLyricsView alloc] initWithFrame:CGRectMake(0, lyricsTop, W, lyricsH)];
    lyricsView.delegate = self;
    lyricsView.hidden = YES;
    [v addSubview:lyricsView];
    [lyricsView release];

    artView = [[UIImageView alloc] initWithFrame:CGRectMake((W - artSize) / 2, artY, artSize, artSize)];
    artView.layer.cornerRadius = 8;
    artView.layer.masksToBounds = YES;
    artView.layer.shouldRasterize = YES;
    artView.layer.rasterizationScale = [[UIScreen mainScreen] scale];
    artView.userInteractionEnabled = YES;
    UITapGestureRecognizer *artTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(artTapped)];
    [artView addGestureRecognizer:artTap];
    [artTap release];
    [v addSubview:artView];
    [artView release];
    if ([TPTheme glossCovers]) {
        artGloss = [[UIImageView alloc] initWithImage:[TPTheme coverGlossSize:CGSizeMake(artSize, artSize) radius:8]];
        artGloss.frame = artView.frame;
        [v addSubview:artGloss];
        [artGloss release];
    }

    titleLabel = TPLabel(CGRectMake(24, titleY, W - 48, 26), [TPTheme boldFont:21], [TPTheme ink], UITextAlignmentCenter);
    [v addSubview:titleLabel];
    artistLabel = TPLabel(CGRectMake(24, artistY, W - 48, 22), [TPTheme font:17], [TPTheme accent], UITextAlignmentCenter);
    artistLabel.userInteractionEnabled = YES;
    UITapGestureRecognizer *artistTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(artistTapped)];
    [artistLabel addGestureRecognizer:artistTap];
    [artistTap release];
    [v addSubview:artistLabel];
    albumLabel = TPLabel(CGRectMake(24, albumY, W - 48, 18), [TPTheme font:13], [TPTheme ink50], UITextAlignmentCenter);
    [v addSubview:albumLabel];

    scrubber = [[TPScrubber alloc] initWithFrame:CGRectMake(14, scrubY, W - 28, 30)];
    [scrubber addTarget:self action:@selector(scrubMoved) forControlEvents:UIControlEventValueChanged];
    [scrubber addTarget:self action:@selector(scrubEnded)
       forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [v addSubview:scrubber];
    [scrubber release];

    UIFont *tf = [TPTheme font:11];
    UIColor *tc = [TPTheme ink55];
    elapsedLabel = TPLabel(CGRectMake(24, timesY, 80, 14), tf, tc, UITextAlignmentLeft);
    elapsedLabel.text = @"0:00";
    [v addSubview:elapsedLabel];
    remainingLabel = TPLabel(CGRectMake(W - 24 - 80, timesY, 80, 14), tf, tc, UITextAlignmentRight);
    remainingLabel.text = @"-0:00";
    [v addSubview:remainingLabel];

    playButton = TPIconButton(CGRectMake((W - 72) / 2, playCY - 36, 72, 72), @selector(togglePlay), self);
    [v addSubview:playButton];
    prevButton = TPIconButton(CGRectMake(W / 2 - 36 - 74, playCY - 26, 68, 52), @selector(prevTapped), self);
    if ([TPTheme glossOrbs])
        TPSetDimButtonImage(prevButton, [TPTheme orbIcon:TPIconPrev diameter:50 iconSize:28 silver:YES]);
    else
        TPSetDimButtonImage(prevButton, [TPTheme icon:TPIconPrev size:34 color:[TPTheme ink]]);
    [v addSubview:prevButton];
    nextButton = TPIconButton(CGRectMake(W / 2 + 36 + 6, playCY - 26, 68, 52), @selector(nextTapped), self);
    if ([TPTheme glossOrbs])
        TPSetDimButtonImage(nextButton, [TPTheme orbIcon:TPIconNext diameter:50 iconSize:28 silver:YES]);
    else
        TPSetDimButtonImage(nextButton, [TPTheme icon:TPIconNext size:34 color:[TPTheme ink]]);
    [v addSubview:nextButton];
    shuffleButton = TPIconButton(CGRectMake(6, playCY - 22, 48, 44), @selector(shuffleTapped), self);
    [v addSubview:shuffleButton];
    repeatButton = TPIconButton(CGRectMake(W - 54, playCY - 22, 48, 44), @selector(repeatTapped), self);
    [v addSubview:repeatButton];

    UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(close)];
    sw.direction = UISwipeGestureRecognizerDirectionDown;
    sw.delegate = self;
    [v addGestureRecognizer:sw];
    [sw release];

    showingLyrics = [[NSUserDefaults standardUserDefaults] boolForKey:@"TPLyricsShown"];
    [self applyMode];
}

// Scrolling the lyrics downwards must not close the sheet.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    if (showingLyrics && [touch.view isDescendantOfView:lyricsView]) return NO;
    return YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(trackChanged) name:TPPlayerTrackChangedNotification object:nil];
    [nc addObserver:self selector:@selector(stateChanged) name:TPPlayerStateChangedNotification object:nil];
    [nc addObserver:self selector:@selector(artLoaded:) name:TPArtworkDidLoadNotification object:nil];
    [nc addObserver:self selector:@selector(queueChanged) name:TPPlayerQueueChangedNotification object:nil];
    [nc addObserver:self selector:@selector(lyricsLoaded:) name:TPLyricsDidLoadNotification object:nil];
    [self trackChanged];
    [self stateChanged];
}

#pragma mark - updates

- (void)close { [delegate nowPlayingRequestsDismiss]; }

- (void)willShow {
    [self view];
    shown = YES;
    [self trackChanged];
    [self stateChanged];
    [self tick];
    [self lyricsTick];
}

// Nothing may change on screen while the sheet slides (it is drawn as one flat bitmap then), so the timer waits.
- (void)beginUpdates {
    [timer invalidate];
    timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    updating = YES;
    [self updateLyricsTimer];
    [self tick];
}

- (void)didHide {
    [timer invalidate];
    timer = nil;
    shown = NO;
    updating = NO;
    [self updateLyricsTimer];
}

- (void)tick {
    TPPlayer *p = [TPPlayer shared];
    double d = [p duration];
    double t = [p currentTime];
    scrubber.duration = d;
    scrubber.elapsed = t;
    if (!scrubber.dragging) {
        elapsedLabel.text = TPFormatTime(t);
        remainingLabel.text = [@"-" stringByAppendingString:TPFormatTime(d > t ? d - t : 0)];
    }
}

- (void)scrubMoved {
    double t = scrubber.dragTime, d = scrubber.duration;
    elapsedLabel.text = TPFormatTime(t);
    remainingLabel.text = [@"-" stringByAppendingString:TPFormatTime(d > t ? d - t : 0)];
}
- (void)scrubEnded {
    [[TPPlayer shared] seekToTime:scrubber.dragTime];
}

- (void)updateArtForTrack:(TPTrack *)t {
    if (!artView) return;       // artwork may finish after the view hierarchy was unloaded
    TPAlbum *al = t.albumRef;
    UIImage *img = al ? [[TPArtworkStore shared] largeForAlbum:al] : nil;
    UIImage *thumb = al ? [[TPArtworkStore shared] thumbForAlbum:al] : nil;
    UIImage *show = img ? img : thumb;
    // Same cover as already shown (and no better picture has arrived since): nothing to rebuild. The backdrop gradient
    // is a bitmap the GPU would have to upload again, which is exactly what we do not want at the moment of the slide.
    NSString *k = al.key ? al.key : @"";
    if (artShownKey && [artShownKey isEqualToString:k] && artShownLarge == (img != nil) && artView.image) return;
    [artShownKey release];
    artShownKey = [k copy];
    artShownLarge = (img != nil);
    if (!show) show = [TPTheme placeholderArtOfSize:artSize];
    artView.image = show;
    miniArt.image = show;
    UIColor *tint = [TPArtworkStore averageColorOfImage:(thumb ? thumb : img)];
    backdrop.image = [TPTheme backgroundGradientWithColor:tint size:CGSizeMake(64, 480)];
}

- (void)reloadQueue {
    TPPlayer *p = [TPPlayer shared];
    NSMutableArray *rows = [NSMutableArray array];
    if ([p currentTrack]) [rows addObject:[p currentTrack]];
    [rows addObjectsFromArray:[p upcomingTracks]];
    [queueRows release];
    queueRows = [rows retain];
    [queueTable reloadData];
}

- (void)queueChanged { if (showingQueue) [self reloadQueue]; }

- (void)toggleQueue {
    showingQueue = !showingQueue;
    if (showingQueue && showingLyrics) {
        showingLyrics = NO;
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"TPLyricsShown"];
        [self updateLyricsTimer];
    }
    [self applyMode];
    if (showingQueue) {
        [self reloadQueue];
        [queueTable setContentOffset:CGPointZero animated:NO];
    }
}

// Which of cover / queue / lyrics is on screen. Cover is the default; the queue and the lyrics replace it (never both).
- (void)applyMode {
    BOOL cover = !showingQueue && !showingLyrics;
    artView.hidden = !cover;
    artGloss.hidden = !cover;
    queueTable.hidden = !showingQueue;
    lyricsView.hidden = !showingLyrics;
    miniArt.hidden = !showingLyrics;
    miniTitle.hidden = !showingLyrics;
    miniArtist.hidden = !showingLyrics;
    titleLabel.hidden = showingLyrics;
    artistLabel.hidden = showingLyrics;
    albumLabel.hidden = showingLyrics;
    TPSetDimButtonImage(queueButton, [TPTheme icon:TPIconQueue size:24 color:showingQueue ? [TPTheme accent] : [TPTheme ink75]]);
    TPSetDimButtonImage(lyricsButton, [TPTheme icon:TPIconLyrics size:24 color:showingLyrics ? [TPTheme accent] : [TPTheme ink75]]);
}

#pragma mark - lyrics

- (void)toggleLyrics {
    showingLyrics = !showingLyrics;
    [[NSUserDefaults standardUserDefaults] setBool:showingLyrics forKey:@"TPLyricsShown"];
    if (showingLyrics) showingQueue = NO;
    [self applyMode];
    if (showingLyrics) [self loadLyrics];
    [self updateLyricsTimer];
}

- (void)updateLyricsTimer {
    if (updating && showingLyrics) {
        if (!lyricsTimer) lyricsTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 target:self selector:@selector(lyricsTick) userInfo:nil repeats:YES];
    } else if (lyricsTimer) {
        [lyricsTimer invalidate];
        lyricsTimer = nil;
    }
}

- (void)loadLyrics {
    TPTrack *t = [[TPPlayer shared] currentTrack];
    [lyricsPath release];
    lyricsPath = [t.path copy];
    seekTargetAt = 0;
    if (!t) { [lyricsView showMessage:@""]; return; }
    TPLyricsState st = TPLyricsLoading;
    TPLyrics *ly = [[TPLyricsStore shared] lyricsForTrack:t state:&st];
    switch (st) {
        case TPLyricsReady:
            if (ly != lyricsView.lyrics) [lyricsView showLyrics:ly];
            [self lyricsTick];
            break;
        case TPLyricsMissing:
            [lyricsView showMessage:[TPArtistImages downloadsEnabled] ? @"No lyrics found"
                : @"No lyrics found\n\nTurn on Download Metadata in Settings to look for them online"];
            break;
        case TPLyricsOffline:
            [lyricsView showMessage:@"Couldn't reach lrclib.net"];
            break;
        case TPLyricsInstrumental:
            [lyricsView showMessage:@"Instrumental"];
            break;
        default:
            [lyricsView showMessage:@""];       // looking: local files answer in a blink, so no "searching" flash
            break;
    }
}

- (void)lyricsLoaded:(NSNotification *)n {
    NSString *p = [[n userInfo] objectForKey:@"path"];
    if (showingLyrics && shown && lyricsPath && [p isEqualToString:lyricsPath]) [self loadLyrics];
}

- (void)lyricsTick {
    if (!showingLyrics || !lyricsView.lyrics.synced) return;
    TPPlayer *p = [TPPlayer shared];
    double t = [p currentTime];
    if (seekTargetAt > 0) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - seekTargetAt < 1.6 && fabs(t - seekTarget) > 1.6) t = seekTarget + ([p isPlaying] ? now - seekTargetAt : 0);
        else seekTargetAt = 0;
    }
    [lyricsView updateTime:t animated:updating];
}

- (void)lyricsView:(TPLyricsView *)view didSelectTime:(NSTimeInterval)time {
    seekTarget = time;
    seekTargetAt = CFAbsoluteTimeGetCurrent();
    [[TPPlayer shared] seekToTime:time];
    [self lyricsTick];
}

#pragma mark - queue table

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)[queueRows count]; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 50; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = (TPListCell *)[tv dequeueReusableCellWithIdentifier:@"qrow"];
    if (!cell) {
        cell = [[[TPListCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"qrow"] autorelease];
        cell.backgroundColor = [UIColor clearColor];
        cell.contentView.backgroundColor = [UIColor clearColor];
        cell.rowView.translucent = YES;
    }
    TPTrack *t = [queueRows objectAtIndex:ip.row];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:t.title subtitle:t.artist
                           right:(t.duration > 0 ? TPFormatTime(t.duration) : nil)
                            left:nil album:t.albumRef showArt:YES circle:NO artSize:38
                         playing:(ip.row == 0) disclosure:NO];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    TPTrack *t = [queueRows objectAtIndex:ip.row];
    NSUInteger qi = [[[TPPlayer shared] queue] indexOfObjectIdenticalTo:t];
    if (qi != NSNotFound && ip.row > 0) [[TPPlayer shared] jumpToQueueIndex:(int)qi];
    [tv deselectRowAtIndexPath:ip animated:YES];
}

- (void)trackChanged {
    if (showingQueue) [self reloadQueue];
    TPTrack *t = [[TPPlayer shared] currentTrack];
    titleLabel.text = t ? t.title : @"Not Playing";
    artistLabel.text = t ? t.artist : @"";
    albumLabel.text = t ? t.album : @"";
    miniTitle.text = t ? t.title : @"";
    miniArtist.text = t ? t.artist : @"";
    [self updateArtForTrack:t];
    if (showingLyrics && shown) [self loadLyrics];
    if (t) {
        [shownKey release];
        shownKey = [t.albumKey copy];
    }
    [self tick];
}

- (void)artLoaded:(NSNotification *)n {
    TPTrack *t = [[TPPlayer shared] currentTrack];
    if (t && [[[n userInfo] objectForKey:@"key"] isEqualToString:t.albumKey]) [self updateArtForTrack:t];
}

- (void)stateChanged {
    TPPlayer *p = [TPPlayer shared];
    TPIcon pi = [p isPlaying] ? TPIconPause : TPIconPlay;
    if ([TPTheme glossOrbs])
        TPSetDimButtonImage(playButton, [TPTheme orbIcon:pi diameter:66 iconSize:36]);
    else
        TPSetDimButtonImage(playButton, [TPTheme icon:pi size:48 color:[TPTheme ink]]);
    UIColor *on = [TPTheme accent];
    UIColor *off = [TPTheme ink55];
    TPSetDimButtonImage(shuffleButton, [TPTheme icon:TPIconShuffle size:26 color:p.shuffle ? on : off]);
    TPIcon ri = (p.repeatMode == TPRepeatOne) ? TPIconRepeatOne : TPIconRepeat;
    TPSetDimButtonImage(repeatButton, [TPTheme icon:ri size:26 color:(p.repeatMode == TPRepeatOff) ? off : on]);
}

#pragma mark - actions

- (void)artTapped {
    TPTrack *t = [[TPPlayer shared] currentTrack];
    if (t && t.albumRef) [delegate nowPlayingRequestsAlbum:t.albumRef];
}
- (void)artistTapped {
    TPTrack *t = [[TPPlayer shared] currentTrack];
    NSString *name = [t.albumRef.artist length] ? t.albumRef.artist : t.artist;     // the name the Artists tab groups by
    if ([name length]) [delegate nowPlayingRequestsArtistNamed:name];
}
- (void)togglePlay { [[TPPlayer shared] togglePlayPause]; }
- (void)prevTapped { [[TPPlayer shared] previous]; }
- (void)nextTapped { [[TPPlayer shared] next]; }
- (void)shuffleTapped { [[TPPlayer shared] toggleShuffle]; }
- (void)repeatTapped { [[TPPlayer shared] cycleRepeatMode]; }

@end
