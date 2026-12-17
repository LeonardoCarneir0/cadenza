#import "TPControllers.h"
#import "TPLibrary.h"
#import "TPArtwork.h"
#import "TPArtistImages.h"
#import "TPTopTracks.h"
#import "TPDeezer.h"
#import "TPLyrics.h"
#import "TPPlayer.h"
#import "TPTheme.h"
#import "TPHistory.h"
#import "TPEqualizer.h"
#import <QuartzCore/QuartzCore.h>

#pragma mark - helpers

// Settings that more than one screen reads (NSUserDefaults)
static NSString *const kArtistAlbumsGridKey = @"TPArtistAlbumsGrid";       // artist page Albums tab: list (default) or grid
static NSString *const kArtistShuffleTopKey = @"TPArtistShuffleTop";       // artist Shuffle: favour the top songs (default) or all songs equally
static BOOL TPBoolSetting(NSString *key, BOOL def) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    return [ud objectForKey:key] ? [ud boolForKey:key] : def;
}

static void TPBucket(NSArray *items, NSString *keyPath, NSArray **outLetters, NSArray **outSections) {
    NSMutableDictionary *buckets = [NSMutableDictionary dictionary];
    for (id it in items) {
        NSString *k = [it valueForKey:keyPath];
        unichar ch = TPSectionLetter(k);
        NSString *L = [NSString stringWithCharacters:&ch length:1];
        NSMutableArray *a = [buckets objectForKey:L];
        if (!a) {
            a = [NSMutableArray array];
            [buckets setObject:a forKey:L];
        }
        [a addObject:it];
    }
    NSMutableArray *lets = [NSMutableArray array];
    NSMutableArray *secs = [NSMutableArray array];
    for (unichar c = 'A'; c <= 'Z' + 1; c++) {
        unichar ch = (c == 'Z' + 1) ? '#' : c;
        NSString *L = [NSString stringWithCharacters:&ch length:1];
        NSArray *a = [buckets objectForKey:L];
        if (a) { [lets addObject:L]; [secs addObject:a]; }
    }
    *outLetters = lets;
    *outSections = secs;
}

static TPListCell *TPDequeueListCell(UITableView *tv, NSString *cid) {
    TPListCell *cell = (TPListCell *)[tv dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[[TPListCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid] autorelease];
    return cell;
}

static TPSectionHeader *TPHeaderFor(NSMutableDictionary *cache, NSString *text, CGFloat w) {
    TPSectionHeader *h = [cache objectForKey:text];
    if (!h) {
        h = [[[TPSectionHeader alloc] initWithFrame:CGRectMake(0, 0, w, 28)] autorelease];
        h.text = text;
        [cache setObject:h forKey:text];
    }
    return h;
}

static void TPPushAlbum(UIViewController *from, TPAlbum *a, NSString *backTitle) {
    TPAlbumDetailController *vc = [[TPAlbumDetailController alloc] initWithAlbum:a backTitle:backTitle];
    [from.navigationController pushViewController:vc animated:YES];
    [vc release];
}

#pragma mark - A..Z index strip

@protocol TPIndexBarDelegate <NSObject>
- (void)indexBar:(id)bar didSelectIndex:(int)idx;
@end

@interface TPIndexBar : UIView {
    NSArray *letters;
    id<TPIndexBarDelegate> delegate;
}
@property (nonatomic, retain) NSArray *letters;
@property (nonatomic, assign) id<TPIndexBarDelegate> delegate;
@end

@implementation TPIndexBar
@synthesize letters, delegate;
- (id)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) self.backgroundColor = [UIColor clearColor];
    return self;
}
- (void)dealloc { [letters release]; [super dealloc]; }
- (void)setLetters:(NSArray *)l {
    if (l != letters) { [letters release]; letters = [l retain]; }
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)r {
    int n = (int)[letters count];
    if (n == 0) return;
    CGFloat slot = self.bounds.size.height / n;
    UIFont *f = [TPTheme boldFont:10];
    [[TPTheme accent] set];
    for (int i = 0; i < n; i++)
        [[letters objectAtIndex:i] drawInRect:CGRectMake(0, i * slot + (slot - 12) / 2, self.bounds.size.width, 12)
                                     withFont:f lineBreakMode:UILineBreakModeClip alignment:UITextAlignmentCenter];
}
- (void)notify:(NSSet *)touches {
    int n = (int)[letters count];
    if (n == 0) return;
    CGFloat y = [[touches anyObject] locationInView:self].y;
    int i = (int)(y / (self.bounds.size.height / n));
    if (i < 0) i = 0;
    if (i >= n) i = n - 1;
    [delegate indexBar:self didSelectIndex:i];
}
- (void)touchesBegan:(NSSet *)t withEvent:(UIEvent *)e { [self notify:t]; }
- (void)touchesMoved:(NSSet *)t withEvent:(UIEvent *)e { [self notify:t]; }
@end

#pragma mark - base controller

@implementation TPBaseController

- (NSString *)screenTitle { return @""; }
- (BOOL)isEmpty { return NO; }

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [super dealloc];
}

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = [TPTheme background];
    self.view = v;
    [v release];
    CGRect b = v.bounds;
    table = [[TPTouchTableView alloc] initWithFrame:b style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = [TPTheme background];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.indicatorStyle = [TPTheme indicatorStyle];
    table.dataSource = self;
    table.delegate = self;
    [v addSubview:table];
    [table release];
    emptyView = [[TPEmptyView alloc] initWithFrame:CGRectMake(0, 100, b.size.width, b.size.height - 100)];
    emptyView.hidden = YES;
    [v addSubview:emptyView];
    [emptyView release];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(libraryChanged) name:TPLibraryDidUpdateNotification object:nil];
    [nc addObserver:self selector:@selector(scanProgress:) name:TPLibraryScanProgressNotification object:nil];
    [nc addObserver:self selector:@selector(playerChanged) name:TPPlayerTrackChangedNotification object:nil];
    [self libraryChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (needsReload) [table reloadData];
    needsReload = NO;
    NSIndexPath *sel = [table indexPathForSelectedRow];
    if (sel) [table deselectRowAtIndexPath:sel animated:NO];
}

- (void)reloadIfVisible {
    if (self.view.window) {
        [table reloadData];
        needsReload = NO;
    } else {
        needsReload = YES;
    }
}

- (void)libraryChanged {
    [self updateEmptyState];
    [self reloadIfVisible];
}

- (void)scanProgress:(NSNotification *)n {
    [self updateEmptyState];
    [self scanProgressChanged];
}
- (void)scanProgressChanged {}

- (void)playerChanged { [self reloadIfVisible]; }

// The search bars on the tabs are only buttons: tapping one opens the global search page (which has the real field).
- (void)openSearch {
    UINavigationController *nav = self.navigationController;
    if (!nav || [nav.topViewController isKindOfClass:[TPSearchController class]]) return;
    TPSearchController *vc = [[TPSearchController alloc] init];
    [nav pushViewController:vc animated:NO];
    [vc release];
}

- (void)updateEmptyState {
    BOOL empty = [self isEmpty];
    emptyView.hidden = !empty;
    [emptyView setProgress:-1];
    if (!empty) return;
    TPLibrary *lib = [TPLibrary shared];
    CGFloat top = table.tableHeaderView ? table.tableHeaderView.frame.size.height + 10 : 100;
    CGRect b = self.view.bounds;
    emptyView.frame = CGRectMake(0, top, b.size.width, b.size.height - top);
    if (lib.scanning) {
        if (lib.scanTotal > 0) {
            [emptyView setHeadline:@"Scanning…"
                              body:[NSString stringWithFormat:@"%d of %d files", lib.scanCount, lib.scanTotal]];
            [emptyView setProgress:(float)lib.scanCount / (float)lib.scanTotal];
        } else {
            [emptyView setHeadline:@"Scanning…" body:@"Looking for music files"];
            [emptyView setProgress:0];
        }
    } else {
        [emptyView setHeadline:@"No Music"
                          body:@"Copy music files to\n/var/mobile/Media/Music\nwith SSH or SFTP, then open Settings and tap Rescan Library."];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return 0; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    return [[[UITableViewCell alloc] init] autorelease];
}
@end

#pragma mark - Songs

@implementation TPSongsController

- (NSString *)screenTitle { return @"Songs"; }

- (void)dealloc {
    [letters release]; [sections release]; [headerCache release];
    [super dealloc];
}

- (BOOL)isEmpty { return [[TPLibrary shared].tracks count] == 0; }

- (void)loadView {
    [super loadView];
    CGFloat w = self.view.bounds.size.width;
    headerCache = [[NSMutableDictionary alloc] init];
    UIView *hv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 110)];
    hv.backgroundColor = [TPTheme background];
    TPTitleHeader *th = [[TPTitleHeader alloc] initWithTitle:@"Songs" width:w];
    header = th;
    th.actionButton.hidden = NO;
    [th.actionButton setTitle:@"Shuffle" forState:UIControlStateNormal];
    [th.actionButton addTarget:self action:@selector(shuffleAll) forControlEvents:UIControlEventTouchUpInside];
    [hv addSubview:th];
    [th release];
    search = [[TPSearchField alloc] initWithWidth:w];
    search.frame = CGRectMake(0, 62, w, 48);
    [search setTarget:self action:@selector(openSearch)];      // the bar is a button: tap = open the search page
    [hv addSubview:search];
    [search release];
    table.tableHeaderView = hv;
    [hv release];

    TPIndexBar *ib = [[TPIndexBar alloc] initWithFrame:CGRectMake(w - 20, 70, 20, self.view.bounds.size.height - 80)];
    ib.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleHeight;
    ib.delegate = (id<TPIndexBarDelegate>)self;
    ib.tag = 77;
    [self.view addSubview:ib];
    [ib release];
}

- (void)indexBar:(id)bar didSelectIndex:(int)idx {
    if (idx >= (int)[sections count]) return;
    [table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:idx]
                 atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

- (void)libraryChanged {
    NSArray *all = [TPLibrary shared].tracks;
    NSArray *l = nil, *s = nil;
    TPBucket(all, @"sortTitle", &l, &s);
    [letters release]; letters = [l retain];
    [sections release]; sections = [s retain];
    header.subtitleLabel.text = [all count] ? [NSString stringWithFormat:@"%d songs", (int)[all count]] : @"";
    TPIndexBar *ib = (TPIndexBar *)[self.view viewWithTag:77];
    ib.letters = letters;
    ib.hidden = ([letters count] < 2);
    [super libraryChanged];
}

- (void)shuffleAll {
    [[TPPlayer shared] playTracksShuffled:[TPLibrary shared].tracks];
}

- (TPTrack *)trackAtIndexPath:(NSIndexPath *)ip {
    return [[sections objectAtIndex:ip.section] objectAtIndex:ip.row];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)[sections count]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return (NSInteger)[[sections objectAtIndex:s] count];
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 56; }
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return 28; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    return TPHeaderFor(headerCache, [letters objectAtIndex:s], tv.bounds.size.width);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = TPDequeueListCell(tv, @"song");
    TPTrack *t = [self trackAtIndexPath:ip];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:t.title
                        subtitle:[NSString stringWithFormat:@"%@ — %@", t.artist, t.album]
                           right:(t.duration > 0 ? TPFormatTime(t.duration) : nil)
                            left:nil album:t.albumRef showArt:YES circle:NO artSize:44
                         playing:(t == [[TPPlayer shared] currentTrack]) disclosure:NO];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    TPTrack *t = [self trackAtIndexPath:ip];
    NSArray *list = [TPLibrary shared].tracks;
    NSUInteger found = [list indexOfObjectIdenticalTo:t];       // NSNotFound is not an int on 64-bit
    int idx = found == NSNotFound ? 0 : (int)found;
    [[TPPlayer shared] playTracks:list startIndex:idx];
    [tv deselectRowAtIndexPath:ip animated:YES];
}
@end

#pragma mark - Albums

@implementation TPAlbumsController

enum { TPSortTitle = 0, TPSortArtist = 1, TPSortRecent = 2, TPSortYear = 3 };
static NSString *const kAlbumSortKey = @"TPAlbumSort";
static NSString *const kAlbumViewKey = @"TPAlbumView";
static const int kAlbumTag = 79;
static const int kShelfCount = 12;          // covers per shelf
static const CGFloat kShelfSide = 104;
static const CGFloat kShelfHeight = 34 + 104 + 39 + 14;   // title row + cover + caption + gap

static NSInteger TPCmpAlbumsByArtist(id a, id b, void *ctx) {
    NSComparisonResult r = [[a sortArtist] compare:[b sortArtist]];
    if (r != NSOrderedSame) return r;
    int ya = [a year], yb = [b year];
    if (ya != yb) return ya < yb ? NSOrderedAscending : NSOrderedDescending;
    return [[a sortTitle] compare:[b sortTitle]];
}
static NSInteger TPCmpAlbumsByRecent(id a, id b, void *ctx) {
    double ta = [a added], tb = [b added];
    if (ta != tb) return ta > tb ? NSOrderedAscending : NSOrderedDescending;
    return [[a sortTitle] compare:[b sortTitle]];
}
static NSInteger TPCmpAlbumsByYear(id a, id b, void *ctx) {
    int ya = [a year] ? [a year] : -1, yb = [b year] ? [b year] : -1;      // newest first, undated last
    if (ya != yb) return ya > yb ? NSOrderedAscending : NSOrderedDescending;
    return [[a sortTitle] compare:[b sortTitle]];
}
static NSInteger TPCmpAlbumsByPlays(id a, id b, void *ctx) {
    NSDictionary *c = (NSDictionary *)ctx;
    int ca = [[c objectForKey:[a key]] intValue], cb = [[c objectForKey:[b key]] intValue];
    if (ca != cb) return ca > cb ? NSOrderedAscending : NSOrderedDescending;
    return [[a sortTitle] compare:[b sortTitle]];
}

// n random elements of `src` (partial Fisher-Yates)
static NSArray *TPRandomPick(NSArray *src, int n) {
    NSMutableArray *m = [NSMutableArray arrayWithArray:src];
    int count = (int)[m count];
    if (n > count) n = count;
    for (int i = 0; i < n; i++) {
        int j = i + (int)(arc4random() % (unsigned)(count - i));
        [m exchangeObjectAtIndex:i withObjectAtIndex:j];
    }
    return [m subarrayWithRange:NSMakeRange(0, n)];
}

- (NSString *)screenTitle { return @"Albums"; }

- (void)dealloc {
    [ordered release]; [sectionTitles release]; [sections release]; [indexTitles release]; [indexTargets release];
    [albumByKey release]; [shelfSpecs release]; [discoverPick release]; [throwbackPick release];
    [throwbackTitle release]; [headerCache release]; [shelvesView release]; [controlsView release]; [shelfSig release];
    [super dealloc];
}

- (BOOL)isEmpty { return [[TPLibrary shared].albums count] == 0; }

- (void)loadView {
    [super loadView];
    CGFloat w = self.view.bounds.size.width;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    sortMode = (int)[ud integerForKey:kAlbumSortKey];
    if (sortMode < 0 || sortMode > TPSortYear) sortMode = TPSortTitle;
    gridMode = [ud objectForKey:kAlbumViewKey] ? [ud boolForKey:kAlbumViewKey] : YES;     // covers first
    headerCache = [[NSMutableDictionary alloc] init];

    headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 110)];
    headerView.backgroundColor = [TPTheme background];
    TPTitleHeader *th = [[TPTitleHeader alloc] initWithTitle:@"Albums" width:w];
    header = th;
    th.actionButton.hidden = NO;
    [th.actionButton setTitle:@"Random" forState:UIControlStateNormal];
    [th.actionButton addTarget:self action:@selector(playRandomAlbum) forControlEvents:UIControlEventTouchUpInside];
    [headerView addSubview:th];
    [th release];
    search = [[TPSearchField alloc] initWithWidth:w];
    search.frame = CGRectMake(0, 62, w, 48);
    [search setTarget:self action:@selector(openSearch)];      // the bar is a button: tap = open the search page
    [headerView addSubview:search];
    [search release];
    table.tableHeaderView = headerView;
    [headerView release];

    controlsView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 82)];
    controlsView.backgroundColor = [TPTheme background];
    libLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 4, w - 170, 28)];
    libLabel.text = @"All Albums";
    libLabel.font = [TPTheme boldFont:20];
    libLabel.textColor = [TPTheme textPrimary];
    libLabel.backgroundColor = [TPTheme background];
    [controlsView addSubview:libLabel];
    [libLabel release];
    viewToggle = [UIButton buttonWithType:UIButtonTypeCustom];
    viewToggle.frame = CGRectMake(w - 170, 4, 156, 28);
    viewToggle.titleLabel.font = [TPTheme font:14];
    viewToggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [viewToggle setTitle:gridMode ? @"Show as List" : @"Show as Grid" forState:UIControlStateNormal];
    [viewToggle setTitleColor:[TPTheme accent] forState:UIControlStateNormal];
    TPDimTitleOnPress(viewToggle);
    [viewToggle addTarget:self action:@selector(toggleView) forControlEvents:UIControlEventTouchUpInside];
    [controlsView addSubview:viewToggle];
    sortBar = [[TPSegmentBar alloc] initWithFrame:CGRectMake(0, 36, w, 42)
                                           titles:[NSArray arrayWithObjects:@"Title", @"Artist", @"Recent", @"Year", nil]];
    sortBar.selectedIndex = sortMode;
    [sortBar addTarget:self action:@selector(sortChanged:) forControlEvents:UIControlEventValueChanged];
    [controlsView addSubview:sortBar];
    [sortBar release];

    TPIndexBar *ib = [[TPIndexBar alloc] initWithFrame:CGRectMake(w - 20, 70, 20, self.view.bounds.size.height - 80)];
    ib.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleHeight;
    ib.delegate = (id<TPIndexBarDelegate>)self;
    ib.tag = kAlbumTag;
    [self.view addSubview:ib];
    [ib release];
}

#pragma mark - shelves

static NSString *TPDecadeLabel(int year) {
    if (year <= 0) return @"?";
    return [NSString stringWithFormat:@"%02ds", (year / 10 * 10) % 100];
}

- (void)pickDiscover {
    NSArray *all = [TPLibrary shared].albums;
    NSDictionary *counts = [[TPHistory shared] counts];
    NSMutableArray *fresh = [NSMutableArray array];            // prefer what you have never played
    for (TPAlbum *al in all) if ([[counts objectForKey:al.key] intValue] == 0) [fresh addObject:al];
    [discoverPick release];
    discoverPick = [TPRandomPick([fresh count] >= kShelfCount ? fresh : all, kShelfCount) retain];
}

- (void)pickThrowback {
    NSMutableDictionary *byDecade = [NSMutableDictionary dictionary];
    for (TPAlbum *al in [TPLibrary shared].albums) {
        if (al.year < 1900) continue;
        NSNumber *d = [NSNumber numberWithInt:al.year / 10 * 10];
        NSMutableArray *a = [byDecade objectForKey:d];
        if (!a) { a = [NSMutableArray array]; [byDecade setObject:a forKey:d]; }
        [a addObject:al];
    }
    NSMutableArray *candidates = [NSMutableArray array];
    for (NSNumber *d in [byDecade allKeys]) if ([[byDecade objectForKey:d] count] >= 4) [candidates addObject:d];
    [throwbackPick release]; throwbackPick = nil;
    [throwbackTitle release]; throwbackTitle = nil;
    if ([candidates count] == 0) return;
    NSNumber *d = [candidates objectAtIndex:arc4random() % (unsigned)[candidates count]];
    throwbackPick = [TPRandomPick([byDecade objectForKey:d], kShelfCount) retain];
    throwbackTitle = [[NSString stringWithFormat:@"From the %ds", [d intValue]] retain];
}

// Returns YES when the shelves now show different albums than before.
- (BOOL)rebuildShelves {
    NSArray *all = [TPLibrary shared].albums;
    NSMutableArray *specs = [NSMutableArray array];
    if ([all count] >= 4) {
        TPHistory *hist = [TPHistory shared];
        NSMutableArray *played = [NSMutableArray array];
        for (NSString *k in [hist recentKeys]) {
            TPAlbum *al = [albumByKey objectForKey:k];
            if (al && [played count] < kShelfCount) [played addObject:al];
        }
        if ([played count]) [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Recently Played", @"title", played, @"albums", nil]];

        NSArray *byAdded = [all sortedArrayUsingFunction:TPCmpAlbumsByRecent context:NULL];
        [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Recently Added", @"title",
                          [byAdded subarrayWithRange:NSMakeRange(0, MIN(kShelfCount, (int)[byAdded count]))], @"albums", nil]];

        if (!discoverPick) [self pickDiscover];
        [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Discover", @"title", discoverPick, @"albums",
                          [NSNumber numberWithBool:YES], @"reroll", nil]];

        NSDictionary *counts = [hist counts];
        NSMutableArray *playedAlbums = [NSMutableArray array];
        for (TPAlbum *al in all) if ([[counts objectForKey:al.key] intValue] > 0) [playedAlbums addObject:al];
        if ([playedAlbums count] >= 3) {
            NSArray *sorted = [playedAlbums sortedArrayUsingFunction:TPCmpAlbumsByPlays context:counts];
            [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:@"Heavy Rotation", @"title",
                              [sorted subarrayWithRange:NSMakeRange(0, MIN(kShelfCount, (int)[sorted count]))], @"albums", nil]];
        }

        if (!throwbackPick && !throwbackTitle) [self pickThrowback];
        if (throwbackPick) [specs addObject:[NSDictionary dictionaryWithObjectsAndKeys:throwbackTitle, @"title", throwbackPick, @"albums", nil]];
    }
    NSMutableString *sig = [NSMutableString string];
    for (NSDictionary *sp in specs) {
        [sig appendString:[sp objectForKey:@"title"]];
        for (TPAlbum *al in [sp objectForKey:@"albums"]) [sig appendString:al.key];
    }
    BOOL changed = ![sig isEqualToString:shelfSig ? shelfSig : @""];
    [shelfSig release]; shelfSig = [sig retain];
    [shelfSpecs release];
    shelfSpecs = [specs retain];
    return changed;
}

// (Re)creates the one view that holds every shelf. Kept between reloads so horizontal scroll positions survive.
- (void)refreshShelvesView {
    CGFloat w = self.view.bounds.size.width;
    [shelvesView removeFromSuperview];
    [shelvesView release];
    shelvesView = nil;
    if ([shelfSpecs count] == 0) return;
    shelvesView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, kShelfHeight * [shelfSpecs count])];
    shelvesView.backgroundColor = [TPTheme background];
    for (int i = 0; i < (int)[shelfSpecs count]; i++) {
        UIView *sv = [self shelfViewForSpec:[shelfSpecs objectAtIndex:i] index:i width:w];
        sv.frame = CGRectMake(0, i * kShelfHeight, w, kShelfHeight);
        [shelvesView addSubview:sv];
    }
}

- (UIView *)shelfViewForSpec:(NSDictionary *)spec index:(int)index width:(CGFloat)w {
    UIView *v = [[[UIView alloc] initWithFrame:CGRectMake(0, 0, w, kShelfHeight)] autorelease];
    v.backgroundColor = [TPTheme background];
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, 4, w - 120, 26)];
    l.text = [spec objectForKey:@"title"];
    l.font = [TPTheme boldFont:20];
    l.textColor = [TPTheme textPrimary];
    l.backgroundColor = [TPTheme background];
    [v addSubview:l];
    [l release];
    if ([[spec objectForKey:@"reroll"] boolValue]) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(w - 100, 4, 90, 26);
        b.titleLabel.font = [TPTheme font:14];
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
        [b setTitle:@"Shuffle" forState:UIControlStateNormal];
        [b setTitleColor:[TPTheme accent] forState:UIControlStateNormal];
        TPDimTitleOnPress(b);
        [b addTarget:self action:@selector(rerollDiscover) forControlEvents:UIControlEventTouchUpInside];
        [v addSubview:b];
    }
    NSArray *albums = [spec objectForKey:@"albums"];
    UIScrollView *sv = [[TPTouchScrollView alloc] initWithFrame:CGRectMake(0, 34, w, [TPShelfTile heightForSide:kShelfSide])];
    sv.backgroundColor = [TPTheme background];
    sv.opaque = YES;
    sv.showsHorizontalScrollIndicator = NO;
    sv.showsVerticalScrollIndicator = NO;
    sv.directionalLockEnabled = YES;
    sv.alwaysBounceHorizontal = YES;
    sv.delaysContentTouches = NO;          // shelf tiles darken the moment they are touched
    for (int i = 0; i < (int)[albums count]; i++) {
        TPShelfTile *t = [[TPShelfTile alloc] initWithAlbum:[albums objectAtIndex:i] x:14 + i * (kShelfSide + 12) side:kShelfSide];
        [t addTarget:self action:@selector(shelfTileTapped:) forControlEvents:UIControlEventTouchUpInside];
        [sv addSubview:t];
        [t release];
    }
    sv.contentSize = CGSizeMake(14 + [albums count] * (kShelfSide + 12) + 2, sv.frame.size.height);
    [v addSubview:sv];
    [sv release];
    return v;
}

- (void)shelfTileTapped:(TPShelfTile *)tile {
    TPPushAlbum(self, tile.album, @"Albums");
}

- (void)rerollDiscover {
    [self pickDiscover];
    [self rebuildShelves];
    [self refreshShelvesView];
    [table reloadData];
}

- (void)playRandomAlbum {
    NSArray *all = [TPLibrary shared].albums;
    if ([all count] == 0) return;
    TPAlbum *al = [all objectAtIndex:arc4random() % (unsigned)[all count]];
    [[TPPlayer shared] playTracks:al.tracks startIndex:0];
}

#pragma mark - model

// Sorts the library in the current mode and cuts it into sections (+ the strip on the right).
- (void)rebuild {
    NSArray *all = [TPLibrary shared].albums;
    NSArray *l = nil, *s = nil;
    NSArray *idxTitles = nil, *idxTargets = nil;
    [ordered release]; ordered = nil;

    NSMutableDictionary *byKey = [NSMutableDictionary dictionaryWithCapacity:[all count]];
    for (TPAlbum *al in all) [byKey setObject:al forKey:al.key];
    [albumByKey release]; albumByKey = [byKey retain];

    if (sortMode == TPSortTitle) {
        ordered = [all retain];                                    // the library keeps it sorted by title
        TPBucket(all, @"sortTitle", &l, &s);
    } else if (sortMode == TPSortArtist) {
        ordered = [[all sortedArrayUsingFunction:TPCmpAlbumsByArtist context:NULL] retain];
        TPBucket(ordered, @"sortArtist", &l, &s);
    } else if (sortMode == TPSortRecent) {
        ordered = [[all sortedArrayUsingFunction:TPCmpAlbumsByRecent context:NULL] retain];
        static const double kDay = 86400.0;
        NSArray *names = [NSArray arrayWithObjects:@"Past Week", @"Past Month", @"Past 3 Months", @"Past Year", @"Older", nil];
        double limits[5] = {7 * kDay, 30 * kDay, 90 * kDay, 365 * kDay, 1e18};
        NSMutableArray *bucket[5];
        for (int i = 0; i < 5; i++) bucket[i] = [NSMutableArray array];
        double now = [[NSDate date] timeIntervalSince1970];
        for (TPAlbum *al in ordered) {
            double age = now - al.added;
            int i = 0;
            while (i < 4 && age > limits[i]) i++;
            [bucket[i] addObject:al];
        }
        NSMutableArray *ln = [NSMutableArray array], *sn = [NSMutableArray array];
        for (int i = 0; i < 5; i++)
            if ([bucket[i] count]) { [ln addObject:[names objectAtIndex:i]]; [sn addObject:bucket[i]]; }
        l = ln; s = sn;
    } else {
        ordered = [[all sortedArrayUsingFunction:TPCmpAlbumsByYear context:NULL] retain];
        NSMutableArray *ln = [NSMutableArray array], *sn = [NSMutableArray array];
        int lastYear = -2;
        for (TPAlbum *al in ordered) {
            int y = al.year ? al.year : -1;
            if (y != lastYear || [sn count] == 0) {
                [ln addObject:y > 0 ? [NSString stringWithFormat:@"%d", y] : @"Unknown"];
                [sn addObject:[NSMutableArray array]];
                lastYear = y;
            }
            [[sn lastObject] addObject:al];
        }
        l = ln; s = sn;
        // strip: one entry per decade, jumping to that decade's newest year
        NSMutableArray *it = [NSMutableArray array], *tg = [NSMutableArray array];
        NSString *lastLabel = nil;
        for (int i = 0; i < (int)[s count]; i++) {
            NSString *lab = TPDecadeLabel([[[s objectAtIndex:i] objectAtIndex:0] year]);
            if (![lab isEqualToString:lastLabel]) {
                [it addObject:lab]; [tg addObject:[NSNumber numberWithInt:i]];
                lastLabel = lab;
            }
        }
        idxTitles = it; idxTargets = tg;
    }
    if (sortMode == TPSortTitle || sortMode == TPSortArtist) {
        idxTitles = l;
        NSMutableArray *tg = [NSMutableArray array];
        for (int i = 0; i < (int)[l count]; i++) [tg addObject:[NSNumber numberWithInt:i]];
        idxTargets = tg;
    }
    [sectionTitles release]; sectionTitles = [l retain];
    [sections release]; sections = [s retain];
    [indexTitles release]; indexTitles = [idxTitles retain];
    [indexTargets release]; indexTargets = [idxTargets retain];
    [self updateSubtitle];
    [self updateIndexBar];
}

- (void)updateSubtitle {
    int n = (int)[ordered count];
    header.subtitleLabel.text = n ? [NSString stringWithFormat:@"%d albums", n] : @"";
}

- (void)updateIndexBar {
    if (![self isViewLoaded]) return;
    TPIndexBar *ib = (TPIndexBar *)[self.view viewWithTag:kAlbumTag];
    ib.letters = indexTitles;
    ib.hidden = ([indexTitles count] < 2);
}

- (void)libraryChanged {
    [discoverPick release]; discoverPick = nil;               // new library, new random picks
    [throwbackPick release]; throwbackPick = nil;
    [throwbackTitle release]; throwbackTitle = nil;
    [self rebuild];
    [self rebuildShelves];
    [self refreshShelvesView];
    [super libraryChanged];
}

// What you played since last time shows up in the shelves.
- (void)viewWillAppear:(BOOL)animated {
    if ([ordered count] && [self rebuildShelves]) {
        [self refreshShelvesView];
        needsReload = YES;
    }
    [super viewWillAppear:animated];
}

#pragma mark - actions

- (void)reloadAtTop {
    [table reloadData];
    [table setContentOffset:CGPointZero animated:NO];
}

- (void)sortChanged:(TPSegmentBar *)bar {
    sortMode = bar.selectedIndex;
    [[NSUserDefaults standardUserDefaults] setInteger:sortMode forKey:kAlbumSortKey];
    [self rebuild];
    [table reloadData];
    // stay at the start of the library (the "All Albums" row), not back at the shelves
    [table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:1] atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

- (void)toggleView {
    gridMode = !gridMode;
    [[NSUserDefaults standardUserDefaults] setBool:gridMode forKey:kAlbumViewKey];
    [viewToggle setTitle:gridMode ? @"Show as List" : @"Show as Grid" forState:UIControlStateNormal];
    [table reloadData];
}

- (void)indexBar:(id)bar didSelectIndex:(int)idx {
    if (idx >= (int)[indexTargets count]) return;
    int sec = [[indexTargets objectAtIndex:idx] intValue];
    if (sec >= (int)[sections count]) return;
    [table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:sec + 2]
                 atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

#pragma mark - table

// Sections: 0 = shelves, 1 = "All Albums" controls, 2... = the library (letters / years / ages).
- (NSArray *)albumsInSection:(NSInteger)s { return [sections objectAtIndex:s - 2]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2 + (NSInteger)[sections count]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == 0) return shelvesView ? 1 : 0;
    if (s == 1) return [ordered count] ? 1 : 0;
    NSInteger n = (NSInteger)[[self albumsInSection:s] count];
    return gridMode ? (n + 1) / 2 : n;
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 0) return kShelfHeight * [shelfSpecs count];
    if (ip.section == 1) return 82;
    return gridMode ? [TPAlbumGridRowView rowHeightForWidth:tv.bounds.size.width] : 64;
}
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return s < 2 ? 0 : 28; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    if (s < 2) return nil;
    return TPHeaderFor(headerCache, [sectionTitles objectAtIndex:s - 2], tv.bounds.size.width);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section < 2) {
        // One identifier per row: with a shared one the table handed the shelves cell to the controls row (and back),
        // re-parenting the big shelves view each time it scrolled into sight (a visible hitch on the way up).
        static NSString *hidShelves = @"holderShelves", *hidControls = @"holderControls";
        NSString *hid = (ip.section == 0) ? hidShelves : hidControls;
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:hid];
        if (!cell) {
            cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:hid] autorelease];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.backgroundColor = [TPTheme background];
        }
        UIView *v = (ip.section == 0) ? shelvesView : controlsView;
        for (UIView *old in [NSArray arrayWithArray:[cell.contentView subviews]]) if (old != v) [old removeFromSuperview];
        if (v.superview != cell.contentView) {
            v.frame = CGRectMake(0, 0, tv.bounds.size.width, v.frame.size.height);
            [cell.contentView addSubview:v];
        }
        return cell;
    }
    NSArray *list = [self albumsInSection:ip.section];
    if (gridMode) {
        static NSString *cid = @"grid";
        TPAlbumGridCell *cell = (TPAlbumGridCell *)[tv dequeueReusableCellWithIdentifier:cid];
        if (!cell) {
            cell = [[[TPAlbumGridCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid] autorelease];
            cell.gridView.delegate = self;
        }
        int i = (int)ip.row * 2;
        NSMutableArray *pair = [NSMutableArray arrayWithCapacity:2];
        [pair addObject:[list objectAtIndex:i]];
        if (i + 1 < (int)[list count]) [pair addObject:[list objectAtIndex:i + 1]];
        cell.gridView.albums = pair;
        return cell;
    }
    TPListCell *cell = TPDequeueListCell(tv, @"album");
    TPAlbum *al = [list objectAtIndex:ip.row];
    TPTrack *cur = [[TPPlayer shared] currentTrack];
    int n = (int)[al.tracks count];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:al.title
                        subtitle:[NSString stringWithFormat:@"%@ · %d song%@", al.artist, n, n == 1 ? @"" : @"s"]
                           right:al.year > 0 ? [NSString stringWithFormat:@"%d", al.year] : nil
                            left:nil album:al showArt:YES circle:NO artSize:52
                         playing:(cur != nil && cur.albumRef == al) disclosure:YES];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (!gridMode && ip.section >= 2) {
        [self albumGridDidSelectAlbum:[[self albumsInSection:ip.section] objectAtIndex:ip.row]];
    }
    [tv deselectRowAtIndexPath:ip animated:YES];
}

- (void)albumGridDidSelectAlbum:(TPAlbum *)a {
    TPPushAlbum(self, a, @"Albums");
}
@end

#pragma mark - Artists

@implementation TPArtistsController

- (NSString *)screenTitle { return @"Artists"; }
- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [[TPArtistImages shared] setListLoadingPaused:NO];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [letters release]; [sections release]; [headerCache release];
    [super dealloc];
}
- (BOOL)isEmpty { return [[TPLibrary shared].artists count] == 0; }

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(artistPicturesChanged)
                                                 name:TPArtistImageDidChangeNotification object:nil];
}
// A picture was downloaded, chosen, removed or cleared on an artist page: the rows on screen draw again and pick up the new
// set (they look pictures up while drawing). Not reloadData: that rebuilds every cell, which is a visible hitch if the user
// has already started scrolling when a download finishes.
- (void)artistPicturesChanged {
    for (UITableViewCell *c in [table visibleCells])
        if ([c isKindOfClass:[TPListCell class]]) [((TPListCell *)c).rowView setNeedsDisplay];
}

#pragma mark scrolling

// The one core of a 2G is shared between the scroll and the picture worker, and each finished picture repaints its row (two lines
// of text and the picture) in the middle of the scroll. So the worker leaves the list pictures alone while a finger is on the list
// or it is still gliding, and loads the ones on screen a moment after it comes to rest.
- (void)scrollViewWillBeginDragging:(UIScrollView *)sv {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(resumePictures) object:nil];
    [[TPArtistImages shared] setListLoadingPaused:YES];
}
- (void)scrollViewDidEndDragging:(UIScrollView *)sv willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self performSelector:@selector(resumePictures) withObject:nil afterDelay:0.1];
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)sv {
    [self performSelector:@selector(resumePictures) withObject:nil afterDelay:0.1];
}
- (void)resumePictures {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(resumePictures) object:nil];
    [[TPArtistImages shared] setListLoadingPaused:NO];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self resumePictures];                    // never leave the worker held when the list is not the one being scrolled
}

- (void)loadView {
    [super loadView];
    CGFloat w = self.view.bounds.size.width;
    headerCache = [[NSMutableDictionary alloc] init];
    UIView *hv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 110)];
    hv.backgroundColor = [TPTheme background];
    TPTitleHeader *th = [[TPTitleHeader alloc] initWithTitle:@"Artists" width:w];
    header = th;
    [hv addSubview:th];
    [th release];
    TPSearchField *search = [[TPSearchField alloc] initWithWidth:w];
    search.frame = CGRectMake(0, 62, w, 48);
    [search setTarget:self action:@selector(openSearch)];      // the bar is a button: tap = open the search page
    [hv addSubview:search];
    [search release];
    table.tableHeaderView = hv;
    [hv release];
    TPIndexBar *ib = [[TPIndexBar alloc] initWithFrame:CGRectMake(w - 20, 70, 20, self.view.bounds.size.height - 80)];
    ib.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleHeight;
    ib.delegate = (id<TPIndexBarDelegate>)self;
    ib.tag = 78;
    [self.view addSubview:ib];
    [ib release];
}

- (void)indexBar:(id)bar didSelectIndex:(int)idx {
    if (idx >= (int)[sections count]) return;
    [table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:idx]
                 atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

- (void)libraryChanged {
    NSArray *all = [TPLibrary shared].artists;
    NSArray *l = nil, *s = nil;
    TPBucket(all, @"sortName", &l, &s);
    [letters release]; letters = [l retain];
    [sections release]; sections = [s retain];
    header.subtitleLabel.text = [all count] ? [NSString stringWithFormat:@"%d artists", (int)[all count]] : @"";
    TPIndexBar *ib = (TPIndexBar *)[self.view viewWithTag:78];
    ib.letters = letters;
    ib.hidden = ([letters count] < 2);
    [super libraryChanged];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)[sections count]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)[[sections objectAtIndex:s] count]; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 60; }
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return 28; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    return TPHeaderFor(headerCache, [letters objectAtIndex:s], tv.bounds.size.width);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = TPDequeueListCell(tv, @"artist");
    TPArtist *a = [[sections objectAtIndex:ip.section] objectAtIndex:ip.row];
    int na = (int)[a.albums count];
    NSString *sub = [NSString stringWithFormat:@"%d album%@, %d song%@", na, na == 1 ? @"" : @"s",
                     a.trackCount, a.trackCount == 1 ? @"" : @"s"];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:a.name subtitle:sub right:nil left:nil
                           album:[a.albums count] ? [a.albums objectAtIndex:0] : nil
                         showArt:YES circle:YES artSize:44 playing:NO disclosure:YES];
    cell.rowView.artistName = a.name;       // its own picture if one was downloaded, else the album cover
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    TPArtist *a = [[sections objectAtIndex:ip.section] objectAtIndex:ip.row];
    TPArtistDetailController *vc = [[TPArtistDetailController alloc] initWithArtist:a backTitle:@"Artists"];
    [self.navigationController pushViewController:vc animated:YES];
    [vc release];
}
@end

#pragma mark - Global search

enum { TPKindArtist = 0, TPKindAlbum = 1, TPKindSong = 2 };
static const int kSearchLimit[3] = {3, 4, 6};          // rows per group before "Show all N"
static const CGFloat kSearchBarH = 48;

static BOOL TPKeyHasAll(NSString *key, NSArray *tokens) {
    for (NSString *t in tokens) if ([key rangeOfString:t].location == NSNotFound) return NO;
    return YES;
}

// Hits whose sort key starts with the first word come first; otherwise the library order (alphabetical) is kept.
static NSArray *TPRankHits(NSArray *hits, NSString *keyPath, NSString *first) {
    NSMutableArray *front = [NSMutableArray array], *rest = [NSMutableArray array];
    for (id it in hits) {
        if ([(NSString *)[it valueForKey:keyPath] hasPrefix:first]) [front addObject:it]; else [rest addObject:it];
    }
    if ([front count] == 0) return hits;
    [front addObjectsFromArray:rest];
    return front;
}

// Runs the searches on its own thread so typing never waits for a scan of the whole library (the 2G stuttered when
// the search ran on the main thread). Only the newest request counts: a search that has been overtaken by a newer one
// stops early. It also builds the lower-case search keys (once, lazily, only ever on this thread). Results go back to
// the main thread through +[TPSearchController searchFinished:].
@interface TPSearchEngine : NSObject {
    NSCondition *cond;
    NSDictionary *req;           // newest request that has not started yet
    unsigned latest;             // generation of the newest search; a running older one gives up
    BOOL started;
    NSArray *keyArtists;         // the artists array artistKeys belongs to
    NSArray *artistKeys;         // lower-case names, parallel to it
}
+ (TPSearchEngine *)shared;
- (void)submit:(NSDictionary *)r;
@end

@implementation TPSearchEngine

+ (TPSearchEngine *)shared {
    static TPSearchEngine *e = nil;
    if (!e) {
        e = [[TPSearchEngine alloc] init];
        e->cond = [[NSCondition alloc] init];
    }
    return e;
}

// request: gen, tokens (empty = nothing to find), tracks, albums, artists; "warm" = only build the keys, no answer
- (void)submit:(NSDictionary *)r {
    [cond lock];
    if ([r objectForKey:@"warm"] && req && ![req objectForKey:@"warm"]) { [cond unlock]; return; }     // never push out a real search
    [req release];
    req = [r retain];
    if (![r objectForKey:@"warm"]) latest = [[r objectForKey:@"gen"] unsignedIntValue];
    if (!started) {
        started = YES;
        [NSThread detachNewThreadSelector:@selector(run) toTarget:self withObject:nil];
    }
    [cond signal];
    [cond unlock];
}

- (BOOL)stopFor:(NSDictionary *)r {
    [cond lock];
    BOOL stop = [r objectForKey:@"warm"] ? (req != nil) : (latest != [[r objectForKey:@"gen"] unsignedIntValue]);
    [cond unlock];
    return stop;
}

- (void)run {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [NSThread setThreadPriority:0.4];
    for (;;) {
        NSAutoreleasePool *p2 = [[NSAutoreleasePool alloc] init];
        [cond lock];
        while (!req) [cond wait];
        NSDictionary *r = req;
        req = nil;
        [cond unlock];
        [self process:r];
        [r release];
        [p2 drain];
    }
    [pool drain];
}

- (void)process:(NSDictionary *)r {
    NSArray *tokens = [r objectForKey:@"tokens"];
    NSArray *tracks = [r objectForKey:@"tracks"], *albums = [r objectForKey:@"albums"], *artists = [r objectForKey:@"artists"];
    BOOL warm = ([r objectForKey:@"warm"] != nil);
    if (!artistKeys || keyArtists != artists) {
        NSMutableArray *keys = [NSMutableArray arrayWithCapacity:[artists count]];
        for (TPArtist *a in artists) [keys addObject:[a.name lowercaseString]];
        [artistKeys release]; artistKeys = [keys retain];
        [keyArtists release]; keyArtists = [artists retain];
    }
    if (warm) {
        int n = 0;
        for (TPTrack *t in tracks) {
            [t searchKey];
            if (++n % 200 == 0 && [self stopFor:r]) return;
        }
        return;
    }
    if ([tokens count] == 0) return;
    NSString *first = [tokens objectAtIndex:0];
    int n = 0;

    NSMutableArray *ar = [NSMutableArray array];
    for (int i = 0; i < (int)[artists count] && i < (int)[artistKeys count]; i++)
        if (TPKeyHasAll([artistKeys objectAtIndex:i], tokens)) [ar addObject:[artists objectAtIndex:i]];
    NSMutableArray *al = [NSMutableArray array];
    for (TPAlbum *a in albums) {
        if (++n % 200 == 0 && [self stopFor:r]) return;
        if (TPKeyHasAll(a.searchKey, tokens)) [al addObject:a];
    }
    NSMutableArray *so = [NSMutableArray array];
    for (TPTrack *t in tracks) {
        if (++n % 200 == 0 && [self stopFor:r]) return;
        if (TPKeyHasAll([t searchKey], tokens)) [so addObject:t];
    }
    if ([self stopFor:r]) return;
    NSDictionary *res = [NSDictionary dictionaryWithObjectsAndKeys:
                         [r objectForKey:@"gen"], @"gen",
                         [r objectForKey:@"text"], @"text",
                         TPRankHits(ar, @"sortName", first), @"ar",
                         TPRankHits(al, @"sortTitle", first), @"al",
                         TPRankHits(so, @"sortTitle", first), @"so", nil];
    [TPSearchController performSelectorOnMainThread:@selector(searchFinished:) withObject:res waitUntilDone:NO];
}
@end

static TPSearchController *sActiveSearch = nil;        // the page on screen (main thread only): where results are delivered

@implementation TPSearchController

- (NSString *)screenTitle { return @"Search"; }

- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    if (sActiveSearch == self) sActiveSearch = nil;
    [lastQuery release]; [artistHits release]; [albumHits release]; [songHits release];
    [kinds release]; [headerCache release];
    [super dealloc];
}

- (void)loadView {
    [super loadView];
    CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
    headerCache = [[NSMutableDictionary alloc] init];
    kinds = [[NSMutableArray alloc] init];
    sActiveSearch = self;
    const CGFloat cancelW = 78;
    search = [[TPSearchField alloc] initWithWidth:w - cancelW];
    search.frame = CGRectMake(0, 0, w - cancelW, kSearchBarH);
    search.field.delegate = self;
    search.field.placeholder = @"Artists, albums, songs";
    search.field.returnKeyType = UIReturnKeySearch;
    [self.view addSubview:search];
    [search release];
    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeCustom];
    cancel.frame = CGRectMake(w - cancelW, 0, cancelW, kSearchBarH);
    cancel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    cancel.titleLabel.font = [TPTheme font:17];
    [cancel setTitle:@"Cancel" forState:UIControlStateNormal];
    [cancel setTitleColor:[TPTheme accent] forState:UIControlStateNormal];
    [cancel setTitleColor:[[TPTheme accent] colorWithAlphaComponent:0.35f] forState:UIControlStateHighlighted];
    [cancel addTarget:self action:@selector(cancelSearch) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:cancel];
    table.frame = CGRectMake(0, kSearchBarH, w, h - kSearchBarH);
    // the hint / "No Results" text stays above the keyboard
    emptyView.frame = CGRectMake(0, kSearchBarH, w, MIN(h - kSearchBarH, 200));
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(queryChanged)
                                                 name:UITextFieldTextDidChangeNotification object:search.field];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!focused) {                       // not again when coming back from an album or artist page
        focused = YES;
        // next run-loop turn: the page is drawn first, the keyboard (slow to build the first time on the 2G) follows
        [search.field performSelector:@selector(becomeFirstResponder) withObject:nil afterDelay:0];
        [self performSelector:@selector(warmSearch) withObject:nil afterDelay:0.3];     // build the search keys before the first letter
    }
}

- (void)cancelSearch {
    [search.field resignFirstResponder];
    [self.navigationController popViewControllerAnimated:NO];
}

#pragma mark query

- (BOOL)textFieldShouldReturn:(UITextField *)tf { [tf resignFirstResponder]; return YES; }
- (BOOL)textFieldShouldClear:(UITextField *)tf {
    [self performSelector:@selector(runSearch) withObject:nil afterDelay:0];      // the text is empty once this returns
    return YES;
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)sv { [search.field resignFirstResponder]; }

// a short pause after the last key press: typing never waits for a search of the whole library
- (void)queryChanged {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(runSearch) object:nil];
    [self performSelector:@selector(runSearch) withObject:nil afterDelay:0.12];
}

- (void)libraryChanged {
    [lastQuery release]; lastQuery = nil;
    [self runSearch];
}

- (NSMutableDictionary *)requestWithGen:(unsigned)gen tokens:(NSArray *)tokens {
    TPLibrary *lib = [TPLibrary shared];
    NSArray *none = [NSArray array];             // a nil value would end the list early (or raise)
    return [NSMutableDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithUnsignedInt:gen], @"gen", tokens, @"tokens",
            lib.tracks ? lib.tracks : none, @"tracks", lib.albums ? lib.albums : none, @"albums",
            lib.artists ? lib.artists : none, @"artists", nil];
}
- (void)warmSearch {
    NSMutableDictionary *r = [self requestWithGen:queryGen tokens:[NSArray array]];
    [r setObject:[NSNumber numberWithBool:YES] forKey:@"warm"];
    [[TPSearchEngine shared] submit:r];
}

- (void)runSearch {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(runSearch) object:nil];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *typed = search.field.text ? search.field.text : @"";       // UITextField.text is nil until something was typed (iOS 4)
    NSString *q = [[typed lowercaseString] stringByTrimmingCharactersInSet:ws];
    if (lastQuery && [q isEqualToString:lastQuery]) return;
    [lastQuery release]; lastQuery = [q copy];
    expanded = 0;
    queryGen++;

    NSMutableArray *tokens = [NSMutableArray array];
    for (NSString *p in [q componentsSeparatedByCharactersInSet:ws]) if ([p length]) [tokens addObject:p];

    NSMutableDictionary *r = [self requestWithGen:queryGen tokens:tokens];
    [r setObject:[typed stringByTrimmingCharactersInSet:ws] forKey:@"text"];
    [[TPSearchEngine shared] submit:r];            // also cancels a search for older text that is still running
    if ([tokens count] == 0) [self showArtists:nil albums:nil songs:nil text:@""];     // nothing to wait for
}

// results of the engine (main thread); ignored when the text has changed since
+ (void)searchFinished:(NSDictionary *)r { [sActiveSearch applyResult:r]; }
- (void)applyResult:(NSDictionary *)r {
    if ([[r objectForKey:@"gen"] unsignedIntValue] != queryGen) return;
    [self showArtists:[r objectForKey:@"ar"] albums:[r objectForKey:@"al"] songs:[r objectForKey:@"so"] text:[r objectForKey:@"text"]];
}

- (void)showArtists:(NSArray *)ar albums:(NSArray *)al songs:(NSArray *)so text:(NSString *)text {
    [artistHits release]; artistHits = [ar retain];
    [albumHits release]; albumHits = [al retain];
    [songHits release]; songHits = [so retain];
    [kinds removeAllObjects];
    if ([ar count]) [kinds addObject:[NSNumber numberWithInt:TPKindArtist]];
    if ([al count]) [kinds addObject:[NSNumber numberWithInt:TPKindAlbum]];
    if ([so count]) [kinds addObject:[NSNumber numberWithInt:TPKindSong]];

    [emptyView setProgress:-1];
    if ([kinds count]) {
        emptyView.hidden = YES;
    } else {
        if ([text length])
            [emptyView setHeadline:@"No Results" body:[NSString stringWithFormat:@"Nothing matches “%@”.", text]];
        else
            [emptyView setHeadline:@"Search" body:@"Find artists, albums and songs\nin your library."];
        emptyView.hidden = NO;
    }
    [table reloadData];
    [table setContentOffset:CGPointZero animated:NO];
}

#pragma mark table

- (NSArray *)hitsForKind:(int)k { return k == TPKindArtist ? artistHits : (k == TPKindAlbum ? albumHits : songHits); }
- (int)kindOfSection:(NSInteger)s { return [[kinds objectAtIndex:s] intValue]; }
// how many results of group k are listed (the rest sit behind its "Show all" row)
- (int)visibleCount:(int)k {
    int n = (int)[[self hitsForKind:k] count];
    return (expanded & (1u << k)) ? n : MIN(n, kSearchLimit[k]);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)[kinds count]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    int k = [self kindOfSection:s];
    int vis = [self visibleCount:k];
    return vis + (vis < (int)[[self hitsForKind:k] count] ? 1 : 0);
}
- (BOOL)isMoreRow:(NSIndexPath *)ip { return (int)ip.row >= [self visibleCount:[self kindOfSection:ip.section]]; }

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    if ([self isMoreRow:ip]) return 44;
    int k = [self kindOfSection:ip.section];
    return k == TPKindArtist ? 60 : (k == TPKindAlbum ? 64 : 56);
}
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return 28; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    int k = [self kindOfSection:s];
    return TPHeaderFor(headerCache, k == TPKindArtist ? @"Artists" : (k == TPKindAlbum ? @"Albums" : @"Songs"), tv.bounds.size.width);
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    int k = [self kindOfSection:ip.section];
    NSArray *hits = [self hitsForKind:k];
    if ([self isMoreRow:ip]) {
        TPListCell *cell = TPDequeueListCell(tv, @"smore");
        cell.rowView.titleColor = [TPTheme accent];
        NSString *what = k == TPKindArtist ? @"artists" : (k == TPKindAlbum ? @"albums" : @"songs");
        [cell.rowView configureTitle:[NSString stringWithFormat:@"Show all %d %@", (int)[hits count], what]
                            subtitle:nil right:nil left:nil album:nil showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
        return cell;
    }
    if (k == TPKindArtist) {
        TPListCell *cell = TPDequeueListCell(tv, @"sartist");
        TPArtist *a = [hits objectAtIndex:ip.row];
        int na = (int)[a.albums count];
        NSString *sub = [NSString stringWithFormat:@"%d album%@, %d song%@", na, na == 1 ? @"" : @"s",
                         a.trackCount, a.trackCount == 1 ? @"" : @"s"];
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:a.name subtitle:sub right:nil left:nil
                               album:[a.albums count] ? [a.albums objectAtIndex:0] : nil
                             showArt:YES circle:YES artSize:44 playing:NO disclosure:YES];
        cell.rowView.artistName = a.name;
        return cell;
    }
    if (k == TPKindAlbum) {
        TPListCell *cell = TPDequeueListCell(tv, @"salbum");
        TPAlbum *al = [hits objectAtIndex:ip.row];
        TPTrack *cur = [[TPPlayer shared] currentTrack];
        int n = (int)[al.tracks count];
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:al.title
                            subtitle:[NSString stringWithFormat:@"%@ · %d song%@", al.artist, n, n == 1 ? @"" : @"s"]
                               right:al.year > 0 ? [NSString stringWithFormat:@"%d", al.year] : nil
                                left:nil album:al showArt:YES circle:NO artSize:52
                             playing:(cur != nil && cur.albumRef == al) disclosure:YES];
        return cell;
    }
    TPListCell *cell = TPDequeueListCell(tv, @"ssong");
    TPTrack *t = [hits objectAtIndex:ip.row];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:t.title
                        subtitle:[NSString stringWithFormat:@"%@ — %@", t.artist, t.album]
                           right:(t.duration > 0 ? TPFormatTime(t.duration) : nil)
                            left:nil album:t.albumRef showArt:YES circle:NO artSize:44
                         playing:(t == [[TPPlayer shared] currentTrack]) disclosure:NO];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    int k = [self kindOfSection:ip.section];
    if ([self isMoreRow:ip]) {
        expanded |= (1u << k);
        [tv reloadData];
        return;
    }
    [search.field resignFirstResponder];
    NSArray *hits = [self hitsForKind:k];
    if (k == TPKindArtist) {
        TPArtistDetailController *vc = [[TPArtistDetailController alloc] initWithArtist:[hits objectAtIndex:ip.row] backTitle:@"Search"];
        [self.navigationController pushViewController:vc animated:YES];
        [vc release];
    } else if (k == TPKindAlbum) {
        TPPushAlbum(self, [hits objectAtIndex:ip.row], @"Search");
    } else {
        [[TPPlayer shared] playTracks:hits startIndex:(int)ip.row];       // the songs found, from the one tapped
    }
}
@end

#pragma mark - Album detail

@implementation TPAlbumDetailController

- (id)initWithAlbum:(TPAlbum *)a backTitle:(NSString *)bt {
    if ((self = [super init])) {
        album = [a retain];
        backTitle = [bt copy];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [album release]; [backTitle release]; [discGroups release]; [discTitles release]; [headerCache release];
    [super dealloc];
}

// Splits the (already disc-sorted) tracks into one group per disc. Single-disc albums keep nil groups.
- (void)buildDiscGroups {
    NSMutableArray *groups = [NSMutableArray array];
    NSMutableArray *titles = [NSMutableArray array];
    int lastDisc = -1;
    for (TPTrack *t in album.tracks) {
        if ([groups count] == 0 || t.discNumber != lastDisc) {
            [groups addObject:[NSMutableArray array]];
            [titles addObject:(t.discNumber > 0 ? [NSString stringWithFormat:@"Disc %d", t.discNumber] : @"Other")];
            lastDisc = t.discNumber;
        }
        [[groups lastObject] addObject:t];
    }
    [discGroups release]; discGroups = nil;
    [discTitles release]; discTitles = nil;
    if ([groups count] > 1) {
        discGroups = [groups retain];
        discTitles = [titles retain];
    }
}

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = [TPTheme background];
    self.view = v;
    [v release];
    CGFloat w = f.size.width;
    [self buildDiscGroups];
    headerCache = [[NSMutableDictionary alloc] init];
    TPTopBar *bar = [[TPTopBar alloc] initWithWidth:w backTitle:backTitle];
    [bar.backButton addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:bar];
    topBar = bar;
    [bar release];

    table = [[TPTouchTableView alloc] initWithFrame:CGRectMake(0, 44, w, f.size.height - 44) style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = [TPTheme background];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.indicatorStyle = [TPTheme indicatorStyle];
    table.dataSource = self;
    table.delegate = self;
    [v addSubview:table];
    [table release];

    NSMutableArray *bits = [NSMutableArray array];
    if (album.year) [bits addObject:[NSString stringWithFormat:@"%d", album.year]];
    int n = (int)[album.tracks count];
    [bits addObject:[NSString stringWithFormat:@"%d song%@", n, n == 1 ? @"" : @"s"]];
    if (album.duration > 0) [bits addObject:TPFormatDuration(album.duration)];

    headerView = [[TPAlbumHeaderView alloc] initWithWidth:w];
    headerView.title = album.title;
    headerView.artist = album.artist;
    headerView.meta = [bits componentsJoinedByString:@" · "];
    [headerView setTarget:self playAction:@selector(playAll) shuffleAction:@selector(shuffleAll)];
    [headerView setArtistAction:@selector(openArtist)];
    table.tableHeaderView = headerView;
    [headerView release];
    // pulling the page down past its top would show the table's own background (wrong colour) between the bar and the header
    topFill = [[UIView alloc] initWithFrame:CGRectMake(0, -1000, w, 1000)];
    topFill.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    topFill.userInteractionEnabled = NO;
    [table addSubview:topFill];
    [topFill release];                       // owned by the table
    [self updateArt];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(artLoaded:) name:TPArtworkDidLoadNotification object:nil];
    [nc addObserver:self selector:@selector(playerChanged) name:TPPlayerTrackChangedNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (needsReload) [table reloadData];
    needsReload = NO;
}

- (void)updateArt {
    UIImage *img = [[TPArtworkStore shared] largeForAlbum:album];
    if (!img) img = [[TPArtworkStore shared] thumbForAlbum:album];
    UIImage *real = img;                       // a real cover gives the page its colour glow, the placeholder does not
    if (!img) img = [TPTheme placeholderArtOfSize:190];
    [headerView setCover:img tintImage:real];
    UIColor *top = headerView.topColor ? headerView.topColor : [TPTheme background];
    topBar.backgroundColor = top;
    topFill.backgroundColor = top;
}
- (void)artLoaded:(NSNotification *)n {
    if ([[[n userInfo] objectForKey:@"key"] isEqualToString:album.key]) [self updateArt];
}
- (void)playerChanged {
    if (self.view.window) [table reloadData]; else needsReload = YES;
}
- (void)back { [self.navigationController popViewControllerAnimated:YES]; }
- (void)playAll { [[TPPlayer shared] playTracks:album.tracks startIndex:0]; }
// the artist name under the cover: open that artist's page (same lookup as the Now Playing page)
- (void)openArtist {
    TPArtist *found = nil;
    for (TPArtist *a in [TPLibrary shared].artists)
        if ([a.name caseInsensitiveCompare:album.artist] == NSOrderedSame) { found = a; break; }
    if (!found) return;
    TPArtistDetailController *vc = [[TPArtistDetailController alloc] initWithArtist:found backTitle:album.title];
    [self.navigationController pushViewController:vc animated:YES];
    [vc release];
}
- (void)shuffleAll { [[TPPlayer shared] playTracksShuffled:album.tracks]; }

- (TPTrack *)trackAtIndexPath:(NSIndexPath *)ip {
    if (discGroups) return [[discGroups objectAtIndex:ip.section] objectAtIndex:ip.row];
    return [album.tracks objectAtIndex:ip.row];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return discGroups ? (NSInteger)[discGroups count] : 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    return discGroups ? (NSInteger)[[discGroups objectAtIndex:s] count] : (NSInteger)[album.tracks count];
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 48; }
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return discGroups ? 28 : 0; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    if (!discGroups) return nil;
    return TPHeaderFor(headerCache, [discTitles objectAtIndex:s], tv.bounds.size.width);
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = TPDequeueListCell(tv, @"atrack");
    TPTrack *t = [self trackAtIndexPath:ip];
    BOOL multiArtist = ![t.artist isEqualToString:album.artist];
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:t.title
                        subtitle:multiArtist ? t.artist : nil
                           right:(t.duration > 0 ? TPFormatTime(t.duration) : nil)
                            left:[NSString stringWithFormat:@"%d", t.trackNumber > 0 ? t.trackNumber : (int)ip.row + 1]
                           album:nil showArt:NO circle:NO artSize:0
                         playing:(t == [[TPPlayer shared] currentTrack]) disclosure:NO];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    TPTrack *t = [self trackAtIndexPath:ip];
    NSUInteger found = [album.tracks indexOfObjectIdenticalTo:t];
    int idx = found == NSNotFound ? 0 : (int)found;
    [[TPPlayer shared] playTracks:album.tracks startIndex:idx];
    [tv deselectRowAtIndexPath:ip animated:YES];
}
@end

#pragma mark - Artist detail

@implementation TPArtistDetailController

enum { kHomeHeadTop = 0, kHomeSong, kHomeMore, kHomeHeadAlbums, kHomeShelf };
static const int kHomeTopRows = 3;                 // songs shown on Home before "See All"
static NSString *const kSongSortKey = @"TPArtistSongSort";
static const CGFloat kShelfCover = 120.0f;
static const int kShelfMax = 12;                   // tiles on the Home shelf (like the Albums page shelves); the Albums tab has them all
static const int kPrefetchMax = 24;                // albums whose covers are loaded ahead when the page opens

- (id)initWithArtist:(TPArtist *)a backTitle:(NSString *)bt {
    if ((self = [super init])) {
        artist = [a retain];
        backTitle = [bt copy];
        albumsGrid = TPBoolSetting(kArtistAlbumsGridKey, NO);
        songSort = (int)[[NSUserDefaults standardUserDefaults] integerForKey:kSongSortKey];
        if (songSort < 0 || songSort > 2) songSort = 0;
        NSMutableArray *all = [NSMutableArray array];
        for (TPAlbum *al in artist.albums) [all addObjectsFromArray:al.tracks];
        allTracks = [all retain];
    }
    return self;
}
- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    if (scrollPaused) [[TPArtworkStore shared] setBackgroundPaused:NO];        // never leave the store's lane held
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[NSNotificationCenter defaultCenter] removeObserver:table];
    [artist release]; [backTitle release]; [allTracks release]; [deezerTitles release]; [topTracks release];
    [songList release]; [homeRows release]; [tabBar release]; [sortBar release]; [shelf release];
    [super dealloc];
}

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = [TPTheme background];
    self.view = v;
    [v release];
    CGFloat w = f.size.width;
    TPTopBar *bar = [[TPTopBar alloc] initWithWidth:w backTitle:backTitle];
    [bar.backButton addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:bar];
    [bar release];

    table = [[TPTouchTableView alloc] initWithFrame:CGRectMake(0, 44, w, f.size.height - 44) style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = [TPTheme background];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.indicatorStyle = [TPTheme indicatorStyle];
    table.dataSource = self;
    table.delegate = self;
    [v addSubview:table];
    [table release];

    headerView = [[TPArtistHeaderView alloc] initWithName:artist.name width:w];
    [self restoreSubtitle];
    [headerView.shuffleButton addTarget:self action:@selector(shuffleAll) forControlEvents:UIControlEventTouchUpInside];
    [headerView.photoButton addTarget:self action:@selector(photoTapped) forControlEvents:UIControlEventTouchUpInside];
    table.tableHeaderView = headerView;
    [headerView release];

    tabBar = [[TPSegmentBar alloc] initWithFrame:CGRectMake(0, 0, w, 42)
                                          titles:[NSArray arrayWithObjects:@"Home", @"Songs", @"Albums", nil]];
    [tabBar addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    sortBar = [[TPSegmentBar alloc] initWithFrame:CGRectMake(0, 0, w, 42)
                                           titles:[NSArray arrayWithObjects:@"Popular", @"Most Played", @"A–Z", nil]];
    sortBar.selectedIndex = songSort;
    [sortBar addTarget:self action:@selector(sortChanged:) forControlEvents:UIControlEventValueChanged];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    // No table reload when a cover arrives: every row, tile and grid row redraws itself for its own album (their own observers).
    // A reload per loaded cover - dozens on the first visit, with the caches cold - is what made the first scroll stutter.
    [nc addObserver:self selector:@selector(artistImageChanged:) name:TPArtistImageDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(topTracksLoaded:) name:TPTopTracksDidLoadNotification object:nil];
    [nc addObserver:self selector:@selector(playerChanged) name:TPPlayerTrackChangedNotification object:nil];
    [self refreshTopTracks];
    // on disk: shown at once (no blank placeholder first); otherwise looked up / downloaded in the background
    UIImage *pic = [[TPArtistImages shared] imageForArtistNow:artist.name];
    if (!pic) pic = [[TPArtistImages shared] imageForArtist:artist.name];
    [headerView setPicture:pic];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (didAppearOnce) [self refreshTopTracks];     // plays changed, or another Deezer artist was chosen, while another page was on top
    didAppearOnce = YES;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // After the push animation: have the covers of the artist's albums loaded before anything scrolls to them
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(prefetchCovers) object:nil];
    [self performSelector:@selector(prefetchCovers) withObject:nil afterDelay:0.3];
}

// Gets everything the page will draw built before anything scrolls to it, in the artwork store's background lane (served only when nothing
// on screen is waiting): each cover is decoded once (disk cache, or out of the audio file the first time), then the finished bitmaps are
// rendered from it: the Home shelf's cards, the 44 pt covers of the song rows, and, with the grid view on, the Albums grid's cards. Without
// this each of them was built the moment it came into view, which is what made scrolling (and switching tabs) hitch on an artist with
// many albums. The lane serves the newest request first, so the least urgent kind is queued first and each kind back to front.
- (void)prefetchCovers {
    TPArtworkStore *store = [TPArtworkStore shared];
    int n = MIN((int)[artist.albums count], kPrefetchMax);
    if (albumsGrid) {
        CGFloat tw = [TPAlbumGridRowView tileWidthForWidth:table.bounds.size.width centered:YES];
        for (int i = n - 1; i >= 0; i--) {
            TPAlbum *al = [artist.albums objectAtIndex:i];
            [store cardForAlbum:al side:tw caption:TPAlbumYearCaption(al) background:YES];
        }
    }
    for (int i = n - 1; i >= 0; i--) [store smallForAlbum:[artist.albums objectAtIndex:i] size:44 circle:NO background:YES];
    for (int i = MIN(n, kShelfMax) - 1; i >= 0; i--) {
        TPAlbum *al = [artist.albums objectAtIndex:i];
        [store cardForAlbum:al side:kShelfCover caption:TPAlbumYearCaption(al) background:YES];
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self resumeBackgroundWork];
}
- (void)viewDidUnload {
    [[NSNotificationCenter defaultCenter] removeObserver:table];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    headerView = nil;
    [super viewDidUnload];
}

#pragma mark scrolling

// Opening the page and scrolling at once is when a 2G drops frames: its one core is shared between the scroll and the artwork worker.
// So the worker's look-ahead work (the prefetch above) is held while a finger is on the page or it is still gliding, and goes on a
// moment after it comes to rest. Covers that are on screen are still loaded.
- (void)scrollViewWillBeginDragging:(UIScrollView *)sv {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(resumeBackgroundWork) object:nil];
    if (!scrollPaused) {
        scrollPaused = YES;
        [[TPArtworkStore shared] setBackgroundPaused:YES];
    }
}
- (void)scrollViewDidEndDragging:(UIScrollView *)sv willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self performSelector:@selector(resumeBackgroundWork) withObject:nil afterDelay:0.5];
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)sv {
    [self performSelector:@selector(resumeBackgroundWork) withObject:nil afterDelay:0.5];
}
- (void)resumeBackgroundWork {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(resumeBackgroundWork) object:nil];
    if (!scrollPaused) return;
    scrollPaused = NO;
    [[TPArtworkStore shared] setBackgroundPaused:NO];
}

#pragma mark data

// Deezer's ranking (saved, or fetched in the background: -topTracksLoaded:), the ten tracks for Home, and a fresh Songs order.
- (void)refreshTopTracks {
    NSArray *titles = [[TPTopTracks shared] titlesForArtist:artist];
    [deezerTitles release];
    deezerTitles = [titles retain];
    NSArray *m = [TPTopTracks matchTracksOfArtist:artist titles:titles limit:10];
    BOOL local = NO;
    if (![m count]) { m = [TPTopTracks mostPlayedTracksOfArtist:artist limit:10]; local = YES; }
    [topTracks release];
    topTracks = [m count] ? [m retain] : nil;
    topIsLocal = local;
    topIsPlaceholder = local && [m count] && [[TPHistory shared] playsForPath:[(TPTrack *)[m objectAtIndex:0] path]] == 0;
    [songList release]; songList = nil;
    [self rebuildHomeRows];
    [table reloadData];
}
- (void)topTracksLoaded:(NSNotification *)n {
    NSString *name = [[n userInfo] objectForKey:@"name"];
    if (name && [name caseInsensitiveCompare:artist.name] == NSOrderedSame) [self refreshTopTracks];
}
- (void)playerChanged {
    if (self.view.window) [table reloadData];            // the playing row; the Songs order itself is not redone mid-listen
}

- (NSString *)topHeading { return topIsPlaceholder ? @"Songs" : (topIsLocal ? @"Most Played" : @"Top Songs"); }

- (void)rebuildHomeRows {
    NSMutableArray *r = [NSMutableArray array];
    int n = (int)[topTracks count];
    if (n) {
        [r addObject:[NSNumber numberWithInt:kHomeHeadTop * 1000]];
        for (int i = 0; i < MIN(n, kHomeTopRows); i++) [r addObject:[NSNumber numberWithInt:kHomeSong * 1000 + i]];
        if ((int)[allTracks count] > kHomeTopRows) [r addObject:[NSNumber numberWithInt:kHomeMore * 1000]];
    }
    [r addObject:[NSNumber numberWithInt:kHomeHeadAlbums * 1000]];
    [r addObject:[NSNumber numberWithInt:kHomeShelf * 1000]];
    [homeRows release];
    homeRows = [r retain];
}

// The Songs page: every track of the artist, in the chosen order. Popular = Deezer's ranking first, then the rest most played first;
// Most Played = by play count (never-played ones A-Z); A-Z.
- (NSArray *)songs {
    if (songList) return songList;
    NSArray *list;
    if (songSort == 2) {
        list = [TPTopTracks sortedByTitle:allTracks];
    } else {
        NSArray *byPlays = [TPTopTracks sortedByPlays:allTracks];
        if (songSort == 1) {
            list = byPlays;
        } else {
            NSArray *ranked = [TPTopTracks rankedTracksOfArtist:artist titles:deezerTitles limit:100];
            if ([ranked count]) {
                NSMutableArray *m = [NSMutableArray arrayWithArray:ranked];
                NSSet *seen = [NSSet setWithArray:ranked];
                for (TPTrack *t in byPlays) if (![seen containsObject:t]) [m addObject:t];
                list = m;
            } else {
                list = byPlays;                           // no ranking yet (offline, downloading): most played stands in
            }
        }
    }
    songList = [list retain];
    return songList;
}

#pragma mark pages

- (void)tabChanged:(TPSegmentBar *)bar { [self showPage:bar.selectedIndex]; }
- (void)showPage:(int)p {
    page = p;
    tabBar.selectedIndex = p;
    // a new page starts under the tab bar, not wherever the old one was scrolled to
    CGFloat top = headerView.frame.size.height;
    if (table.contentOffset.y > top) [table setContentOffset:CGPointMake(0, top) animated:NO];
    [table reloadData];
}
- (void)sortChanged:(TPSegmentBar *)bar {
    songSort = bar.selectedIndex;
    [[NSUserDefaults standardUserDefaults] setInteger:songSort forKey:kSongSortKey];
    [songList release]; songList = nil;
    [table reloadData];
}
// Home "See All": the Songs page, ordered like the list the user just saw
- (void)seeAllSongs {
    songSort = topIsPlaceholder ? 2 : (topIsLocal ? 1 : 0);
    sortBar.selectedIndex = songSort;
    [songList release]; songList = nil;
    page = 1;
    tabBar.selectedIndex = 1;
    [table reloadData];
    [table setContentOffset:CGPointMake(0, headerView.frame.size.height) animated:NO];
}

- (UIScrollView *)albumShelf {
    if (shelf) return shelf;
    CGFloat w = table.bounds.size.width;
    shelf = [[TPTouchScrollView alloc] initWithFrame:CGRectMake(0, 0, w, [TPShelfTile heightForSide:kShelfCover])];
    shelf.backgroundColor = [TPTheme background];
    shelf.opaque = YES;
    shelf.showsHorizontalScrollIndicator = NO;
    shelf.showsVerticalScrollIndicator = NO;
    shelf.directionalLockEnabled = YES;
    shelf.alwaysBounceHorizontal = YES;
    shelf.delaysContentTouches = NO;
    int n = MIN((int)[artist.albums count], kShelfMax);
    for (int i = 0; i < n; i++) {
        TPShelfTile *t = [[TPShelfTile alloc] initWithAlbum:[artist.albums objectAtIndex:i] x:16 + i * (kShelfCover + 12) side:kShelfCover];
        t.caption = TPAlbumYearCaption([artist.albums objectAtIndex:i]);        // the year, not the artist again
        t.prerendered = YES;                                                    // one bitmap per tile, nothing drawn on the main thread
        [t addTarget:self action:@selector(shelfTileTapped:) forControlEvents:UIControlEventTouchUpInside];
        [shelf addSubview:t];
        [t release];
    }
    shelf.contentSize = CGSizeMake(16 + n * (kShelfCover + 12) + 4, shelf.frame.size.height);
    return shelf;
}
- (void)shelfTileTapped:(TPShelfTile *)tile { TPPushAlbum(self, tile.album, artist.name); }
- (void)albumGridDidSelectAlbum:(TPAlbum *)a { TPPushAlbum(self, a, artist.name); }

#pragma mark artist picture

- (void)artistImageChanged:(NSNotification *)n {
    NSString *name = [[n userInfo] objectForKey:@"name"];
    if (name && ![name isEqualToString:artist.name] && [name caseInsensitiveCompare:artist.name] != NSOrderedSame) return;
    NSString *result = [[n userInfo] objectForKey:@"result"];
    if (result && ![result isEqualToString:@"found"])
        [self showStatus:[result isEqualToString:@"network"] ? @"Couldn't reach Deezer"
                                                              : @"Deezer has no picture for this artist"
             autoRestore:YES];
    else [self restoreSubtitle];
    [headerView setPicture:[[TPArtistImages shared] imageForArtist:artist.name]];
}

- (void)showStatus:(NSString *)text autoRestore:(BOOL)restore {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(restoreSubtitle) object:nil];
    headerView.subtitleLabel.text = text;
    if (restore) [self performSelector:@selector(restoreSubtitle) withObject:nil afterDelay:4.0];
}
- (void)restoreSubtitle {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(restoreSubtitle) object:nil];
    int na = (int)[artist.albums count];
    headerView.subtitleLabel.text = [NSString stringWithFormat:@"%d album%@, %d song%@", na, na == 1 ? @"" : @"s",
                                     artist.trackCount, artist.trackCount == 1 ? @"" : @"s"];
}

// The tab pages are plain subviews of TPRootController (not child controllers) with the tab bar and mini player drawn
// over their bottom edge, so a sheet shown in this page's view has its Cancel button covered, and a modal presented from
// this controller has no presenting parent. Use the window and the window's root controller instead.
- (UIWindow *)hostWindow {
    UIWindow *w = self.view.window;
    return w ? w : [[UIApplication sharedApplication] keyWindow];
}

- (void)photoTapped {
    UIWindow *w = [self hostWindow];
    if (!w || [w viewWithTag:7731]) return;
    BOOL has = [[TPArtistImages shared] hasPictureForArtist:artist.name];
    NSArray *titles = has ? [NSArray arrayWithObjects:@"Choose from Photos", @"Download from Deezer", @"Choose Deezer Artist…", @"Remove Picture", nil]
                          : [NSArray arrayWithObjects:@"Choose from Photos", @"Download from Deezer", @"Choose Deezer Artist…", nil];
    TPChoiceSheet *sheet = [[TPChoiceSheet alloc] initWithTitle:artist.name buttons:titles destructiveIndex:has ? 3 : -1];
    sheet.tag = 7731;
    sheet.delegate = self;
    [sheet showInView:w];
    [sheet release];
}

- (void)choiceSheet:(id)sheet didChoose:(NSInteger)i {
    if (i < 0) return;
    if (i == 1) {
        [self showStatus:@"Looking for a picture…" autoRestore:NO];
        [[TPArtistImages shared] redownloadPictureForArtist:artist.name];
        return;
    }
    if (i == 2) {
        TPDeezerArtistController *vc = [[TPDeezerArtistController alloc] initWithArtistName:artist.name backTitle:artist.name];
        [self.navigationController pushViewController:vc animated:YES];
        [vc release];
        return;
    }
    if (i == 3) {
        [[TPArtistImages shared] removePictureForArtist:artist.name];
        return;
    }
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) {
        UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"No Photos"
                                                     message:@"The photo library is not available on this device."
                                                    delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil];
        [av show];
        [av release];
        return;
    }
    UIViewController *host = [self hostWindow].rootViewController;
    if (!host) return;
    UIImagePickerController *p = [[UIImagePickerController alloc] init];
    p.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    p.allowsEditing = YES;                  // square crop
    p.delegate = self;
    [host presentModalViewController:p animated:YES];
    [p release];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary *)info {
    UIImage *img = [info objectForKey:UIImagePickerControllerEditedImage];
    if (!img) img = [info objectForKey:UIImagePickerControllerOriginalImage];
    [[TPArtistImages shared] setUserImage:img forArtist:artist.name];   // scaled + saved off the main thread
    [[self hostWindow].rootViewController dismissModalViewControllerAnimated:YES];
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [[self hostWindow].rootViewController dismissModalViewControllerAnimated:YES];
}

- (void)back { [self.navigationController popViewControllerAnimated:YES]; }
// Shuffle: up to 100 of the artist's songs, most popular first (Deezer's ranking and most played), shuffled with a lean towards the
// top (TPTopTracks smartShuffleOfArtist). The queue is already in that order, so it plays straight through.
- (void)shuffleAll {
    if (!TPBoolSetting(kArtistShuffleTopKey, YES)) {                  // Settings -> Playback -> Artist Shuffle: All Songs
        [[TPPlayer shared] playTracksShuffled:allTracks];
        return;
    }
    NSArray *q = [TPTopTracks smartShuffleOfArtist:artist titles:deezerTitles limit:100];
    if ([q count]) [[TPPlayer shared] playTracks:q startIndex:0];
}

#pragma mark table

- (NSInteger)homeKindAt:(NSInteger)row { return [[homeRows objectAtIndex:row] intValue] / 1000; }
- (int)homeIndexAt:(NSInteger)row { return [[homeRows objectAtIndex:row] intValue] % 1000; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (page == 0) return (NSInteger)[homeRows count];
    if (page == 1) return 1 + (NSInteger)[[self songs] count];                   // the sort bar, then the songs
    return albumsGrid ? ((NSInteger)[artist.albums count] + 1) / 2               // two albums a row
                      : (NSInteger)[artist.albums count];
}
- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return 42; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s { return tabBar; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    if (page == 0) {
        switch ([self homeKindAt:ip.row]) {
            case kHomeHeadTop: case kHomeHeadAlbums: return 46;
            case kHomeSong: return 56;
            case kHomeMore: return 48;
            default: return [TPShelfTile heightForSide:kShelfCover] + 16;
        }
    }
    if (page == 1) return ip.row == 0 ? 48 : 56;
    return albumsGrid ? [TPAlbumGridRowView rowHeightForWidth:tv.bounds.size.width centered:YES] : 72;
}

// "Top Songs", "Albums": a big bold title over the content it heads
- (UITableViewCell *)headingCell:(UITableView *)tv text:(NSString *)text {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"ahead"];
    UILabel *l;
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"ahead"] autorelease];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = [TPTheme background];
        l = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, tv.bounds.size.width - 32, 28)];
        l.tag = 41;
        l.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        l.font = [TPTheme boldFont:21];
        l.textColor = [TPTheme textPrimary];
        l.backgroundColor = [UIColor clearColor];
        [cell.contentView addSubview:l];
        [l release];
    }
    l = (UILabel *)[cell.contentView viewWithTag:41];
    l.text = text;
    return cell;
}

- (void)configureSongCell:(TPListCell *)cell track:(TPTrack *)t showPlays:(BOOL)plays {
    int n = plays ? [[TPHistory shared] playsForPath:t.path] : 0;
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:t.title subtitle:t.album
                           right:n > 0 ? [NSString stringWithFormat:@"%d play%@", n, n == 1 ? @"" : @"s"]
                                       : (t.duration > 0 ? TPFormatTime(t.duration) : nil)
                            left:nil album:t.albumRef showArt:YES circle:NO artSize:44
                         playing:(t == [[TPPlayer shared] currentTrack]) disclosure:NO];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (page == 0) {
        int idx = [self homeIndexAt:ip.row];
        switch ([self homeKindAt:ip.row]) {
            case kHomeHeadTop: return [self headingCell:tv text:[self topHeading]];
            case kHomeHeadAlbums: return [self headingCell:tv text:@"Albums"];
            case kHomeSong: {
                TPListCell *cell = TPDequeueListCell(tv, @"atop");
                [self configureSongCell:cell track:[topTracks objectAtIndex:idx] showPlays:topIsLocal && !topIsPlaceholder];
                return cell;
            }
            case kHomeMore: {
                TPListCell *cell = TPDequeueListCell(tv, @"atopmore");
                cell.rowView.titleColor = [TPTheme accent];
                [cell.rowView configureTitle:[NSString stringWithFormat:@"See All %d Songs", (int)[allTracks count]]
                                    subtitle:nil right:nil left:nil album:nil showArt:NO circle:NO artSize:0 playing:NO disclosure:YES];
                return cell;
            }
            default: {
                // own cell id: the shelf view stays parented to one cell
                UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"ashelf"];
                if (!cell) {
                    cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"ashelf"] autorelease];
                    cell.selectionStyle = UITableViewCellSelectionStyleNone;
                    cell.backgroundColor = [TPTheme background];
                }
                UIScrollView *sh = [self albumShelf];
                if (sh.superview != cell.contentView) {
                    sh.frame = CGRectMake(0, 0, tv.bounds.size.width, sh.frame.size.height);
                    [cell.contentView addSubview:sh];
                }
                return cell;
            }
        }
    }
    if (page == 1) {
        if (ip.row == 0) {
            UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"asort"];
            if (!cell) {
                cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"asort"] autorelease];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.backgroundColor = [TPTheme background];
            }
            if (sortBar.superview != cell.contentView) {
                sortBar.frame = CGRectMake(0, 3, tv.bounds.size.width, 42);
                [cell.contentView addSubview:sortBar];
            }
            return cell;
        }
        TPListCell *cell = TPDequeueListCell(tv, @"asong");
        [self configureSongCell:cell track:[[self songs] objectAtIndex:ip.row - 1] showPlays:songSort == 1];
        return cell;
    }
    if (!albumsGrid) {
        TPListCell *cell = TPDequeueListCell(tv, @"aalbum");
        TPAlbum *a = [artist.albums objectAtIndex:ip.row];
        int n = (int)[a.tracks count];
        NSString *sub = a.year ? [NSString stringWithFormat:@"%d · %d song%@", a.year, n, n == 1 ? @"" : @"s"]
                               : [NSString stringWithFormat:@"%d song%@", n, n == 1 ? @"" : @"s"];
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:a.title subtitle:sub right:nil left:nil album:a
                             showArt:YES circle:NO artSize:56 playing:NO disclosure:YES];
        return cell;
    }
    static NSString *gid = @"agrid";
    TPAlbumGridCell *cell = (TPAlbumGridCell *)[tv dequeueReusableCellWithIdentifier:gid];
    if (!cell) {
        cell = [[[TPAlbumGridCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:gid] autorelease];
        cell.gridView.delegate = self;
        cell.gridView.yearCaptions = YES;
        cell.gridView.centered = YES;
    }
    int i = (int)ip.row * 2;
    NSMutableArray *pair = [NSMutableArray arrayWithObject:[artist.albums objectAtIndex:i]];
    if (i + 1 < (int)[artist.albums count]) [pair addObject:[artist.albums objectAtIndex:i + 1]];
    cell.gridView.albums = pair;
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (page == 0) {
        NSInteger k = [self homeKindAt:ip.row];
        if (k == kHomeSong) [[TPPlayer shared] playTracks:topTracks startIndex:[self homeIndexAt:ip.row]];
        else if (k == kHomeMore) [self seeAllSongs];
    } else if (page == 1 && ip.row > 0) {
        [[TPPlayer shared] playTracks:[self songs] startIndex:(int)ip.row - 1];
    } else if (page == 2 && !albumsGrid) {
        TPPushAlbum(self, [artist.albums objectAtIndex:ip.row], artist.name);
    }
}
@end

#pragma mark - Deezer artist picker

static NSString *TPFansString(long long n) {
    if (n >= 1000000) return [NSString stringWithFormat:@"%.1fM fans", n / 1000000.0];
    if (n >= 1000) return [NSString stringWithFormat:@"%.1fK fans", n / 1000.0];
    return [NSString stringWithFormat:@"%lld fan%@", n, n == 1 ? @"" : @"s"];
}

@implementation TPDeezerArtistController

- (id)initWithArtistName:(NSString *)name backTitle:(NSString *)bt {
    if ((self = [super init])) {
        artistName = [name copy];
        backTitle = [bt copy];
        message = [@"Searching Deezer…" retain];
    }
    return self;
}
- (void)dealloc {
    [artistName release]; [backTitle release]; [results release]; [message release];
    [super dealloc];
}

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = [TPTheme background];
    self.view = v;
    [v release];
    CGFloat w = f.size.width;
    TPTopBar *bar = [[TPTopBar alloc] initWithWidth:w backTitle:backTitle];
    bar.titleLabel.text = @"Deezer Artist";
    bar.titleLabel.hidden = NO;
    [bar.backButton addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:bar];
    [bar release];

    table = [[TPTouchTableView alloc] initWithFrame:CGRectMake(0, 44, w, f.size.height - 44) style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = [TPTheme background];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.indicatorStyle = [TPTheme indicatorStyle];
    table.dataSource = self;
    table.delegate = self;
    [v addSubview:table];
    [table release];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self performSelectorInBackground:@selector(search) withObject:nil];
}

// background thread: the artist in use (cached lookup, honours an earlier pick), then the search results
- (void)search {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    int st = 0;
    NSDictionary *cur = TPDeezerFindArtist(artistName, &st);
    NSArray *r = TPDeezerSearchArtists(artistName, &st);
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    if (r) {
        NSMutableArray *list = [NSMutableArray arrayWithArray:r];
        BOOL have = NO;
        for (NSDictionary *c in list) if (cur && [[c objectForKey:@"id"] isEqual:[cur objectForKey:@"id"]]) have = YES;
        if (cur && !have) [list insertObject:cur atIndex:0];      // a pick that the name search does not list
        [res setObject:list forKey:@"results"];
    }
    if (cur) [res setObject:[cur objectForKey:@"id"] forKey:@"current"];
    [self performSelectorOnMainThread:@selector(loaded:) withObject:res waitUntilDone:NO];
    [pool drain];
}
- (void)loaded:(NSDictionary *)res {
    NSArray *r = [res objectForKey:@"results"];
    currentID = [[res objectForKey:@"current"] longLongValue];
    [message release];
    message = [(r ? @"Deezer has no artist with this name" : @"Couldn't reach Deezer") retain];
    [results release];
    results = [r count] ? [r retain] : nil;
    [table reloadData];
}

- (void)back { [self.navigationController popViewControllerAnimated:YES]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return results ? (NSInteger)[results count] : 1; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 56; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = TPDequeueListCell(tv, @"dzartist");
    cell.rowView.titleColor = nil;
    if (!results) {
        [cell.rowView configureTitle:message subtitle:nil right:nil left:nil album:nil showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
        cell.rowView.checked = NO;
        return cell;
    }
    NSDictionary *c = [results objectAtIndex:ip.row];
    [cell.rowView configureTitle:[c objectForKey:@"name"] subtitle:TPFansString([[c objectForKey:@"fans"] longLongValue])
                           right:nil left:nil album:nil showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    cell.rowView.checked = ([[c objectForKey:@"id"] longLongValue] == currentID);
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:NO];
    if (!results) return;
    long long aid = [[[results objectAtIndex:ip.row] objectForKey:@"id"] longLongValue];
    if (aid != currentID) {
        TPDeezerSetPickedID(artistName, aid);                       // remembered for this name from now on
        [[TPTopTracks shared] forgetArtist:artistName];             // the artist page asks for the new ranking when it appears
        [[TPArtistImages shared] redownloadPictureForArtist:artistName];
    }
    [self back];
}
@end

#pragma mark - Theme picker

@implementation TPThemeController

- (id)initWithBackTitle:(NSString *)bt {
    if ((self = [super init])) backTitle = [bt copy];
    return self;
}
- (void)dealloc {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [backTitle release];
    [super dealloc];
}

- (void)loadView {
    CGRect f = [[UIScreen mainScreen] applicationFrame];
    UIView *v = [[UIView alloc] initWithFrame:f];
    v.backgroundColor = [TPTheme background];
    self.view = v;
    [v release];
    CGFloat w = f.size.width;
    TPTopBar *bar = [[TPTopBar alloc] initWithWidth:w backTitle:backTitle];
    bar.titleLabel.text = @"Theme";
    bar.titleLabel.hidden = NO;
    [bar.backButton addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
    [v addSubview:bar];
    [bar release];

    table = [[TPTouchTableView alloc] initWithFrame:CGRectMake(0, 44, w, f.size.height - 44) style:UITableViewStylePlain];
    table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    table.backgroundColor = [TPTheme background];
    table.separatorStyle = UITableViewCellSeparatorStyleNone;
    table.indicatorStyle = [TPTheme indicatorStyle];
    table.dataSource = self;
    table.delegate = self;
    [v addSubview:table];
    [table release];
}

- (void)back { [self.navigationController popViewControllerAnimated:YES]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)[TPTheme themeCount]; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip { return 52; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    TPListCell *cell = TPDequeueListCell(tv, @"theme");
    cell.rowView.titleColor = nil;
    [cell.rowView configureTitle:[TPTheme themeNameAtIndex:(NSUInteger)ip.row] subtitle:nil right:nil left:nil album:nil
                         showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    cell.rowView.checked = ((NSUInteger)ip.row == [TPTheme currentThemeIndex]);
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:NO];
    if ((NSUInteger)ip.row == [TPTheme currentThemeIndex]) return;
    // The switch rebuilds the whole interface, this page included: do it after this callback has returned.
    [self performSelector:@selector(applyTheme:) withObject:[NSNumber numberWithInteger:ip.row] afterDelay:0];
}
- (void)applyTheme:(NSNumber *)index {
    [TPTheme selectThemeAtIndex:(NSUInteger)[index integerValue]];     // last: this controller is gone afterwards
}
@end

#pragma mark - Settings

@implementation TPSettingsController

- (NSString *)screenTitle { return @"Settings"; }
- (void)dealloc { [rows release]; [headerCache release]; [tabBar release]; [super dealloc]; }

- (void)loadView {
    [super loadView];
    headerCache = [[NSMutableDictionary alloc] init];
    CGFloat w = self.view.bounds.size.width;
    header = [[TPTitleHeader alloc] initWithTitle:@"Settings" width:w];
    header.subtitleLabel.text = @"";
    table.tableHeaderView = header;
    [header release];
    tab = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"TPSettingsTab"];      // also after a theme switch rebuilt the UI
    if (tab < 0 || tab > 3) tab = 0;
    tabBar = [[TPSegmentBar alloc] initWithFrame:CGRectMake(0, 0, w, 42)
                                          titles:[NSArray arrayWithObjects:@"Overview", @"Playback", @"Interface", @"Other", nil]];
    tabBar.selectedIndex = tab;
    [tabBar addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
}

- (void)tabChanged:(TPSegmentBar *)bar {
    tab = bar.selectedIndex;
    [[NSUserDefaults standardUserDefaults] setInteger:tab forKey:@"TPSettingsTab"];
    [self rebuildRows];
    [table reloadData];
    CGFloat top = table.tableHeaderView.frame.size.height;          // the new page starts under the tab bar
    if (table.contentOffset.y > top) [table setContentOffset:CGPointMake(0, top) animated:NO];
}

- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)s { return 42; }
- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s { return tabBar; }

static NSString *TPSizeString(unsigned long long b) {
    if (b < 1024 * 1024) return [NSString stringWithFormat:@"%.0f KB", b / 1024.0];
    return [NSString stringWithFormat:@"%.1f MB", b / (1024.0 * 1024.0)];
}

- (NSDictionary *)row:(NSString *)type title:(NSString *)t sub:(NSString *)s right:(NSString *)r {
    return [NSDictionary dictionaryWithObjectsAndKeys:type, @"type", t ? t : @"", @"title",
            s ? s : @"", @"sub", r ? r : @"", @"right", nil];
}

- (void)rebuildRows {
    TPLibrary *lib = [TPLibrary shared];
    [rows release];
    rows = [[NSMutableArray alloc] init];
    if (tab == 0) {                                    // Overview: what is in the library, where it comes from, what this is
        [rows addObject:[self row:@"section" title:@"Library" sub:nil right:nil]];
        [rows addObject:[self row:@"info" title:@"Songs" sub:nil right:[NSString stringWithFormat:@"%d", (int)[lib.tracks count]]]];
        [rows addObject:[self row:@"info" title:@"Albums" sub:nil right:[NSString stringWithFormat:@"%d", (int)[lib.albums count]]]];
        [rows addObject:[self row:@"info" title:@"Artists" sub:nil right:[NSString stringWithFormat:@"%d", (int)[lib.artists count]]]];
        [rows addObject:[self row:@"info" title:@"Status" sub:nil
                            right:lib.scanning ? ((lib.scanTotal > 0)
                                                  ? [NSString stringWithFormat:@"Scanning %d / %d", lib.scanCount, lib.scanTotal]
                                                  : @"Scanning…") : @"Up to date"]];
        if (lib.scanning) [rows addObject:[self row:@"progress" title:@"" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Rescan Library" sub:@"rescan" right:nil]];
        [rows addObject:[self row:@"section" title:@"Music Folders" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Include iTunes Music" sub:@"toggleitunes"
                            right:[TPLibrary iTunesMusicEnabled] ? @"On" : @"Off"]];
        for (NSString *root in [TPLibrary scanRoots])
            [rows addObject:[self row:@"path" title:[root lastPathComponent] sub:root right:nil]];
        [rows addObject:[self row:@"section" title:@"About" sub:nil right:nil]];
        [rows addObject:[self row:@"info" title:@"Cadenza" sub:nil right:@"1.7.3"]];
        [rows addObject:[self row:@"info" title:@"Formats" sub:nil right:@"MP3, AAC, ALAC, Opus, FLAC"]];
    } else if (tab == 1) {                             // Playback
        [rows addObject:[self row:@"section" title:@"Sound" sub:nil right:nil]];
        [rows addObject:[self row:@"push" title:@"Equalizer" sub:@"eq" right:[TPEQStore summary]]];
        [rows addObject:[self row:@"section" title:@"Shuffle" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Artist Shuffle" sub:@"toggleshuffle"
                            right:TPBoolSetting(kArtistShuffleTopKey, YES) ? @"Top Songs" : @"All Songs"]];
        [rows addObject:[self row:@"section" title:@"Background" sub:nil right:nil]];
        if ([TPPlayer serviceInstalled]) {
            // iPod touch 2G: no multitasking, so a launchd service keeps the music going after Home
            [rows addObject:[self row:@"action" title:@"Play in Background" sub:@"togglebg"
                                right:[TPPlayer backgroundPlaybackEnabled] ? @"On" : @"Off"]];
            [rows addObject:[self row:@"info" title:@"Currently playing via" sub:nil
                                right:[TPPlayer shared].usingBackgroundService ? @"Service" : @"This app"]];
        } else {
            BOOL multitasking = [[UIDevice currentDevice] respondsToSelector:@selector(isMultitaskingSupported)]
                                && [[UIDevice currentDevice] isMultitaskingSupported];
            [rows addObject:[self row:@"info" title:@"Background playback" sub:nil
                                right:multitasking ? @"Built in" : @"Not installed"]];
        }
    } else if (tab == 2) {                             // Interface
        [rows addObject:[self row:@"section" title:@"Appearance" sub:nil right:nil]];
        [rows addObject:[self row:@"push" title:@"Theme" sub:@"theme" right:[TPTheme themeNameAtIndex:[TPTheme currentThemeIndex]]]];
        [rows addObject:[self row:@"section" title:@"Artist Page" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Albums View" sub:@"togglealbums"
                            right:TPBoolSetting(kArtistAlbumsGridKey, NO) ? @"Grid" : @"List"]];
    } else {                                           // Other
        [rows addObject:[self row:@"section" title:@"Metadata" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Download Metadata" sub:@"toggleartists"
                            right:[TPArtistImages downloadsEnabled] ? @"On" : @"Off"]];
        [rows addObject:[self row:@"info" title:@"Artist Info" sub:nil right:@"Deezer.com"]];
        [rows addObject:[self row:@"info" title:@"Lyrics" sub:nil right:@"lrclib.net"]];
        [rows addObject:[self row:@"action" title:@"Clear Downloaded Metadata" sub:@"clearartists"
                            right:TPSizeString([[TPArtistImages shared] downloadedSize] + [[TPLyricsStore shared] downloadedSize])]];
        [rows addObject:[self row:@"section" title:@"Storage" sub:nil right:nil]];
        [rows addObject:[self row:@"action" title:@"Clear Artwork Cache" sub:@"clearart"
                            right:TPSizeString([[TPArtworkStore shared] diskCacheSize])]];
    }
}

- (void)libraryChanged {
    [self rebuildRows];
    [super libraryChanged];
}
- (void)scanProgressChanged {
    [self rebuildRows];
    [self reloadIfVisible];
}
- (void)viewWillAppear:(BOOL)animated {
    [self rebuildRows];
    needsReload = YES;
    [super viewWillAppear:animated];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return (NSInteger)[rows count]; }
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *r = [rows objectAtIndex:ip.row];
    NSString *type = [r objectForKey:@"type"];
    if ([type isEqualToString:@"section"]) return 34;
    if ([type isEqualToString:@"path"]) return 52;
    if ([type isEqualToString:@"progress"]) return 18;
    return 46;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *r = [rows objectAtIndex:ip.row];
    NSString *type = [r objectForKey:@"type"];
    if ([type isEqualToString:@"progress"]) {
        UITableViewCell *pc = [tv dequeueReusableCellWithIdentifier:@"setprog"];
        if (!pc) {
            pc = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"setprog"] autorelease];
            pc.selectionStyle = UITableViewCellSelectionStyleNone;
            pc.backgroundColor = [TPTheme background];
            TPProgressBar *pb = [[TPProgressBar alloc] initWithFrame:CGRectMake(14, 4, tv.bounds.size.width - 28, 6)];
            pb.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            pb.tag = 77;
            [pc.contentView addSubview:pb];
            [pb release];
        }
        TPLibrary *lib = [TPLibrary shared];
        [(TPProgressBar *)[pc.contentView viewWithTag:77] setProgress:lib.scanTotal > 0 ? (float)lib.scanCount / (float)lib.scanTotal : 0];
        return pc;
    }
    TPListCell *cell = TPDequeueListCell(tv, @"setting");
    NSString *title = [r objectForKey:@"title"];
    NSString *sub = [r objectForKey:@"sub"];
    NSString *right = [r objectForKey:@"right"];
    if ([type isEqualToString:@"section"]) {
        cell.rowView.titleColor = [TPTheme textSecondary];
        [cell.rowView configureTitle:[title uppercaseString] subtitle:nil right:nil left:nil album:nil
                             showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    } else if ([type isEqualToString:@"action"]) {
        cell.rowView.titleColor = [TPTheme accent];
        [cell.rowView configureTitle:title subtitle:nil right:[right length] ? right : nil left:nil album:nil
                             showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    } else if ([type isEqualToString:@"push"]) {
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:title subtitle:nil right:[right length] ? right : nil left:nil album:nil
                             showArt:NO circle:NO artSize:0 playing:NO disclosure:YES];
    } else if ([type isEqualToString:@"path"]) {
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:title subtitle:sub right:nil left:nil album:nil
                             showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    } else {
        cell.rowView.titleColor = nil;
        [cell.rowView configureTitle:title subtitle:nil right:right left:nil album:nil
                             showArt:NO circle:NO artSize:0 playing:NO disclosure:NO];
    }
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *r = [rows objectAtIndex:ip.row];
    if ([[r objectForKey:@"type"] isEqualToString:@"push"]) {
        UIViewController *pc;
        if ([[r objectForKey:@"sub"] isEqualToString:@"eq"]) pc = [[TPEqualizerController alloc] initWithBackTitle:@"Settings"];
        else pc = [[TPThemeController alloc] initWithBackTitle:@"Settings"];
        [self.navigationController pushViewController:pc animated:YES];
        [pc release];
    } else if ([[r objectForKey:@"type"] isEqualToString:@"action"]) {
        NSString *a = [r objectForKey:@"sub"];
        if ([a isEqualToString:@"rescan"]) {
            [[TPLibrary shared] rescan];
        } else if ([a isEqualToString:@"toggleitunes"]) {
            [TPLibrary setITunesMusicEnabled:![TPLibrary iTunesMusicEnabled]];
            [[TPLibrary shared] rescan];
        } else if ([a isEqualToString:@"togglebg"]) {
            [TPPlayer setBackgroundPlaybackEnabled:![TPPlayer backgroundPlaybackEnabled]];
            UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"Play in Background"
                                                         message:@"Takes effect the next time Cadenza starts. Quit it with the Home button and open it again."
                                                        delegate:nil cancelButtonTitle:@"OK" otherButtonTitles:nil];
            [av show];
            [av release];
        } else if ([a isEqualToString:@"toggleshuffle"]) {
            [[NSUserDefaults standardUserDefaults] setBool:!TPBoolSetting(kArtistShuffleTopKey, YES) forKey:kArtistShuffleTopKey];
        } else if ([a isEqualToString:@"togglealbums"]) {
            [[NSUserDefaults standardUserDefaults] setBool:!TPBoolSetting(kArtistAlbumsGridKey, NO) forKey:kArtistAlbumsGridKey];
        } else if ([a isEqualToString:@"toggleartists"]) {
            [TPArtistImages setDownloadsEnabled:![TPArtistImages downloadsEnabled]];
        } else if ([a isEqualToString:@"clearartists"]) {
            [[TPArtistImages shared] clearDownloaded];
            [[TPTopTracks shared] clearCache];
            [[TPLyricsStore shared] clearDownloaded];
        } else if ([a isEqualToString:@"clearart"]) {
            [[TPArtworkStore shared] clearDiskCache];
            [[NSNotificationCenter defaultCenter] postNotificationName:TPArtworkDidLoadNotification object:nil
                                                              userInfo:[NSDictionary dictionaryWithObject:@"" forKey:@"key"]];
        }
        [self rebuildRows];
        [tv reloadData];
    }
    [tv deselectRowAtIndexPath:ip animated:YES];
}
@end
